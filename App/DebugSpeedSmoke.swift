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
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "Cannot read native mixed PCM.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Cannot start native mix reader.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var squares = 0.0, count = 0
        var terminalRangeVerified = false
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if !terminalRangeVerified { terminalRangeVerified = try CaptionBurnExport.debugTerminalPCMRange(sample) }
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
        guard terminalRangeVerified else { throw Failure(detail: "Native terminal PCM range-copy witness unavailable.") }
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
        // The shipping graph must route each constant-rate island to its
        // own native lane, while preserving the original four mappings.
        let player = prepared.makePlayerItem()
        let rateTracks = try await player.asset.loadTracks(withMediaType: .audio)
        var actualRateSpans: [CMTimeMapping] = []
        guard rateTracks.count == 4 else {
            throw Failure(detail: "Constant speed fixture used \(rateTracks.count) native audio lanes, expected four.")
        }
        for native in rateTracks {
            guard let track = native as? AVCompositionTrack else {
                throw Failure(detail: "Expected native composition audio lane.")
            }
            let spans = track.segments.filter { !$0.isEmpty }
            guard spans.count == 1, let span = spans.first else {
                throw Failure(detail: "Constant speed fixture mixed or duplicated native audio spans.")
            }
            actualRateSpans.append(span.timeMapping)
        }
        actualRateSpans.sort { $0.target.start < $1.target.start }
        let expectedDurations: [Int64] = [600, 2400, 300, 4800]
        var expectedStart: Int64 = 0
        for (span, expectedLength) in zip(actualRateSpans, expectedDurations) {
            func ticks(_ t: Int64) -> CMTime { CMTime(value: t, timescale: Project.timescale) }
            guard CMTimeCompare(span.source.start, .zero) == 0,
                  CMTimeCompare(span.source.duration, ticks(1200)) == 0,
                  CMTimeCompare(span.target.start, ticks(expectedStart)) == 0,
                  CMTimeCompare(span.target.duration, ticks(expectedLength)) == 0 else {
                throw Failure(detail: "Constant speed source/target mapping mismatch.")
            }
            expectedStart += expectedLength
        }
        let movie = root.appendingPathComponent("speed.mp4")
        do { try await MediaPipeline.export(prepared, to: movie) } catch {
            let native = error as NSError
            throw Failure(detail: "movie \(movie.lastPathComponent) export: \(native.domain)/\(native.code): \(error.localizedDescription)")
        }
        let exported = AVURLAsset(url: movie)
        let decodedDuration = try await exported.load(.duration).seconds
        guard abs(decodedDuration - 13.5) < 0.08,
              try await exported.loadTracks(withMediaType: .audio).count == 1
        else { throw Failure(detail: "Retimed MP4 duration/audio wrong: \(decodedDuration)") }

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
        // The Build 263 native export lost almost seven seconds of the
        // quarter-speed lane. Early RMS windows alone cannot prove it.
        let terminalLoud = try await DebugAudioMixSmoke.rms(movie, start: 12.8)
        let actualAudio = try await exported.loadTracks(withMediaType:.audio)
        guard actualAudio.count == 1, let decodedAudio = actualAudio.first,
              CMTimeRangeGetEnd(try await decodedAudio.load(.timeRange)).seconds >= 13.45,
              terminalLoud > 0.01 else {
            throw Failure(detail:"Retimed MP4 terminal audio coverage or RMS missing: \(terminalLoud).")
        }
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
        do { try await MediaPipeline.export(varPrepared, to: varMovie) } catch {
            let native = error as NSError
            throw Failure(detail: "varMovie \(varMovie.lastPathComponent) export: \(native.domain)/\(native.code): \(error.localizedDescription)")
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
        do { try await MediaPipeline.export(controlPrepared, to: controlMovie) } catch {
            let native = error as NSError
            throw Failure(detail: "controlMovie \(controlMovie.lastPathComponent) export: \(native.domain)/\(native.code): \(error.localizedDescription)")
        }
        let recovered = root.appendingPathComponent("velocity-decode-recovered.mp4")
        do {
            try await MediaPipeline.export(controlPrepared, to: recovered, debugNativeDecodeFailure: true)
        } catch {
            let native = error as NSError
            throw Failure(detail: "Forced native decode recovery failed: \(native.domain)/\(native.code): \(error.localizedDescription)")
        }
        let retainedRecovery = fm.temporaryDirectory.appendingPathComponent("Angel-velocity-decode-recovered.mp4")
        if fm.fileExists(atPath: retainedRecovery.path) { try fm.removeItem(at: retainedRecovery) }
        try fm.copyItem(at: recovered, to: retainedRecovery)
        let recoveredAsset = AVURLAsset(url: recovered)
        let recoveredDuration = try await recoveredAsset.load(.duration).seconds
        let recoveredOn = try contrast(await frame(recoveredAsset, at: 1.0))
        let recoveredOff = try contrast(await frame(recoveredAsset, at: 2.45))
        let recoveredQuiet = try await DebugAudioMixSmoke.rms(recovered, start: 1.4)
        let recoveredLoud = try await DebugAudioMixSmoke.rms(recovered, start: 2.35)
        guard abs(recoveredDuration - 2.75) < 0.08, recoveredOff - recoveredOn > 1200,
              abs(recoveredOn - varPreview) < 650, recoveredQuiet > 0.01,
              recoveredLoud > recoveredQuiet * 1.8,
              try await recoveredAsset.loadTracks(withMediaType: .audio).count == 1,
              try Data(contentsOf: vOriginal) == vBytes, try Data(contentsOf: aOriginal) == aBytes
        else { throw Failure(detail: "Recovered native decode error did not preserve actual source pixels and sound.") }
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
        let curveProof = " | VELOCITY_V1: actual single-clip three-rate MP4 2.75s, source caption 1200→1650, preview/decoded visual step, gain and A/V source energy step, v8 roundtrip and unchanged original; RMS \(varQuiet)→\(varLoud), 50% gain/control ratios \(quietRatio), \(middleRatio), \(loudRatio); independent pre-encode PCM ratio \(preRatio); three exact separate native source/target mappings."
        let silentSplitProof = try await qualifySilentSplit(root: root)
        return "Native 13.5s MP4 at 2×, 0.5×, 4× and 0.25×; observed disappearance in all four, preview/decoded parity, four caption intervals, source gain step aligned at both tested rates, split/reopen and original bytes preserved. RMS fast \(fastQuiet)→\(fastLoud), slow \(slowQuiet)→\(slowLoud), terminal quarter-rate \(terminalLoud). RETIMED_AUDIO_EXTENT_V1. TERMINAL_PCM_PREFIX_V1. No pitch or optical-flow guarantee. RETIMED_DECODE_RECOVERY_V1: injected observed decoder error, actual independently decoded replacement MP4 picture/audio and original source bytes verified." + curveProof + smoothProof + freezeProof + silentSplitProof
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
        do { try await MediaPipeline.export(prepared, to: movie) } catch {
            let native = error as NSError
            throw Failure(detail: "movie \(movie.lastPathComponent) export: \(native.domain)/\(native.code): \(error.localizedDescription)")
        }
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
        do { try await MediaPipeline.export(prepared, to: movie) } catch {
            let native = error as NSError
            throw Failure(detail: "movie \(movie.lastPathComponent) export: \(native.domain)/\(native.code): \(error.localizedDescription)")
        }
        let decoded = AVURLAsset(url: movie)
        let duration = try await decoded.load(.duration).seconds
        let early = try contrast(await frame(decoded, at: 0.4))
        let later = try contrast(await frame(decoded, at: 2.2))
        let preview = try contrast(await frame(player.asset, at: 0.4, composition: player.videoComposition))
        // Preserve the actual deficient candidate, before any assertion.
        let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-velocity-smooth.mp4")
        if FileManager.default.fileExists(atPath: proof.path) { try FileManager.default.removeItem(at: proof) }
        try FileManager.default.copyItem(at: movie, to: proof)
        let quiet = try await DebugAudioMixSmoke.rms(movie,start: 0.2)
        let middle = try await DebugAudioMixSmoke.rms(movie,start: 1.1)
        let loud = try await DebugAudioMixSmoke.rms(movie,start: 2.1)
        guard abs(duration-2.5) < 0.08, later-early > 1200,
              abs(early-present) < 650, abs(later-absent) < 650, abs(preview-early) < 650,
              quiet > 0.01, middle > 0.006, loud > quiet*1.6 else {
            // Compare the same physical time windows in the native graph
            // and the independent writer. Neither diagnostic waives the
            // original shipping-output assertion.
            var evidence = [String]()
            for start in [0.2, 1.1, 2.1] {
                do { let value = try await mixRMS(player,start:start); evidence.append("preencode \(start)=\(value)") }
                catch { evidence.append("preencode \(start) failed: " + error.localizedDescription) }
            }
            let alternative = root.appendingPathComponent("smooth-alternative.mp4")
            do {
                try await MediaPipeline.debugExactRender(prepared,to:alternative)
                let retained = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-velocity-smooth-alternative.mp4")
                if FileManager.default.fileExists(atPath: retained.path) { try FileManager.default.removeItem(at: retained) }
                try FileManager.default.copyItem(at: alternative,to:retained)
                for start in [0.2, 1.1, 2.1] {
                    let value = try await DebugAudioMixSmoke.rms(alternative,start:start)
                    evidence.append("exact \(start)=\(value)")
                }
            } catch { evidence.append("exact writer failed: " + error.localizedDescription) }
            throw Failure(detail: "Smooth join actual MP4 failed: duration \(duration), contrasts \(early)/\(later), source \(present)/\(absent), preview \(preview), PCM \(quiet)/\(middle)/\(loud). " + evidence.joined(separator:" | "))
        }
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
        do { try await MediaPipeline.export(after, to: movie) } catch {
            let native = error as NSError
            throw Failure(detail: "movie \(movie.lastPathComponent) export: \(native.domain)/\(native.code): \(error.localizedDescription)")
        }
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

}
#endif
