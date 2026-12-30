#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import AudioToolbox
import CoreMedia
import EditingCore

/// Actual native preview + MP4 decode at four playback speeds. The expected
/// object disappearance and audio energy change are known independently.
@MainActor
enum DebugSpeedSmoke {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static func frame(_ av: AVAsset, at seconds: Double,
                              composition: AVVideoComposition? = nil) async throws -> CGImage {
        let gen = AVAssetImageGenerator(asset: av)
        gen.videoComposition = composition
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return try await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    private static func contrast(_ image: CGImage) throws -> Int {
        var sum = 0
        for y in [78, 86, 94, 102] {
            for x in [64, 72, 80, 88, 96] {
                guard let part = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
                      let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let data = ctx.data?.assumingMemoryBound(to: UInt8.self)
                else { throw Failure(detail: "Cannot sample retimed video.") }
                ctx.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                sum += withExtendedLifetime(ctx) { max(0, Int(data[2]) - Int(data[0])) }
            }
        }
        // Blue field has high B-R; checkerboard reduces it.
        return sum
    }

    /// Read actual pre-encode mixed PCM through AVAssetReader, independently
    /// of AVAssetExportSession and the MP4 RMS window. Synthetic fixture only.
    private static func mixRMS(_ item: AVPlayerItem, start: Double) async throws -> Double {
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: item.asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                       duration: CMTime(value: 12_000, timescale: 48_000))
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = item.audioMix
        output.audioTimePitchAlgorithm = item.audioTimePitchAlgorithm
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "Cannot read native mixed PCM.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Cannot start native mix reader.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var squares = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure(detail: "Mixed PCM lacks data.") }
            let bytes = CMBlockBufferGetDataLength(block)
            guard bytes > 0, bytes <= 2 * 1024 * 1024, bytes.isMultiple(of: 2)
            else { throw Failure(detail: "Unexpected native PCM size.") }
            var pcm = [Int16](repeating: 0, count: bytes / 2)
            let status = pcm.withUnsafeMutableBytes { raw -> OSStatus in
                guard let address = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: address)
            }
            guard status == noErr else { throw Failure(detail: "Mixed PCM copy failed.") }
            for value in pcm {
                let v = Double(Int16(littleEndian: value)) / 32768
                squares += v * v
            }
            count += pcm.count
        }
        guard reader.status == .completed, (19_200...33_600).contains(count)
        else { throw Failure(detail: "Native mixed PCM coverage failed: \(count) samples.") }
        return sqrt(squares / Double(count))
    }

    /// The actual native composition must contain exactly the expected
    /// source/target mappings on three distinct tracks, not duplicated
    /// overlapping audio. All times compare rationally.
    private static func verifyMappedAudio(_ item: AVPlayerItem) async throws {
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 3, item.audioMix?.inputParameters.count == 3,
              let params = item.audioMix?.inputParameters,
              Set(params.map(\.trackID)) == Set(tracks.map(\.trackID))
        else { throw Failure(detail: "Variable-rate audio did not use three independent native rate lanes.") }
        var mappings: [CMTimeMapping] = []
        for track in tracks {
            guard let compositionTrack = track as? AVCompositionTrack else { throw Failure(detail: "Expected composition audio track.") }
            let spans = compositionTrack.segments.filter { !$0.isEmpty }
            guard spans.count == 1, let span = spans.first else { throw Failure(detail: "Variable fixture had duplicate/merged source spans.") }
            mappings.append(span.timeMapping)
        }
        mappings.sort { $0.target.start < $1.target.start }
        let expected: [(Int64,Int64,Int64,Int64)] = [(0,600,0,1200),(600,300,1200,150),(900,300,1350,300)]
        func t(_ value: Int64) -> CMTime { CMTime(value:value,timescale:Project.timescale) }
        for (m,e) in zip(mappings,expected) {
            guard CMTimeCompare(m.source.start,t(e.0)) == 0, CMTimeCompare(m.source.duration,t(e.1)) == 0,
                  CMTimeCompare(m.target.start,t(e.2)) == 0, CMTimeCompare(m.target.duration,t(e.3)) == 0
            else { throw Failure(detail: "Native variable-rate source/target audio mapping mismatch.") }
        }
    }

    static func run() async throws -> String {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("AngelSpeed-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        // Capture the independent source-clock/encoder evidence first, even
        // if the separately mandatory legacy native gate times out later.
        try await DebugPitchSmoke.qualifySourceClock(root:root)
        let videoURL = root.appendingPathComponent("reference.mov")
        let audioURL = root.appendingPathComponent("diagnostic.wav")
        try await DebugPrivacySmoke.writeFixture(videoURL, showUntil: 24)
        try DebugAudioMixSmoke.writeDiagnosticWave(audioURL, frequency: 440, early: 0.1, later: 0.32, length: 2)
        let video = try await MediaPipeline.importFile(videoURL)
        defer { try? MediaPipeline.discardUncommittedImport(video) }
        let audio = try await MediaPipeline.importFile(audioURL)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        let vOriginal = try MediaPipeline.mediaURL(for: video), aOriginal = try MediaPipeline.mediaURL(for: audio)
        let vBytes = try Data(contentsOf: vOriginal), aBytes = try Data(contentsOf: aOriginal)
        try await DebugTerminalAudioDiagnostic.run(url: aOriginal, original: aBytes)
        let nativePhaseProof = try await DebugTerminalAudioDiagnostic.qualifyPhase(root: root, original: aBytes)
        // Preserve the result of the independent picture control without
        // preventing the actual audio regression from being exercised.
        let splitPictureResult: Result<String, Error>
        do { splitPictureResult = .success(try await qualifySilentSplit(root: root)) }
        catch is CancellationError { throw CancellationError() }
        catch { splitPictureResult = .failure(error) }
        let splitReceipt = fm.temporaryDirectory.appendingPathComponent("Angel-silent-split-receipt.json")
        let splitEvidence: [String: Any]
        switch splitPictureResult {
        case .success(let proof): splitEvidence = ["ok": true, "observations": [proof]]
        case .failure(let error): splitEvidence = ["ok": false, "observations": [error.localizedDescription]]
        }
        try JSONSerialization.data(withJSONObject: splitEvidence).write(to: splitReceipt, options: .atomic)
        guard video.durationTicks >= 1200, audio.durationTicks >= 1200 else {
            throw Failure(detail: "Source fixture is shorter than 2 seconds.")
        }
        var captioned = video
        captioned.captionCues = [CaptionCue(startTicks: 600, durationTicks: 600, text: "LATE")]
        let speeds: [PlaybackSpeed] = [.double, .half, .quadruple, .quarter]
        var p = Project(assets: [captioned, audio], canvasWidth: 320, canvasHeight: 180)
        var at: Int64 = 0
        var probes: [(present: Double, absent: Double)] = []
        for speed in speeds {
            let videoClip = Clip(assetID: video.id, sourceDurationTicks: 1200,
                                 timelineStartTicks: at, playbackSpeed: speed)
            let audioClip = Clip(assetID: audio.id, sourceDurationTicks: 1200,
                                 timelineStartTicks: at, track: 1, playbackSpeed: speed)
            p.clips += [videoClip, audioClip]
            let duration = videoClip.timelineDurationTicks
            let start = Double(at) / 600
            probes.append((start + Double(duration) / 3000, start + Double(duration) * 0.8 / 600))
            at += duration
        }
        try p.validate()
        // Source anchored gain on the half-speed clip; with independent
        // samples the source level step must also move to the correct time.
        try p.setAudioEnvelope(clipID: p.clips[3].id, gainPercent: 50, fadeInTicks: 0, fadeOutTicks: 0)
        let originalHalf = p.clips[2]
        _ = try p.split(clipID: originalHalf.id, atTimelineTick: originalHalf.timelineStartTicks + 1200)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        guard reopened == p else { throw Failure(detail: "Playback rates lost after save/reopen.") }
        let captions = try CaptionTimeline.projected(project: reopened)
        guard captions.map(\.startTicks) == [300, 1800, 3150, 5700],
              captions.map(\.durationTicks) == [300, 1200, 150, 2400]
        else { throw Failure(detail: "Caption times did not follow the retimed source.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        let movie = root.appendingPathComponent("speed.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let exported = AVURLAsset(url: movie)
        let decodedDuration = try await exported.load(.duration).seconds
        guard abs(decodedDuration - 13.5) < 0.08,
              try await exported.loadTracks(withMediaType: .audio).count == 1
        else { throw Failure(detail: "Retimed MP4 duration/audio wrong: \(decodedDuration)") }

        // Independent decoded grid: Build 198 ended at 401/405. Inspect
        // all 405 actual output samples and compare every final four tick
        // image with the original composed preview, not a held final frame.
        guard let track = try await exported.loadTracks(withMediaType: .video).first,
              var grid = CaptionFrameSequence(durationTicks: 8100) else {
            throw Failure(detail: "Missing retimed video track.")
        }
        let reader = try AVAssetReader(asset:exported)
        let output = AVAssetReaderTrackOutput(track:track,outputSettings:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData=false
        guard reader.canAdd(output) else {throw Failure(detail:"Cannot decode retimed frame grid.")}
        reader.add(output)
        guard reader.startReading() else {throw reader.error ?? Failure(detail:"Retimed frame reader failed.")}
        defer {if reader.status == .reading {reader.cancelReading()}}
        while let sample=autoreleasepool(invoking:{output.copyNextSampleBuffer()}) {
            try Task.checkCancellation()
            let pts=CMSampleBufferGetOutputPresentationTimeStamp(sample)
            guard pts.isNumeric,pts.epoch==0,CMSampleBufferGetImageBuffer(sample) != nil,
                  grid.acceptNative(value:pts.value,timescale:pts.timescale) != nil else {
                throw Failure(detail:"Retimed frame grid mismatch at \(grid.acceptedCount).")
            }
        }
        guard reader.status == .completed,grid.isComplete,grid.acceptedCount==405 else {
            throw Failure(detail:"Retimed decoded grid \(grid.acceptedCount)/405.")
        }
        let player = prepared.makePlayerItem()
        for i in 401..<405 {
            let time=Double(i)/30
            let observed=try contrast(await frame(exported,at:time))
            let expected=try contrast(await frame(player.asset,at:time,composition:player.videoComposition))
            guard abs(expected-observed)<650 else {
                throw Failure(detail:"Terminal frame \(i) mismatch: \(expected)/\(observed).")
            }
        }
        let tailProof=fm.temporaryDirectory.appendingPathComponent("Angel-speed-tail.mp4")
        if fm.fileExists(atPath:tailProof.path) {try fm.removeItem(at:tailProof)}
        try fm.copyItem(at:movie,to:tailProof)

        let raw = AVURLAsset(url: vOriginal)
        let present = try contrast(await frame(raw, at: 0.5))
        let absent = try contrast(await frame(raw, at: 1.5))
        guard absent - present > 1500 else { throw Failure(detail: "Fixture lacks positive/negative picture contrast.") }
        for probe in probes {
            let on = try contrast(await frame(exported, at: probe.present))
            let off = try contrast(await frame(exported, at: probe.absent))
            let preview = try contrast(await frame(player.asset, at: probe.present, composition: player.videoComposition))
            guard off - on > 1200, abs(preview - on) < 650 else {
                throw Failure(detail: "Retimed picture/preview mismatch: \(probe.present)s, \(on) vs \(off), preview \(preview).")
            }
        }
        let fastQuiet = try await DebugAudioMixSmoke.rms(movie, start: 0.1)
        let fastLoud = try await DebugAudioMixSmoke.rms(movie, start: 0.65)
        let slowQuiet = try await DebugAudioMixSmoke.rms(movie, start: 1.5)
        let slowLoud = try await DebugAudioMixSmoke.rms(movie, start: 3.5)
        guard fastQuiet > 0.01, fastLoud > fastQuiet * 1.8,
              slowQuiet > 0.004, slowLoud > slowQuiet * 1.8,
              (0.25...0.8).contains(slowLoud / fastLoud),
              try Data(contentsOf: vOriginal) == vBytes, try Data(contentsOf: aOriginal) == aBytes
        else { throw Failure(detail: "Retimed source audio/gain or original preservation failed: \(fastQuiet), \(fastLoud), \(slowQuiet), \(slowLoud).") }
        // A single actual clip changes rate twice. The source's known
        // visual and audio discontinuities must move to the same timeline
        // boundary and the saved v8 curve must survive decoding.
        guard let slow = VelocityPiece(sourceTicks: 600, timelineTicks: 1200),
              let fast = VelocityPiece(sourceTicks: 300, timelineTicks: 150),
              let normal = VelocityPiece(sourceTicks: 300, timelineTicks: 300),
              let curve = VelocityPlan(pieces: [slow, fast, normal])
        else { throw Failure(detail: "Invalid variable-rate fixture.") }
        let picture = Clip(assetID: video.id, sourceDurationTicks: 1200, velocityPlan: curve)
        let sound = Clip(assetID: audio.id, sourceDurationTicks: 1200, track: 1, velocityPlan: curve)
        var velocity = Project(assets: [captioned, audio], clips: [picture, sound], canvasWidth: 320, canvasHeight: 180)
        try velocity.setAudioEnvelope(clipID: sound.id, gainPercent: 50, fadeInTicks: 0, fadeOutTicks: 0)
        let v8 = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(velocity))
        guard v8 == velocity, try CaptionTimeline.projected(project: v8).map(\.startTicks) == [1200],
              try CaptionTimeline.projected(project: v8).map(\.durationTicks) == [450]
        else { throw Failure(detail: "Variable rate/caption persisted incorrectly.") }
        let varPrepared = try await MediaPipeline.prepare(v8)
        let varMovie = root.appendingPathComponent("velocity.mp4")
        do {
            try await MediaPipeline.export(varPrepared, to: varMovie)
        } catch {
            // Preserve a second independent read at the actual failing phase.
            try? await DebugTerminalAudioDiagnostic.run(url: aOriginal, original: aBytes, phase: "after-variable-export-error")
            throw error
        }
        let varAsset = AVURLAsset(url: varMovie)
        let varDuration = try await varAsset.load(.duration).seconds
        let varPlayer = varPrepared.makePlayerItem()
        let varPresent = try contrast(await frame(varAsset, at: 1.0))
        let varAbsent = try contrast(await frame(varAsset, at: 2.45))
        let varPreview = try contrast(await frame(varPlayer.asset, at: 1.0, composition: varPlayer.videoComposition))
        let varQuiet = try await DebugAudioMixSmoke.rms(varMovie, start: 1.4)
        let varLoud = try await DebugAudioMixSmoke.rms(varMovie, start: 2.35)
        // Same exact rate plan and source, without gain. Comparing decoded
        // samples against the control catches an ignored gain envelope even
        // when the source's quiet/loud step would pass on its own.
        let control = Project(assets: [captioned, audio], clips: [picture, sound], canvasWidth: 320, canvasHeight: 180)
        let controlPrepared = try await MediaPipeline.prepare(control)
        let controlMovie = root.appendingPathComponent("velocity-control.mp4")
        let neutralPlayer = controlPrepared.makePlayerItem()
        try await verifyMappedAudio(neutralPlayer)
        try await verifyMappedAudio(varPlayer)
        // Force the exact native fallback even on SDKs where the first
        // mixed reader returns every sample. These were the omitted samples
        // in Build 220, not a synthetic zero pad or a repeated waveform.
        let tailEnd:Int64=132000,tailStart:Int64=131856
        let halfTracks=try await varPlayer.asset.loadTracks(withMediaType:.audio)
        let unityTracks=try await neutralPlayer.asset.loadTracks(withMediaType:.audio)
        let recoveredHalf: [CMSampleBuffer], recoveredUnity: [CMSampleBuffer]
        do {
            recoveredHalf=try await TimelinePCMExport.recoverUnitySuffix(tracks:halfTracks,mix:varPlayer.audioMix,start:tailStart,end:tailEnd)
            recoveredUnity=try await TimelinePCMExport.recoverUnitySuffix(tracks:unityTracks,mix:neutralPlayer.audioMix,start:tailStart,end:tailEnd)
        } catch {
            try? await DebugTerminalAudioDiagnostic.run(url: aOriginal, original: aBytes, phase: "after-forced-suffix-error")
            throw error
        }
        let halfTail=try terminalRMS(recoveredHalf,expected:144)
        let unityTail=try terminalRMS(recoveredUnity,expected:144)
        let tailRatio=halfTail/unityTail
        guard unityTail>0.02,halfTail>0.01,(0.35...0.65).contains(tailRatio) else {
            throw Failure(detail:"Terminal native source energy \(halfTail)/\(unityTail).")
        }
        try await MediaPipeline.export(controlPrepared, to: controlMovie)
        let halfDecoded=try await AudioEvidence.beatSamples(url:varMovie,start:Double(tailStart)/48000,duration:Double(tailEnd-tailStart)/48000)
        let unityDecoded=try await AudioEvidence.beatSamples(url:controlMovie,start:Double(tailStart)/48000,duration:Double(tailEnd-tailStart)/48000)
        guard halfDecoded.count==1,unityDecoded.count==1,
              let hd=halfDecoded.first?.audioRMS,let ud=unityDecoded.first?.audioRMS,
              hd>0.005,ud>0.01,(0.25...0.85).contains(hd/ud) else {
            throw Failure(detail:"Exact decoded output terminal audio was incomplete or lost gain.")
        }
        // These are synthetic fixtures, never operator media. Keep both
        // encoded outputs in the disposable simulator for failure analysis.
        for (source, name) in [(varMovie, "Angel-velocity-half.mp4"),
                               (controlMovie, "Angel-velocity-unity.mp4")] {
            let proof = fm.temporaryDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: proof.path) { try fm.removeItem(at: proof) }
            try fm.copyItem(at: source, to: proof)
        }
        let controlQuiet = try await DebugAudioMixSmoke.rms(controlMovie, start: 1.4)
        let controlLoud = try await DebugAudioMixSmoke.rms(controlMovie, start: 2.35)
        let quietRatio = varQuiet / controlQuiet, loudRatio = varLoud / controlLoud
        // Include the actual middle (2x) piece, not only the first and final.
        let varMiddle = try await DebugAudioMixSmoke.rms(varMovie, start: 2)
        let controlMiddle = try await DebugAudioMixSmoke.rms(controlMovie, start: 2)
        let middleRatio = varMiddle / controlMiddle
        // Native mixture before AAC export; if the final encode fails again,
        // the retained proof and these values distinguish composition/reader
        // from the export session's output path.
        let preHalf = try await mixRMS(varPlayer, start: 2.35)
        let preUnity = try await mixRMS(neutralPlayer, start: 2.35)
        let preRatio = preHalf / preUnity
        guard preUnity > 0.01, (0.35...0.65).contains(preRatio),
              controlQuiet > 0.01, controlMiddle > 0.01, controlLoud > 0.01,
              (0.35...0.65).contains(middleRatio),
              (0.35...0.65).contains(quietRatio), (0.35...0.65).contains(loudRatio),
              abs(varDuration - 2.75) < 0.08,
              try await varAsset.loadTracks(withMediaType: .audio).count == 1,
              varAbsent - varPresent > 1200, abs(varPreview - varPresent) < 650,
              varQuiet > 0.004, varLoud > varQuiet * 1.8,
              try Data(contentsOf: vOriginal) == vBytes, try Data(contentsOf: aOriginal) == aBytes
        else { throw Failure(detail: "Variable-rate native MP4 parity, duration, audio or original bytes failed; gain ratios \(quietRatio), \(middleRatio), \(loudRatio); mixed RMS \(varQuiet), \(varMiddle), \(varLoud); unity RMS \(controlQuiet), \(controlMiddle), \(controlLoud); duration \(varDuration), pre-encode native mix \(preHalf)/\(preUnity).") }
        let smoothProof = try await qualifySmooth(video: captioned, audio: audio, root: root,
                                                   present: present, absent: absent)
        let freezeProof = try await qualifyFreeze(video: captioned, audio: audio, root: root,
                                                  originalVideo: vOriginal, originalAudio: aOriginal)
        let pitchProof = try await DebugPitchSmoke.run(video: captioned, audio: audio, root: root)
        let reverseProof = try await qualifyReverse(video: video,root:root)
        let curveProof = " | VELOCITY_V1: actual single-clip three-rate MP4 2.75s, source caption 1200→1650, preview/decoded visual step, gain and A/V source energy step, v8 roundtrip and unchanged original; RMS \(varQuiet)→\(varLoud), 50% gain/control ratios \(quietRatio), \(middleRatio), \(loudRatio); independent pre-encode PCM ratio \(preRatio); three exact separate native source/target mappings."
        let splitPictureProof = try splitPictureResult.get()
        return "Native 13.5s MP4 at 2×, 0.5×, 4× and 0.25×; observed disappearance in all four, preview/decoded parity, four caption intervals, source gain step aligned at both tested rates, split/reopen and original bytes preserved. RMS fast \(fastQuiet)→\(fastLoud), slow \(slowQuiet)→\(slowLoud). No optical-flow guarantee. VIDEO_TERMINAL_GRID_V1: independently decoded 405 exact frames; four terminal preview/output samples agree." + " | AUDIO_TERMINAL_SOURCE_V1: actual independent 144-frame unity suffix; recovered half/unity RMS \(halfTail)/\(unityTail); decoded terminal ratios \(hd)/\(ud), source and authored gain preserved." + nativePhaseProof + splitPictureProof + curveProof + smoothProof + freezeProof + pitchProof + reverseProof
    }

    /// Reproduce the separate no-reframe control: 60 source frames at
    /// 30 fps, two exact velocity pieces, split at their boundary, portrait
    /// output, no audio. The final source frame carries a unique color.
    private static func qualifySilentSplit(root: URL) async throws -> String {
        let source = root.appendingPathComponent("silent-split-input.mp4")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360
        ])
        guard writer.canAdd(input) else { throw Failure(detail: "Silent split source input.") }
        writer.add(input)
        guard writer.startWriting() else { throw Failure(detail: "Silent split source writer.") }
        writer.startSession(atSourceTime: .zero)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        guard let pool = adaptor.pixelBufferPool else { throw Failure(detail: "Silent split source pool.") }
        for i in 0..<60 {
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing, ProcessInfo.processInfo.systemUptime < deadline else {
                    throw Failure(detail: "Silent split source stalled.")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
                  let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
            else { throw Failure(detail: "Silent split source buffer.") }
            let drawn: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return false }
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<360 { for x in 0..<640 {
                    let o = y * stride + x * 4
                    base[o] = i == 59 ? 24 : 220
                    base[o+1] = i == 59 ? 230 : 24
                    base[o+2] = 24
                    base[o+3] = 255
                }}
                return true
            }()
            guard drawn, adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 30)) else {
                throw Failure(detail: "Silent split source append.")
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 60, timescale: 30))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure(detail: "Silent split source incomplete.") }
        let asset = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let original = try MediaPipeline.mediaURL(for: asset)
        let bytes = try Data(contentsOf: original)
        guard asset.durationTicks == 1200,
              let fast = VelocityPiece(sourceTicks: 600, timelineTicks: 300),
              let slow = VelocityPiece(sourceTicks: 600, timelineTicks: 1200),
              let velocity = VelocityPlan(pieces: [fast, slow]) else { throw Failure(detail: "Silent split source timing.") }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1200, velocityPlan: velocity)
        var project = Project(assets: [asset], clips: [clip], canvasWidth: 360, canvasHeight: 640)
        try project.validate()
        try project.split(clipID: clip.id, atTimelineTick: 300)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        guard project == reopened else { throw Failure(detail: "Silent split reopen changed graph.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        // Same graph through the previous clean MP4 preset. An SDK can
        // sometimes produce all frames; report rather than require failure.
        // The shipping output must independently pass the exact frame gate.
        var rawControl = "unavailable"
        let oldMovie = root.appendingPathComponent("silent-split-native-control.mp4")
        let player = prepared.makePlayerItem()
        if let legacy = AVAssetExportSession(asset: player.asset, presetName: AVAssetExportPresetHighestQuality) {
            do {
                legacy.videoComposition = player.videoComposition
                legacy.audioMix = player.audioMix
                legacy.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: 1500, timescale: 600))
                legacy.shouldOptimizeForNetworkUse = true
                try await legacy.export(to: oldMovie, as: .mp4)
                let oldAsset = AVURLAsset(url: oldMovie)
                guard let track = try await oldAsset.loadTracks(withMediaType: .video).first else {
                    throw Failure(detail: "Native control video track missing.")
                }
                let reader = try AVAssetReader(asset: oldAsset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ])
                guard reader.canAdd(output) else { throw Failure(detail: "Native control reader unavailable.") }
                reader.add(output)
                guard reader.startReading() else { throw Failure(detail: "Native control reader failed.") }
                defer { if reader.status == .reading { reader.cancelReading() } }
                var count = 0, last = CMTime.invalid
                while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
                    try Task.checkCancellation()
                    guard count < 90 else { throw Failure(detail: "Native control exceeded fixture bound.") }
                    count += 1
                    last = CMSampleBufferGetPresentationTimeStamp(sample)
                }
                guard reader.status == .completed else { throw Failure(detail: "Native control incomplete read.") }
                rawControl = "\(count)/75 frames, last PTS \(last.value)/\(last.timescale)"
                let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-silent-split-native-control.mp4")
                if FileManager.default.fileExists(atPath: proof.path) { try FileManager.default.removeItem(at: proof) }
                try FileManager.default.copyItem(at: oldMovie, to: proof)
            } catch is CancellationError { throw CancellationError() }
            catch { rawControl = "failed: \(error.localizedDescription)" }
        }
        let movie = root.appendingPathComponent("silent-split.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-silent-split.mp4")
        if FileManager.default.fileExists(atPath: proof.path) { try FileManager.default.removeItem(at: proof) }
        try FileManager.default.copyItem(at: movie, to: proof)
        let encoded = AVURLAsset(url: movie)
        let tracks = try await encoded.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first,
              try await encoded.loadTracks(withMediaType: .audio).isEmpty,
              var sequence = CaptionFrameSequence(durationTicks: 1500) else { throw Failure(detail: "Silent split output tracks.") }
        let reader = try AVAssetReader(asset: encoded)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        guard reader.canAdd(output) else { throw Failure(detail: "Silent split output reader.") }
        reader.add(output)
        guard reader.startReading() else { throw Failure(detail: "Silent split reader start.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var terminalColors: [[Int]] = []
        while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.isNumeric, pts.epoch == 0,
                  sequence.acceptNative(value: pts.value, timescale: pts.timescale) != nil,
                  let buffer = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetWidth(buffer) == 360, CVPixelBufferGetHeight(buffer) == 640
            else { throw Failure(detail: "Silent split grid mismatch at \(sequence.acceptedCount).") }
            if sequence.acceptedCount >= 73 {
                guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                    throw Failure(detail: "Silent split pixel lock.")
                }
                let color: [Int]? = {
                    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                    guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
                    let o = 320 * CVPixelBufferGetBytesPerRow(buffer) + 180 * 4
                    return [Int(base[o+2]), Int(base[o+1]), Int(base[o])]
                }()
                guard let color else { throw Failure(detail: "Silent split pixel data.") }
                terminalColors.append(color)
            }
        }
        guard reader.status == .completed, sequence.isComplete, sequence.acceptedCount == 75,
              terminalColors.count == 3, terminalColors[0][2] > terminalColors[0][1] + 50,
              terminalColors[1...].allSatisfy({ $0[1] > $0[2] + 50 && $0[1] > $0[0] + 50 }),
              try Data(contentsOf: original) == bytes else {
            throw Failure(detail: "Silent split decoded \(sequence.acceptedCount)/75 frames, terminal colors \(terminalColors).")
        }
        return " | SILENT_SPLIT_GRID_V1: actual 60-frame silent two-rate source split at 300 ticks, 75 sequential portrait output frames and distinct final marker at both final ticks, source unchanged. Native preset control: \(rawControl)."
    }

    private static func terminalRMS(_ buffers:[CMSampleBuffer],expected:Int) throws -> Double {
        var squares=0.0, count=0
        for sample in buffers {
            guard let block=CMSampleBufferGetDataBuffer(sample) else {throw Failure(detail:"Missing terminal PCM bytes.")}
            let bytes=CMBlockBufferGetDataLength(block)
            guard bytes==CMSampleBufferGetNumSamples(sample)*4 else {throw Failure(detail:"Invalid terminal PCM layout.")}
            var values=[Int16](repeating:0,count:bytes/2)
            let status=values.withUnsafeMutableBytes { raw -> OSStatus in
                guard let address=raw.baseAddress else {return -1}
                return CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:bytes,destination:address)
            }
            guard status == noErr else {throw Failure(detail:"Could not copy terminal PCM.")}
            for value in values {let v=Double(Int16(littleEndian:value))/32768;squares += v*v}
            count+=values.count
        }
        guard count==expected*2 else {throw Failure(detail:"Terminal PCM count \(count)/\(expected*2).")}
        return sqrt(squares/Double(count))
    }

    private static func qualifySmooth(video: MediaAsset, audio: MediaAsset, root: URL,
                                      present: Int, absent: Int) async throws -> String {
        guard let left = VelocityPiece(sourceTicks: 600, timelineTicks: 1200),
              let right = VelocityPiece(sourceTicks: 600, timelineTicks: 300),
              let baseline = VelocityPlan(pieces: [left,right]) else {
            throw Failure(detail: "Invalid smooth join baseline.")
        }
        var draft = VelocityDraft(plan: baseline)
        guard let smoothing = draft.smoothWithNext(at: 0, maximumWindow: 480),
              smoothing.transitionSteps == 8, draft.timelineDuration == 1500,
              let expected = draft.plan.nativeSpans(sourceStart: 0, timelineStart: 0) else {
            throw Failure(detail: "Smooth join did not preserve the exact source/output clock.")
        }
        let picture = Clip(assetID: video.id, sourceDurationTicks: 1200, velocityPlan: draft.plan)
        let sound = Clip(assetID: audio.id, sourceDurationTicks: 1200, track: 1, velocityPlan: draft.plan)
        let project = Project(assets: [video,audio], clips: [picture,sound], canvasWidth: 320, canvasHeight: 180)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        guard project == reopened, let map = picture.timeMap, let late = map.timelineBoundary(atSourceTick: 600),
              try CaptionTimeline.projected(project: reopened).map(\.startTicks) == [late],
              late < 1200 else { throw Failure(detail: "Smooth join did not preserve caption or persisted timing.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        let player = prepared.makePlayerItem()
        let tracks = try await player.asset.loadTracks(withMediaType: .audio)
        var mappings: [CMTimeMapping] = []
        guard tracks.count <= 4 else { throw Failure(detail: "Smooth join exceeded the bounded native audio lanes.") }
        for track in tracks {
            guard let native = track as? AVCompositionTrack else { throw Failure(detail: "Expected native composition track.") }
            mappings += native.segments.filter { !$0.isEmpty }.map(\.timeMapping)
        }
        mappings.sort { $0.target.start < $1.target.start }
        guard mappings.count == expected.count else { throw Failure(detail: "Smooth join lost or duplicated native audio spans.") }
        func t(_ value: Int64) -> CMTime { CMTime(value: value, timescale: Project.timescale) }
        for (m,e) in zip(mappings,expected) {
            guard CMTimeCompare(m.source.start,t(e.sourceStart)) == 0,
                  CMTimeCompare(m.source.duration,t(e.sourceDuration)) == 0,
                  CMTimeCompare(m.target.start,t(e.timelineStart)) == 0,
                  CMTimeCompare(m.target.duration,t(e.timelineDuration)) == 0 else {
                throw Failure(detail: "Smooth join native span clock mismatch.")
            }
        }
        let movie = root.appendingPathComponent("velocity-smooth.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = AVURLAsset(url: movie)
        let duration = try await decoded.load(.duration).seconds
        let early = try contrast(await frame(decoded, at: 0.4))
        let later = try contrast(await frame(decoded, at: 2.2))
        let preview = try contrast(await frame(player.asset, at: 0.4, composition: player.videoComposition))
        let quiet = try await DebugAudioMixSmoke.rms(movie,start: 0.2)
        let middle = try await DebugAudioMixSmoke.rms(movie,start: 1.1)
        let loud = try await DebugAudioMixSmoke.rms(movie,start: 2.1)
        guard abs(duration-2.5) < 0.08, later-early > 1200,
              abs(early-present) < 650, abs(later-absent) < 650, abs(preview-early) < 650,
              quiet > 0.01, middle > 0.006, loud > quiet*1.6 else {
            throw Failure(detail: "Smooth join actual MP4 failed: duration \(duration), contrasts \(early)/\(later), PCM \(quiet)/\(middle)/\(loud).")
        }
        let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-velocity-smooth.mp4")
        if FileManager.default.fileExists(atPath: proof.path) { try FileManager.default.removeItem(at: proof) }
        try FileManager.default.copyItem(at: movie, to: proof)
        return " | VELOCITY_SMOOTH_JOIN_V1: eight eased native rational steps, \(mappings.count) exact audio mappings in \(tracks.count) lanes, 2.5s unchanged, caption at \(late), decoded and preview picture parity; PCM \(quiet)/\(middle)/\(loud). No continuous interpolation or pitch claim."
    }


    private static func qualifyFreeze(video: MediaAsset, audio: MediaAsset, root: URL,
                                      originalVideo: URL, originalAudio: URL) async throws -> String {
        let vBytes = try Data(contentsOf: originalVideo), aBytes = try Data(contentsOf: originalAudio)
        guard let region = UnitRegion(x: 0.65,y: 0.3,width: 0.3,height: 0.4),
              let mask = PrivacyMask(style: .cover, region: region) else {
            throw Failure(detail: "Invalid freeze privacy fixture.")
        }
        let clip = Clip(assetID: video.id, sourceDurationTicks: 1200, privacyMask: mask)
        let sound = Clip(assetID: audio.id, sourceDurationTicks: 1200, track: 1)
        let project = Project(assets:[video,audio], clips:[clip,sound], canvasWidth:320, canvasHeight:180)
        let prepared = try await MediaPipeline.prepare(project)
        let before = prepared.makePlayerItem()
        let captured = try await frame(before.asset, at: 0.6, composition: before.videoComposition)
        let expected = try contrast(captured)
        func brightness(_ image: CGImage) throws -> Int {
            guard let part = image.cropping(to:CGRect(x:240,y:90,width:1,height:1)),
                  let ctx = CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = ctx.data?.assumingMemoryBound(to: UInt8.self)
            else { throw Failure(detail: "Cannot sample freeze cover pixel.") }
            ctx.draw(part,in:CGRect(x:0,y:0,width:1,height:1))
            return withExtendedLifetime(ctx) { max(Int(data[0]),max(Int(data[1]),Int(data[2]))) }
        }
        let raw = try await frame(AVURLAsset(url:originalVideo), at:0.6)
        guard try brightness(raw) > 100, try brightness(captured) < 40 else {
            throw Failure(detail: "Freeze source privacy witness missing.")
        }
        let result = try await FreezeFrameMedia.create(project: project, selectedClipID: clip.id,
                                                        playhead: 367, duration: 600, prepared: prepared)
        defer { try? MediaPipeline.discardUncommittedImport(result.imported) }
        let stillURL = try MediaPipeline.mediaURL(for: result.imported)
        guard let source = CGImageSourceCreateWithURL(stillURL as CFURL,nil),
              let still = CGImageSourceCreateImageAtIndex(source,0,nil), try brightness(still) < 40 else {
            throw Failure(detail: "Frozen still exposed a covered source pixel.")
        }
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(result.project))
        guard reopened == result.project,
              let frozen = reopened.clips.first(where: { $0.id == result.clipID }),
              frozen.timelineStartTicks == 360, frozen.sourceDurationTicks == 600,
              try CaptionTimeline.projected(project: reopened).map(\.startTicks) == [1200] else {
            throw Failure(detail: "Freeze frame did not preserve the rounded playhead and caption clock.")
        }
        let after = try await MediaPipeline.prepare(reopened)
        let player = after.makePlayerItem()
        let movie = root.appendingPathComponent("freeze.mp4")
        try await MediaPipeline.export(after, to: movie)
        let decoded = AVURLAsset(url: movie)
        let duration = try await decoded.load(.duration).seconds
        let firstFrame = try await frame(decoded, at:0.7)
        let first = try contrast(firstFrame)
        guard try brightness(firstFrame) < 40 else { throw Failure(detail: "Frozen MP4 exposed cover pixel.") }
        let last = try contrast(await frame(decoded, at: 1.4))
        let preview = try contrast(await frame(player.asset, at: 1.0, composition: player.videoComposition))
        let resumed = try contrast(await frame(decoded, at: 2.2))
        let pre = try await DebugAudioMixSmoke.rms(movie,start: 0.2)
        let silent = try await DebugAudioMixSmoke.rms(movie,start: 0.9)
        let post = try await DebugAudioMixSmoke.rms(movie,start: 2.2)
        guard abs(duration-3) < 0.08, abs(first-expected) < 650, abs(last-first) < 650,
              abs(preview-first) < 650, resumed-first > 1200,
              pre > 0.01, silent < pre*0.1, post > pre*1.6,
              try Data(contentsOf: originalVideo) == vBytes, try Data(contentsOf: originalAudio) == aBytes else {
            throw Failure(detail: "Freeze output mismatch: duration \(duration), held \(first)/\(last)/\(preview), resumed \(resumed), audio \(pre)/\(silent)/\(post).")
        }
        var history = try ProjectHistory(project)
        try history.edit { $0 = reopened }
        history.undo()
        guard history.current == project else { throw Failure(detail: "Freeze undo failed.") }
        history.redo()
        guard history.current == reopened else { throw Failure(detail: "Freeze redo failed.") }
        let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-freeze.mp4")
        if FileManager.default.fileExists(atPath: proof.path) { try FileManager.default.removeItem(at: proof) }
        try FileManager.default.copyItem(at: movie, to: proof)
        return " | FREEZE_FRAME_V1: actual clean frame held 1s, preview/MP4 contrast \(first)/\(last)/\(preview), resumed \(resumed), audio before/hold/after \(pre)/\(silent)/\(post), caption gap, held privacy cover in owned PNG and MP4, 3s total, undo/redo and source bytes verified."
    }


    /// Real stereo test tone with deliberately different energy per channel.
    /// No soundtrack or model, just synthetic samples and known intervals.
    private static func writeReverseTestWave(_ url:URL)throws {
        let rate=48_000,count=rate*2
        var data=Data();data.reserveCapacity(44+count*4)
        func text(_ s:String){data.append(contentsOf:s.utf8)}
        func u32(_ v:UInt32){var n=v.littleEndian;withUnsafeBytes(of:&n){data.append(contentsOf:$0)}}
        func u16(_ v:UInt16){var n=v.littleEndian;withUnsafeBytes(of:&n){data.append(contentsOf:$0)}}
        text("RIFF");u32(UInt32(36+count*4));text("WAVEfmt ");u32(16);u16(1);u16(2)
        u32(UInt32(rate));u32(UInt32(rate*4));u16(4);u16(16);text("data");u32(UInt32(count*4))
        for i in 0..<count {
            let time=Double(i)/Double(rate), early=i<rate
            let a=sin(time*2 * .pi*330)*(early ? 0.26:0.035)
            let b=sin(time*2 * .pi*660)*(early ? 0.035:0.26)
            u16(UInt16(bitPattern:Int16(a*32767)));u16(UInt16(bitPattern:Int16(b*32767)))
        }
        try data.write(to:url,options:.atomic)
    }

    private static func channelEnergy(_ url:URL,start:Double)async throws -> (Double,Double) {
        let asset=AVURLAsset(url:url)
        let tracks=try await asset.loadTracks(withMediaType:.audio)
        guard tracks.count==1,let track=tracks.first else {throw Failure(detail:"Reverse evidence lacks audio.")}
        let reader=try AVAssetReader(asset:asset)
        reader.timeRange=CMTimeRange(start:CMTime(seconds:start,preferredTimescale:48_000),duration:CMTime(value:12_000,timescale:48_000))
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[
            AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:48_000,AVNumberOfChannelsKey:2,
            AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false
        ])
        guard reader.canAdd(output) else {throw Failure(detail:"Reverse evidence PCM decoder unavailable.")}
        reader.add(output);guard reader.startReading() else {throw reader.error ?? Failure(detail:"Reverse evidence reader failed.")}
        defer {if reader.status == .reading {reader.cancelReading()}}
        var left=0.0,right=0.0,count=0
        while let sample=output.copyNextSampleBuffer() {
            guard let block=CMSampleBufferGetDataBuffer(sample) else {throw Failure(detail:"Reverse evidence PCM missing.")}
            let bytes=CMBlockBufferGetDataLength(block)
            guard bytes>0,bytes.isMultiple(of:4),bytes<=192_000 else {throw Failure(detail:"Reverse evidence invalid PCM size.")}
            var audio=[Int16](repeating:0,count:bytes/2)
            let status=audio.withUnsafeMutableBytes{raw -> OSStatus in
                guard let address=raw.baseAddress else {return -1}
                return CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:bytes,destination:address)
            }
            guard status==noErr else {throw Failure(detail:"Reverse evidence PCM copy failed.")}
            for i in stride(from:0,to:audio.count,by:2){
                let a=Double(Int16(littleEndian:audio[i]))/32768,b=Double(Int16(littleEndian:audio[i+1]))/32768
                left+=a*a;right+=b*b;count+=1
            }
        }
        guard reader.status == .completed,(10_000...14_000).contains(count) else {throw Failure(detail:"Reverse evidence PCM coverage \(count).")}
        return (sqrt(left/Double(count)),sqrt(right/Double(count)))
    }

    private static func qualifyReverse(video:MediaAsset,root:URL) async throws -> String {
        let sourceVideo=try MediaPipeline.mediaURL(for:video),originalBytes=try Data(contentsOf:sourceVideo)
        let wav=root.appendingPathComponent("reverse-stereo.wav")
        try writeReverseTestWave(wav)
        let sound=try await MediaPipeline.importFile(wav)
        defer {try? MediaPipeline.discardUncommittedImport(sound)}
        let sourceProject=Project(assets:[video,sound],clips:[
            Clip(assetID:video.id,sourceDurationTicks:1200),Clip(assetID:sound.id,sourceDurationTicks:1200,track:1)
        ],canvasWidth:320,canvasHeight:180)
        let sourceMovie=root.appendingPathComponent("reverse-source.mp4")
        let prepared=try await MediaPipeline.prepare(sourceProject)
        try await MediaPipeline.export(prepared,to:sourceMovie)
        let input=try await MediaPipeline.importFile(sourceMovie)
        defer {try? MediaPipeline.discardUncommittedImport(input)}
        let originalURL=try MediaPipeline.mediaURL(for:input),sourceBytes=try Data(contentsOf:originalURL)
        let front=try await channelEnergy(originalURL,start:0.25),back=try await channelEnergy(originalURL,start:1.40)
        guard front.0>front.1*3,back.1>back.0*3 else {throw Failure(detail:"Reverse stereo source is not asymmetric: \(front)/\(back).")}
        guard let region=UnitRegion(x:0.65,y:0.3,width:0.3,height:0.4),let mask=PrivacyMask(style:.cover,region:region) else {throw Failure(detail:"Reverse privacy witness invalid.")}
        let clip=Clip(assetID:input.id,sourceStartTicks:120,sourceDurationTicks:900,privacyMask:mask)
        let project=Project(assets:[input],clips:[clip],canvasWidth:320,canvasHeight:180)
        let result=try await ReverseCopyMedia.create(project:project,selectedClipID:clip.id)
        defer {try? MediaPipeline.discardUncommittedImport(result.imported)}
        let direct=try MediaPipeline.mediaURL(for:result.imported)
        let reversed=AVURLAsset(url:direct)
        let earlyImage=try await frame(reversed,at:0.2),lateImage=try await frame(reversed,at:1.2)
        let early=try contrast(earlyImage),late=try contrast(lateImage)
        func brightness(_ image:CGImage)throws->Int {
            guard let sample=image.cropping(to:CGRect(x:240,y:90,width:1,height:1)),
                  let ctx=CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data=ctx.data?.assumingMemoryBound(to:UInt8.self) else {throw Failure(detail:"Cannot sample reverse mask.")}
            ctx.draw(sample,in:CGRect(x:0,y:0,width:1,height:1))
            return withExtendedLifetime(ctx){max(Int(data[0]),max(Int(data[1]),Int(data[2])))}
        }
        let firstAudio=try await channelEnergy(direct,start:0.15),lastAudio=try await channelEnergy(direct,start:1.05)
        let duration=try await reversed.load(.duration).seconds
        let reopened=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(result.project))
        guard early-late>1200,try brightness(earlyImage)<40,try brightness(lateImage)<40,
              firstAudio.1>firstAudio.0*2,lastAudio.0>lastAudio.1*2,
              abs(duration-1.5)<0.04,reopened==result.project,
              reopened.clips[0].timelineDurationTicks==900,reopened.clips[0].id==clip.id,
              reopened.clips[0].privacyMask==nil,reopened.assets.first==input else {
            throw Failure(detail:"Reverse output mismatch: visual \(early)/\(late), stereo \(firstAudio)/\(lastAudio), duration \(duration).")
        }
        let playback=try await MediaPipeline.prepare(reopened)
        let item=playback.makePlayerItem()
        let preview=try contrast(await frame(item.asset,at:0.2,composition:item.videoComposition))
        guard abs(preview-early)<650 else {throw Failure(detail:"Reverse derived asset/preview mismatch.")}
        var history=try ProjectHistory(project)
        try history.edit{$0=reopened};history.undo()
        guard history.current==project else {throw Failure(detail:"Reverse undo failed.")}
        history.redo()
        guard history.current==reopened,try Data(contentsOf:originalURL)==sourceBytes,
              try Data(contentsOf:sourceVideo)==originalBytes else {throw Failure(detail:"Reverse redo or original source failed.")}
        // Also qualify a portrait, silent source. No phantom audio track.
        let portraitClip=Clip(assetID:video.id,sourceStartTicks:0,sourceDurationTicks:600)
        let portrait=Project(assets:[video],clips:[portraitClip],canvasWidth:180,canvasHeight:320)
        let portraitResult=try await ReverseCopyMedia.create(project:portrait,selectedClipID:portraitClip.id)
        defer {try? MediaPipeline.discardUncommittedImport(portraitResult.imported)}
        let portraitURL=try MediaPipeline.mediaURL(for:portraitResult.imported)
        let portraitAV=AVURLAsset(url:portraitURL)
        let portraitTracks=try await portraitAV.loadTracks(withMediaType:.video)
        let portraitAudio=try await portraitAV.loadTracks(withMediaType:.audio)
        guard portraitTracks.count==1,let track=portraitTracks.first,portraitAudio.isEmpty,
              try await track.load(.naturalSize)==CGSize(width:180,height:320) else {throw Failure(detail:"Reverse portrait or silence failed.")}
        for (name,url) in [("Angel-reverse-copy.mp4",direct),("Angel-reverse-portrait.mp4",portraitURL)] {
            let proof=FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at:proof);try FileManager.default.copyItem(at:url,to:proof)
        }
        return " | REVERSE_COPY_V1: actual trimmed 45-frame 1.5s reversed copy, picture \(early)/\(late), preview \(preview), stereo early \(firstAudio) late \(lastAudio), mask baked, silent 180×320 portrait, exact timeline, undo/redo and original bytes."
    }

}
#endif
