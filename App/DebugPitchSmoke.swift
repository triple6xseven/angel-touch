#if DEBUG
// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import EditingCore

/// Independent frequency measurement of decoded synthetic test PCM.
@MainActor
enum DebugPitchSmoke {
    struct Failure: LocalizedError {
        var detail: String
        var errorDescription: String? { detail }
    }

    private struct Probe {
        let frequency: Int
        let ratio: Double
        let rms: Double
        let count: Int
        let concentration: Double
    }

    private static func probe(asset: AVAsset, start: Double, mix: AVAudioMix? = nil,
                              algorithm: AVAudioTimePitchAlgorithm? = nil, window: Double = 0.4, allowSilence: Bool = false) async throws -> Probe {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw Failure(detail: "Pitch probe has no audio track.") }
        let reader = try AVAssetReader(asset: asset)
        let rate = 48_000
        // Decode the complete short synthetic fixture, then independently
        // select by presentation time. A seek may return priming data outside
        // the requested interval, which must not be concatenated as audio.
        let first = Int64((start * Double(rate)).rounded())
        let expectedCount = Int(window * Double(rate))
        guard first >= 0, expectedCount > 0 else { throw Failure(detail: "Invalid probe range.") }
        let limit = first+Int64(expectedCount)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = mix
        if let algorithm { output.audioTimePitchAlgorithm = algorithm }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "Pitch probe reader is unavailable.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Pitch probe did not start.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var pcm = [Double](repeating: 0, count: expectedCount)
        var covered = [Bool](repeating: false, count: expectedCount)
        func index(_ time: CMTime) throws -> Int64 {
            let native = CMTimeConvertScale(time, timescale: 48_000, method: .roundHalfAwayFromZero)
            guard time.isNumeric, native.isNumeric, time.epoch == 0 else { throw Failure(detail: "Bad probe PTS.") }
            return native.value
        }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure(detail: "Missing pitch PCM.") }
            let bytes = CMBlockBufferGetDataLength(block)
            guard bytes > 0, bytes.isMultiple(of: 4), bytes <= 48_000*4*4 else {
                throw Failure(detail: "Unexpected PCM bounds.")
            }
            let raw = try index(CMSampleBufferGetPresentationTimeStamp(sample))
            let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            let low = max(first,raw,try index(start))
            let high = min(limit,raw+Int64(bytes/4),try index(start+CMSampleBufferGetOutputDuration(sample)))
            if high <= low { continue }
            let count = Int(high-low)
            var buffer = [Int16](repeating: 0, count: count*2)
            let result = buffer.withUnsafeMutableBytes { rawBytes -> OSStatus in
                guard let address = rawBytes.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: Int(low-raw)*4, dataLength: count*4, destination: address)
            }
            guard result == noErr else { throw Failure(detail: "PCM copy failed.") }
            for i in 0..<count {
                let position = Int(low-first)+i
                guard !covered[position] else { throw Failure(detail: "Duplicate decoded pitch sample at \(position).") }
                pcm[position] = Double(Int16(littleEndian: buffer[2*i])) / 32768
                covered[position] = true
            }
        }
        let actualCount = covered.filter { $0 }.count
        guard reader.status == .completed, actualCount >= expectedCount-2 else {
            throw Failure(detail: "Pitch probe truncated: \(actualCount)/\(expectedCount) frames at \(start)s.")
        }
        let rms = sqrt(pcm.reduce(0) { $0 + $1*$1 } / Double(pcm.count))
        if allowSilence { return Probe(frequency: 0, ratio: 0, rms: rms, count: actualCount, concentration: 0) }
        guard rms > 0.01 else { throw Failure(detail: "Pitch probe silent.") }
        // Hann-windowed Goertzel search around independently expected bands.
        let samples = pcm.enumerated().map { index, value in
            value * (0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(pcm.count-1)))
        }
        func energy(_ frequency: Int) -> Double {
            let coefficient = 2*cos(2 * .pi * Double(frequency) / Double(rate))
            var prior = 0.0, older = 0.0
            for value in samples {
                let current = value + coefficient*prior - older
                older = prior; prior = current
            }
            return max(0, prior*prior + older*older - coefficient*prior*older)
        }
        var bands: [(Int,Double)] = []
        for center in [220,330,440,495,660,880,990] {
            var best = (center,0.0)
            for frequency in stride(from:center-20, through:center+20, by:5) {
                let power = energy(frequency)
                if power > best.1 { best = (frequency,power) }
            }
            bands.append(best)
        }
        bands.sort { $0.1 > $1.1 }
        let total = samples.reduce(0) { $0 + $1*$1 } * Double(samples.count)
        return Probe(frequency: bands[0].0, ratio: bands[0].1/max(1e-12,bands[1].1), rms: rms, count: actualCount, concentration: bands[0].1/max(1e-12,total))
    }

    /// Reproduce the actual failing gapped timeline without any native
    /// time-stretch reader. Read the original WAV on its physical frame clock,
    /// stream portable varispeed PCM into a disposable WAV, then use Apple's
    /// ordinary AAC encoder. This witness cannot affect shipping exports.
    private static func qualifyDeterministicGap(source: URL, root: URL, preservePitch: Bool = false) async throws -> String {
        let sourceBytes = try Data(contentsOf: source)
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let native = file.processingFormat
        guard file.length == 32_000, native.channelCount == 1, native.sampleRate == 16_000,
              let a = DeterministicPCMSpan(source: 0..<32_000, sourceSupport: 0..<32_000,
                  timeline: 19_200..<67_200, sampleRate: 16_000, channels: 1),
              let b = DeterministicPCMSpan(source: 0..<16_000, sourceSupport: 0..<16_000,
                  timeline: 96_000..<192_000, sampleRate: 16_000, channels: 1)
        else { throw Failure(detail: "Deterministic source format.") }
        let lanes = [DeterministicPCMRenderer(span:a), DeterministicPCMRenderer(span:b)]
        // Preserve-pitch islands use the same source clock at unity rate,
        // followed by bounded waveform-similarity overlap/add. The two
        // independent source ranges deliberately do not share filter support.
        guard let ca = DeterministicPCMSpan(source:a.source, sourceSupport:a.sourceSupport,
                  timeline:0..<96_000,sampleRate:16_000,channels:1),
              let cb = DeterministicPCMSpan(source:b.source, sourceSupport:b.sourceSupport,
                  timeline:0..<48_000,sampleRate:16_000,channels:1),
              let ia = PitchPCMIsland(assetID:UUID(),source:0..<96_000,timeline:a.timeline),
              let ib = PitchPCMIsland(assetID:ia.assetID,source:0..<48_000,timeline:b.timeline)
        else { throw Failure(detail: "Canonical pitch fixture.") }
        let canonical = [DeterministicPCMRenderer(span:ca),DeterministicPCMRenderer(span:cb)]
        let islands = [ia,ib]
        var streams = try islands.enumerated().map {
            try PitchPreservingPCMStream(island:$0.element,
                maximumInputMagnitude:canonical[$0.offset].maximumOutputMagnitude)
        }
        let stem = preservePitch ? "deterministic-preserve" : "deterministic-gap"
        let schema = preservePitch ? "DETERMINISTIC_PCM_PRESERVE_V1" : "DETERMINISTIC_PCM_GAP_V1"
        let wave = root.appendingPathComponent(stem + ".wav")
        let movie = root.appendingPathComponent(stem + ".m4a")
        var cursor: Int64 = 0, chunks = 0, maximumRead = 0
        let expected: Int64 = 240_000
        // Keep the writer's file lifetime in this scope so the RIFF header is
        // finalized before the independent native encoder opens it.
        do {
            let writer = try AVAudioFile(forWriting: wave, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = writer.processingFormat
            guard format.sampleRate == 48_000, format.channelCount == 2,
                  !format.isInterleaved else { throw Failure(detail: "Deterministic output format.") }
            while cursor < expected {
                try Task.checkCancellation()
                let end = min(expected, cursor + 4096)
                func readNative(_ r: Range<Int64>) throws -> [Float] {
                    maximumRead = max(maximumRead, r.count)
                    guard let block = AVAudioPCMBuffer(pcmFormat: native, frameCapacity: AVAudioFrameCount(r.count)) else {
                        throw Failure(detail: "Deterministic native read buffer.")
                    }
                    file.framePosition = r.lowerBound
                    try file.read(into: block, frameCount: AVAudioFrameCount(r.count))
                    guard Int(block.frameLength) == r.count, file.framePosition == r.upperBound,
                          let plane = block.floatChannelData?[0] else { throw Failure(detail: "Deterministic source coverage.") }
                    return Array(UnsafeBufferPointer(start: plane, count: r.count))
                }
                let count = Int(end - cursor)
                let pcm: [Float]
                if preservePitch {
                    var mixed = [Float](repeating:0,count:count*2)
                    for index in islands.indices {
                        let lo = max(cursor,islands[index].timeline.lowerBound)
                        let hi = min(end,islands[index].timeline.upperBound)
                        guard hi > lo else { continue }
                        guard streams[index].emittedFrames == lo-islands[index].timeline.lowerBound
                        else { throw Failure(detail: "Preserve-pitch stream clock mismatch.") }
                        let samples = try streams[index].renderNext(maxFrames:Int(hi-lo)) { r in
                            try canonical[index].render(r,read:readNative)
                        }
                        guard samples.count == Int(hi-lo)*2 else { throw Failure(detail: "Preserve-pitch output extent.") }
                        for i in samples.indices { mixed[Int(lo-cursor)*2+i] += samples[i] }
                    }
                    pcm = mixed
                } else {
                    pcm = try DeterministicPCMMix.render(cursor..<end,lanes:lanes) { _,r in try readNative(r) }
                }
                guard let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                      let left = block.floatChannelData?[0], let right = block.floatChannelData?[1],
                      pcm.count == count * 2 else { throw Failure(detail: "Deterministic stereo output buffer.") }
                for i in 0..<count { left[i] = pcm[2*i]; right[i] = pcm[2*i+1] }
                block.frameLength = AVAudioFrameCount(count)
                try writer.write(from: block)
                cursor = end; chunks += 1
            }
            guard writer.length == expected, !preservePitch || streams.allSatisfy(\.isComplete) else { throw Failure(detail: "Deterministic WAV extent mismatch.") }
        }
        let readback = try AVAudioFile(forReading: wave)
        guard readback.length == expected, readback.fileFormat.sampleRate == 48_000 else {
            throw Failure(detail: "Deterministic WAV readback mismatch.")
        }
        let waveAsset = AVURLAsset(url: wave)
        guard let session = AVAssetExportSession(asset: waveAsset, presetName: AVAssetExportPresetAppleM4A),
              session.supportedFileTypes.contains(.m4a) else { throw Failure(detail: "Deterministic AAC encoder unavailable.") }
        session.timeRange = CMTimeRange(start:.zero,duration:CMTime(value:expected,timescale:48_000))
        try await session.export(to:movie,as:.m4a)
        let encoded = AVURLAsset(url: movie)
        guard abs(try await encoded.load(.duration).seconds - 5) < 0.065 else {
            throw Failure(detail: "Deterministic AAC duration mismatch.")
        }
        // Preserve actual synthetic bytes even if an independent probe fails.
        let fm = FileManager.default
        let prefix = preservePitch ? "Angel-deterministic-preserve" : "Angel-deterministic-gap"
        for (url,ext) in [(wave,".wav"),(movie,".m4a")] {
            let proof = fm.temporaryDirectory.appendingPathComponent(prefix+ext)
            if fm.fileExists(atPath:proof.path) { try fm.removeItem(at:proof) }
            try fm.copyItem(at:url,to:proof)
        }
        var observations: [[String: Any]] = []
        for (name,asset) in [("wav",waveAsset),("aac",encoded)] {
            let early = try await probe(asset:asset,start:0.6)
            let late = try await probe(asset:asset,start:2.4)
            let tail = try await probe(asset:asset,start:3.90,window:0.095)
            let leading = try await probe(asset:asset,start:0.05,window:0.20,allowSilence:true)
            let middle = try await probe(asset:asset,start:1.55,window:0.25,allowSilence:true)
            let trailing = try await probe(asset:asset,start:4.60,window:0.25,allowSilence:true)
            let expectedFast = preservePitch ? 440 : 880
            let expectedSlow = preservePitch ? 440 : 220
            guard abs(early.frequency-expectedFast)<=15, abs(late.frequency-expectedSlow)<=15,
                  abs(tail.frequency-expectedSlow)<=15, tail.count==4560, tail.rms>0.01,
                  max(leading.rms,middle.rms,trailing.rms)<0.01 else {
                throw Failure(detail:"Deterministic \(name) gap/frequency/tail mismatch: \(early.frequency)/\(late.frequency)/\(tail.frequency), \(tail.count).")
            }
            var row: [String:Any] = ["format":name,"fastHz":early.frequency,"slowHz":late.frequency,
                "tailHz":tail.frequency,"tailFrames":tail.count,"tailRMS":tail.rms,
                "gapRMS":[leading.rms,middle.rms,trailing.rms]]
            if preservePitch {
                // In the fast island the final grain is source-anchored. This
                // distinct 990-Hz source marker must not be lost or shifted
                // to the varispeed harmonic. No exact transient claim.
                let marker = try await probe(asset:asset,start:1.36,window:0.035)
                guard abs(marker.frequency-990)<=15,marker.count==1680,marker.rms>0.01 else {
                    throw Failure(detail:"Preserve-pitch \(name) final marker \(marker.frequency) Hz, \(marker.count) frames.")
                }
                row["fastTerminalMarkerHz"] = marker.frequency
                row["fastTerminalMarkerFrames"] = marker.count
            }
            observations.append(row)
        }
        guard try Data(contentsOf:source) == sourceBytes else { throw Failure(detail:"Original source changed.") }
        let data = try JSONSerialization.data(withJSONObject:["schema":schema,"ok":true,
            "frames":expected,"chunks":chunks,"maximumNativeRead":maximumRead,"observations":observations,
            "originalUnchanged":true],options:[.prettyPrinted,.sortedKeys])
        let receipt = preservePitch ? "Angel-deterministic-preserve-receipt.json" : "Angel-deterministic-pcm-receipt.json"
        try data.write(to:fm.temporaryDirectory.appendingPathComponent(receipt),options:.atomic)
        // A separate controlled 48 kHz writer replaces the system M4A
        // preset only in this witness. Keep the prior 44.1 kHz padded file for
        // direct A/B comparison; never hide a failed exact-clock receipt.
        let exactName = preservePitch ? "Angel-exact-preserve" : "Angel-exact-gap"
        let exactReceipt = fm.temporaryDirectory.appendingPathComponent(exactName+"-receipt.json")
        do {
            let exact = root.appendingPathComponent(exactName+".m4a")
            let input = try AVAudioFile(forReading:wave,commonFormat:.pcmFormatFloat32,interleaved:false)
            guard input.length==expected,input.processingFormat.sampleRate==48_000,
                  input.processingFormat.channelCount==2 else { throw Failure(detail:"Exact WAV not canonical.") }
            try await TimelinePCMExport.encodeExactPCM(frameCount:expected,to:exact) { range in
                let count = range.count
                guard let buffer = AVAudioPCMBuffer(pcmFormat:input.processingFormat,frameCapacity:AVAudioFrameCount(count))
                else { throw Failure(detail:"Exact encoder could not allocate input.") }
                input.framePosition=range.lowerBound
                try input.read(into:buffer,frameCount:AVAudioFrameCount(count))
                guard Int(buffer.frameLength)==count,input.framePosition==range.upperBound,
                      let l=buffer.floatChannelData?[0],let r=buffer.floatChannelData?[1]
                else { throw Failure(detail:"Exact encoder read incomplete source.") }
                return (0..<count).flatMap { [l[$0],r[$0]] }
            }
            let proof = fm.temporaryDirectory.appendingPathComponent(exactName+".m4a")
            if fm.fileExists(atPath:proof.path) { try fm.removeItem(at:proof) }
            try fm.copyItem(at:exact,to:proof)
            let asset = AVURLAsset(url:exact)
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType:.audio)
            guard tracks.count==1,let track=tracks.first else { throw Failure(detail:"Exact AAC track count.") }
            let range = try await track.load(.timeRange)
            let formats = try await track.load(.formatDescriptions)
            let expectedTime = CMTime(value:expected,timescale:48_000)
            let observedRate = formats.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mSampleRate } ?? 0
            let early = try await probe(asset:asset,start:0.6)
            let late = try await probe(asset:asset,start:2.4)
            let tail = try await probe(asset:asset,start:3.90,window:0.095)
            let beginning = try await probe(asset:asset,start:0.05,window:0.2,allowSilence:true)
            let middle = try await probe(asset:asset,start:1.55,window:0.25,allowSilence:true)
            let ending = try await probe(asset:asset,start:4.9,window:0.1,allowSilence:true)
            let marker = preservePitch ? try await probe(asset:asset,start:1.36,window:0.035) : nil
            let markerOK = marker.map { abs($0.frequency-990)<=15 && $0.count==1680 && $0.rms>0.01 } ?? true
            let clockOK = duration == expectedTime && range.start == .zero && range.duration == expectedTime && observedRate==48_000
            let signalOK = abs(early.frequency-(preservePitch ? 440 : 880))<=15 &&
                abs(late.frequency-(preservePitch ? 440 : 220))<=15 &&
                abs(tail.frequency-(preservePitch ? 440 : 220))<=15 && tail.count==4560 &&
                tail.rms>0.01 && ending.count==4800 && max(beginning.rms,middle.rms,ending.rms)<0.01 &&
                markerOK
            var evidence: [String:Any] = ["schema":"EXACT_AAC_CLOCK_V1","ok":clockOK && signalOK,
                "sampleRate":observedRate,"duration":duration.seconds,"trackStart":range.start.seconds,
                "trackDuration":range.duration.seconds,"fastHz":early.frequency,"slowHz":late.frequency,
                "activeTailFrames":tail.count,"tailHz":tail.frequency,"endingFrames":ending.count,
                "gapRMS":[beginning.rms,middle.rms,ending.rms]]
            if let marker { evidence["fastTerminalMarkerHz"]=marker.frequency; evidence["fastTerminalMarkerFrames"]=marker.count }
            try JSONSerialization.data(withJSONObject:evidence,options:[.prettyPrinted,.sortedKeys]).write(to:exactReceipt,options:.atomic)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try JSONSerialization.data(withJSONObject:["schema":"EXACT_AAC_CLOCK_V1","ok":false,
                "error":error.localizedDescription]).write(to:exactReceipt,options:.atomic)
        }
        return schema + ": exact 240,000-frame local WAV, native AAC, 4,560-frame active tail and explicit gaps, original sample clock."
    }

    private static func checkCaptionFrames(_ asset: AVAsset, terminalMarker: Bool = false) async throws {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first,
              var sequence = CaptionFrameSequence(durationTicks: 3000) else {
            throw Failure(detail: "Missing captioned picture.")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "Caption picture verification unavailable.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Caption picture reader failed.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var penultimate: (Int,Int,Int)?
        var final: (Int,Int,Int)?
        while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            guard pts.isNumeric, pts.epoch == 0, let picture = CMSampleBufferGetImageBuffer(sample),
                  sequence.acceptNative(value: pts.value, timescale: pts.timescale) != nil else {
                throw Failure(detail: "Caption picture grid mismatch at \(sequence.acceptedCount), \(pts.value)/\(pts.timescale).")
            }
            if terminalMarker && sequence.acceptedCount >= 149 {
                guard CVPixelBufferGetWidth(picture) == 320, CVPixelBufferGetHeight(picture) == 180,
                      CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else {
                    throw Failure(detail: "Cannot inspect terminal pixels.")
                }
                let color: (Int,Int,Int)? = {
                    defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
                    guard let base = CVPixelBufferGetBaseAddress(picture)?.assumingMemoryBound(to: UInt8.self) else { return nil }
                    let offset = 90*CVPixelBufferGetBytesPerRow(picture)+275*4
                    return (Int(base[offset+2]),Int(base[offset+1]),Int(base[offset]))
                }()
                if sequence.acceptedCount == 149 { penultimate = color } else { final = color }
            }
        }
        guard reader.status == .completed, sequence.isComplete else {
            throw Failure(detail: "Captioned output decoded \(sequence.acceptedCount)/150 frames.")
        }
        if terminalMarker {
            guard let a = penultimate, let b = final, a.2 > a.1+40,
                  b.1 > b.2+40, b.1 > b.0+40 else {
                throw Failure(detail: "Final picture marker not recovered: \(String(describing: penultimate)) → \(String(describing: final)).")
            }
        }
    }

    static func qualifySourceClock(root: URL) async throws {
        let source = root.appendingPathComponent("independent-source-clock.wav")
        try DebugAudioMixSmoke.writeDiagnosticWave(source,frequency:440,early:0.1,
                                                    later:0.32,length:2,pitchTailWitness:true)
        // A separate actual local source-clock render. Its receipt remains
        // independent of the still-unqualified native pitch/read routes.
        do { _ = try await qualifyDeterministicGap(source: source, root: root) }
        catch is CancellationError { throw CancellationError() }
        catch {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-deterministic-pcm-receipt.json")
            try JSONSerialization.data(withJSONObject: ["schema":"DETERMINISTIC_PCM_GAP_V1","ok":false,
                "error":error.localizedDescription]).write(to:path,options:.atomic)
        }
        do { _ = try await qualifyDeterministicGap(source:source,root:root,preservePitch:true) }
        catch is CancellationError { throw CancellationError() }
        catch {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-deterministic-preserve-receipt.json")
            try JSONSerialization.data(withJSONObject:["schema":"DETERMINISTIC_PCM_PRESERVE_V1","ok":false,
                "error":error.localizedDescription]).write(to:path,options:.atomic)
        }
    }

    static func run(video: MediaAsset, audio _: MediaAsset, root: URL) async throws -> String {
        // This fixture owns a distinct late-frequency marker and intentional
        // silence; the earlier speed/gain fixture remains untouched.
        let pictureWitness = root.appendingPathComponent("pitch-picture.mov")
        try await DebugPrivacySmoke.writeFixture(pictureWitness, showUntil: 60, pitchTailMarker: true)
        let pictureAsset = try await MediaPipeline.importFile(pictureWitness)
        defer { try? MediaPipeline.discardUncommittedImport(pictureAsset) }
        var markedVideo = pictureAsset
        markedVideo.captionCues = [CaptionCue(startTicks: 600, durationTicks: 600, text: "LATE")]
        let witness = root.appendingPathComponent("pitch-witness.wav")
        try DebugAudioMixSmoke.writeDiagnosticWave(witness, frequency: 440, early: 0.1,
                                                    later: 0.32, length: 2, pitchTailWitness: true)
        let witnessAsset = try await MediaPipeline.importFile(witness)
        defer { try? MediaPipeline.discardUncommittedImport(witnessAsset) }
        let audio = witnessAsset
        let source = try MediaPipeline.mediaURL(for: audio)
        let original = try Data(contentsOf: source)
        let originalPictureURL = try MediaPipeline.mediaURL(for: pictureAsset)
        let originalPicture = try Data(contentsOf: originalPictureURL)
        let reference = try await probe(asset: AVURLAsset(url:source),start:0.3)
        guard abs(reference.frequency-440)<=5, reference.concentration>0.15 else { throw Failure(detail: "Reference test tone is invalid.") }
        let fast = Clip(assetID: video.id, sourceDurationTicks: 1200, playbackSpeed: .double)
        let slow = Clip(assetID: video.id, sourceDurationTicks: 1200, timelineStartTicks: 600, playbackSpeed: .half)
        let fastAudio = Clip(assetID: audio.id, sourceDurationTicks: 1200, track: 1, playbackSpeed: .double)
        let slowAudio = Clip(assetID: audio.id, sourceDurationTicks: 1200, timelineStartTicks: 600, track: 2, playbackSpeed: .half)
        var project = Project(assets: [video,audio], clips: [fast,slow,fastAudio,slowAudio], canvasWidth: 320,canvasHeight: 180)
        // Preserve the alternative source-clock experiment; qualification
        // below must still pass independently on the unmodified graph.
        do { try await DebugScaledPCMProbe.run(project: project, audio: audio, source: source, original: original, root: root) }
        catch is CancellationError { throw CancellationError() }
        catch {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-scaled-pcm-probe-error.json")
            try JSONSerialization.data(withJSONObject: ["error": error.localizedDescription]).write(to: path, options: .atomic)
        }
        var details: [String] = []
        var failures: [String] = []
        for mode in TimelineAudioPitch.allCases {
            project.audioPitch = mode
            let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
            guard reopened == project else { throw Failure(detail: "Pitch mode not persisted.") }
            let prepared = try await MediaPipeline.prepare(reopened)
            let player = prepared.makePlayerItem()
            let expected: AVAudioTimePitchAlgorithm = mode == .preserve ? .spectral : .varispeed
            guard player.audioTimePitchAlgorithm == expected, prepared.timePitch == expected else {
                throw Failure(detail: "Preview and export pitch policies differ.")
            }
            let stem = mode == .preserve ? "preserve" : "follow"
            let movie = root.appendingPathComponent("pitch-\(stem).mp4")
            let sound = root.appendingPathComponent("pitch-\(stem).m4a")
            // Run the independent output paths even when one fails. A single
            // native M4A timing error must not hide a caption writer error (or
            // vice versa). The overall receipt still fails on any error.
            func retain(_ output: URL) throws {
                let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-"+output.lastPathComponent)
                if FileManager.default.fileExists(atPath:proof.path) { try FileManager.default.removeItem(at:proof) }
                try FileManager.default.copyItem(at:output,to:proof)
            }
            var inputs: [(String,AVAsset,AVAudioMix?,AVAudioTimePitchAlgorithm?)] = [
                ("pre-encode",player.asset,player.audioMix,expected)
            ]
            func recordFailure(_ path: String, _ error: Error) throws {
                try Task.checkCancellation()
                failures.append("\(stem) \(path): \(error.localizedDescription)")
            }
            do {
                try await MediaPipeline.export(prepared, to: movie)
                try retain(movie)
                let encoded = AVURLAsset(url: movie)
                let length = try await encoded.load(.duration).seconds
                guard abs(length-5)<0.08 else { throw Failure(detail: "MP4 duration \(length).") }
                try await checkCaptionFrames(encoded)
                inputs.append(("MP4",encoded,nil,nil))
            } catch { try recordFailure("MP4",error) }
            do {
                _ = try await QuickOutput.audio(prepared, durationTicks: 3000, to: sound)
                try retain(sound)
                let encoded = AVURLAsset(url: sound)
                let length = try await encoded.load(.duration).seconds
                guard abs(length-5)<0.065 else { throw Failure(detail: "M4A duration \(length).") }
                inputs.append(("M4A",encoded,nil,nil))
            } catch { try recordFailure("M4A",error) }
            if mode == .followSpeed {
                do {
                    guard let plan = try CaptionBurnPlan.make(project: reopened, style: .classic) else {
                        throw Failure(detail: "Captioned pitch output fixture was not exercised.")
                    }
                    let captioned = root.appendingPathComponent("pitch-captioned.mp4")
                    try await MediaPipeline.export(prepared, to: captioned, captionPlan: plan)
                    try retain(captioned)
                    let asset = AVURLAsset(url: captioned)
                    let length = try await asset.load(.duration).seconds
                    guard abs(length-5)<0.08 else { throw Failure(detail: "Captioned pitch duration \(length).") }
                    try await checkCaptionFrames(asset)
                    inputs.append(("captioned", asset,nil,nil))
                } catch { try recordFailure("captioned",error) }
            }
            if inputs.count != (mode == .followSpeed ? 4 : 3) {
                failures.append("\(stem): missing verified output paths (\(inputs.count)).")
            }
            for (name,av,mix,algorithm) in inputs {
                do {
                    let a = try await probe(asset: av,start: 0.24,mix:mix,algorithm:algorithm)
                    let b = try await probe(asset: av,start: 3.2,mix:mix,algorithm:algorithm)
                    let expectedA = mode == .preserve ? 440 : 880
                    let expectedB = mode == .preserve ? 440 : 220
                    guard abs(a.frequency-expectedA)<=15, abs(b.frequency-expectedB)<=15,
                          a.ratio>4,b.ratio>4, a.concentration>0.04,b.concentration>0.04 else {
                        throw Failure(detail: "frequency \(a.frequency)/\(b.frequency) Hz, ratios \(a.ratio)/\(b.ratio), concentration \(a.concentration)/\(b.concentration), expected \(expectedA)/\(expectedB).")
                    }
                    let tail = try await probe(asset: av,start: 4.42,mix:mix,algorithm:algorithm,window:0.30)
                    let final = try await probe(asset: av,start: 4.86,mix:mix,algorithm:algorithm,window:0.11)
                    let silent = try await probe(asset: av,start: 4.02,mix:mix,algorithm:algorithm,
                                                 window: 0.12,allowSilence:true)
                    let expectedTail = mode == .preserve ? 660 : 330
                    let expectedFinal = mode == .preserve ? 990 : 495
                    guard abs(tail.frequency-expectedTail)<=15, tail.ratio>4,tail.concentration>0.04,
                          abs(final.frequency-expectedFinal)<=15, final.ratio>4, final.concentration>0.04,
                          silent.rms < 0.035 else {
                        throw Failure(detail: "Tail marker \(tail.frequency) Hz (expected \(expectedTail)), RMS \(tail.rms), final marker \(final.frequency) Hz, RMS \(final.rms), authored gap RMS \(silent.rms).")
                    }
                    details.append("\(stem) \(name): \(a.frequency)/\(b.frequency) Hz, RMS \(a.rms)/\(b.rms), ratio \(a.ratio)/\(b.ratio), samples \(a.count)/\(b.count), concentration \(a.concentration)/\(b.concentration), tail \(tail.frequency) Hz RMS \(tail.rms), final \(final.frequency) Hz RMS \(final.rms), gap RMS \(silent.rms)")
                } catch { try recordFailure(name+" probe",error) }
            }
        }
        do {
            // Distinct control: real clip-free leading, interior and trailing
            // gaps, not just silent PCM in a continuous source clip. Keep the
            // original two-speed 24 fps fixture above to reproduce the bug.
            let markedFast = Clip(assetID: markedVideo.id, sourceDurationTicks: 1200, playbackSpeed: .double)
            let markedSlow = Clip(assetID: markedVideo.id, sourceDurationTicks: 1200, timelineStartTicks: 600, playbackSpeed: .half)
            let early = Clip(assetID: audio.id, sourceDurationTicks: 1200, timelineStartTicks: 240, track: 1, playbackSpeed: .double)
            let late = Clip(assetID: audio.id, sourceDurationTicks: 600, timelineStartTicks: 1200, track: 2, playbackSpeed: .half)
            let control = Project(assets:[markedVideo,audio], clips:[markedFast,markedSlow,early,late],
                                  canvasWidth:320,canvasHeight:180,audioPitch:.followSpeed)
            let prepared = try await MediaPipeline.prepare(control)
            let sound = root.appendingPathComponent("pitch-gaps.m4a")
            let movie = root.appendingPathComponent("pitch-gaps.mp4")
            let clean = root.appendingPathComponent("pitch-gaps-clean.mp4")
            // Independently test the previously truncated final active
            // source window (191349..<192000). Do not classify it as silence.
            let player = prepared.makePlayerItem()
            do {
                let sourceTail = try await probe(asset: player.asset, start: 3.90, mix: player.audioMix,
                                                 algorithm: prepared.timePitch, window: 0.095)
                guard abs(sourceTail.frequency-220)<=15, sourceTail.rms>0.01 else {
                    throw Failure(detail:"Gap source tail incorrect: \(sourceTail.frequency)Hz, RMS \(sourceTail.rms).")
                }
                details.append("Gap source tail: \(sourceTail.count) frames, \(sourceTail.frequency)Hz.")
            } catch {
                try Task.checkCancellation()
                // Preserve the exact pre-encode failure and inspect every
                // output path instead of masking unrelated exporter defects.
                failures.append("Gap native source clock: " + error.localizedDescription)
            }
            var completed: [URL] = []
            do {
                _ = try await QuickOutput.audio(prepared,durationTicks:3000,to:sound)
                completed.append(sound)
            } catch {
                try Task.checkCancellation()
                failures.append("Gap M4A: " + error.localizedDescription)
            }
            guard let plan = try CaptionBurnPlan.make(project:control,style:.classic) else {
                throw Failure(detail:"Gap control captions missing.")
            }
            do {
                try await MediaPipeline.export(prepared,to:movie,captionPlan:plan)
                try await checkCaptionFrames(AVURLAsset(url:movie),terminalMarker:true)
                completed.append(movie)
            } catch {
                try Task.checkCancellation()
                failures.append("Gap captioned MP4: " + error.localizedDescription)
            }
            do {
                try await MediaPipeline.export(prepared,to:clean)
                try await checkCaptionFrames(AVURLAsset(url:clean),terminalMarker:true)
                completed.append(clean)
            } catch {
                try Task.checkCancellation()
                failures.append("Gap clean MP4: " + error.localizedDescription)
            }
            for url in completed {
              do {
                let asset = AVURLAsset(url:url)
                guard abs(try await asset.load(.duration).seconds-5)<0.065 else {
                    throw Failure(detail:"Gap control duration changed.")
                }
                let leading = try await probe(asset:asset,start:0.05,window:0.20,allowSilence:true)
                let middle = try await probe(asset:asset,start:1.55,window:0.25,allowSilence:true)
                let trailing = try await probe(asset:asset,start:4.60,window:0.25,allowSilence:true)
                let audible = try await probe(asset:asset,start:2.4)
                let tail = try await probe(asset:asset,start:3.90,window:0.095)
                guard max(leading.rms,middle.rms,trailing.rms)<0.01,
                      abs(audible.frequency-220)<=15, audible.rms>0.01,
                      abs(tail.frequency-220)<=15, tail.rms>0.01 else {
                    throw Failure(detail:"Gap control PCM: \(leading.rms)/\(middle.rms)/\(trailing.rms), audible \(audible.frequency)Hz.")
                }
                let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-"+url.lastPathComponent)
                if FileManager.default.fileExists(atPath:proof.path) { try FileManager.default.removeItem(at:proof) }
                try FileManager.default.copyItem(at:url,to:proof)
                details.append("Actual clip-free gaps and terminal picture marker: \(url.pathExtension) \(leading.rms)/\(middle.rms)/\(trailing.rms), audible \(audible.frequency)Hz, final source \(tail.count) frames \(tail.frequency)Hz")
              } catch {
                try Task.checkCancellation()
                failures.append("Gap \(url.lastPathComponent) probe: " + error.localizedDescription)
              }
            }
        } catch {
            try Task.checkCancellation()
            failures.append("Gap/last-frame control: "+error.localizedDescription)
        }
        guard failures.isEmpty else {
            throw Failure(detail: failures.joined(separator:" | ") + " | Passed independent probes: " + details.joined(separator:"; "))
        }
        guard try Data(contentsOf: source) == original,
              try Data(contentsOf: originalPictureURL) == originalPicture else { throw Failure(detail: "Pitch edit modified original.") }
        return " | AUDIO_PITCH_V1: 440Hz test tone at 2×/0.5×; shared spectral/varispeed policy; 5s duration preserved; original unchanged. " + details.joined(separator:"; ")
    }
}
#endif
