#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import CoreGraphics
import EditingCore

/// Native end-to-end synthetic recorded-video fixture. Test tones are diagnostic
/// signals, not music; no footage, people, user media or external resources.
@MainActor
enum DebugHighlightSmoke {
    struct Receipt: Codable { let ok: Bool; let observations: [String] }
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    static func run() async {
        let fm = FileManager.default
        do {
            let folder = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            let path = folder.appendingPathComponent("ZXC-highlight-receipt.json")
            try? fm.removeItem(at: path)
            var notes: [String] = []
            var success = false
            do {
                try await qualify(notes: &notes)
                success = true
            } catch {
                notes.append("Failure: " + error.localizedDescription)
            }
            let bytes = try JSONEncoder().encode(Receipt(ok: success, observations: notes))
            try bytes.write(to: path, options: .atomic)
            print("ZXC highlight smoke: " + String(decoding: bytes, as: UTF8.self))
        } catch { print("ZXC highlight smoke receipt failed: \(error)") }
    }

    private static func qualify(notes: inout [String]) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-highlight-"+UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let video = root.appendingPathComponent("video.mov")
        let audio = root.appendingPathComponent("evidence.wav")
        let muxed = root.appendingPathComponent("synthetic.mp4")
        try await writeVideo(video)
        try writeAudio(audio)
        let direct = try await AudioEvidence.samples(url: audio, start: 10.31, duration: 0.53)
        guard direct.count == 3, let first = direct.first, let last = direct.last,
              abs(first.time - 0.125) < 0.002, abs(last.time - 0.515) < 0.002,
              direct.allSatisfy({ sample in
                  guard let rms = sample.audioRMS else { return false }
                  return rms > 0.54 && rms < 0.62
              }) else {
            throw Failure(detail: "Anti-phase stereo partial-bin RMS or range alignment did not match.")
        }
        notes.append("Anti-phase stereo retains RMS with three disjoint partial-range bins.")
        try await mux(video: video, audio: audio, target: muxed)
        let asset = try await MediaPipeline.importFile(muxed)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks)
        let originalURL = try MediaPipeline.mediaURL(for: asset)
        // The small synthetic fixture may be compared byte-for-byte; never
        // read a user's real recording wholesale in this diagnostic.
        let originalBytes = try Data(contentsOf: originalURL)
        let originalClip = clip
        let freshStarted = ProcessInfo.processInfo.systemUptime
        let full = try await HighlightScan.suggest(asset: asset, clip: clip, profile: .highlights)
        let freshMS = (ProcessInfo.processInfo.systemUptime - freshStarted) * 1_000
        guard !full.cacheHit, full.observationCount > 0 else {
            throw Failure(detail: "A distinct imported asset must start with a nonempty fresh evidence scan.")
        }
        let repeatedStarted = ProcessInfo.processInfo.systemUptime
        let repeated = try await HighlightScan.suggest(asset: asset, clip: clip, profile: .highlights)
        let repeatedMS = (ProcessInfo.processInfo.systemUptime - repeatedStarted) * 1_000
        guard repeated.cacheHit, repeated.observationCount == full.observationCount,
              repeated.suggestions == full.suggestions else {
            throw Failure(detail: "Repeat highlight analysis did not reuse exactly the same observations and suggestions.")
        }
        notes.append("Fresh evidence: \(full.observationCount) observations; second same-profile query was a cache hit with exactly equal suggestions.")
        notes.append(String(format: "Monotonic elapsed: fresh highlights %.3f ms; repeat highlights %.3f ms.", freshMS, repeatedMS))
        let results = full.suggestions
        for hit in results {
            notes.append("Candidate \(hit.peakTime)s [\(hit.start), \(hit.end)] score \(hit.score) cues \(hit.evidence.map(\.rawValue))")
        }
        let trueEvent = results.filter { $0.peakTime >= 10.0 && $0.peakTime <= 13.2 &&
            $0.evidence.contains(.audio) && $0.evidence.contains(.motion) }
        guard trueEvent.count == 1, results.count == 1,
              let selected = trueEvent.first, selected.start <= 11.5, selected.end >= 11.0 else {
            throw Failure(detail: "Expected exactly one dual-cue suggestion near 11s; audio-only at 6s and motion-only at 16s must not be suggested.")
        }
        notes.append("One dual-cue video suggestion; two negative-control single-cue events suppressed.")

        // Reuse the measurements but change what they mean: removal of known
        // quiet intervals proposes the retained windows, not the quiet gaps.
        // Our fixture contains known quiet < .03 RMS, nearly static video,
        // sound-only, motion-only, and paired events. No generated evidence
        // or fabricated zeroes are passed directly into the planner.
        let pacingStarted = ProcessInfo.processInfo.systemUptime
        let quiet = try await HighlightScan.suggest(asset: asset, clip: clip, profile: .removeSilence)
        let pacingMS = (ProcessInfo.processInfo.systemUptime - pacingStarted) * 1_000
        notes.append(String(format: "Monotonic elapsed: cached cross-profile pacing %.3f ms.", pacingMS))
        guard quiet.cacheHit, quiet.observationCount == full.observationCount else {
            throw Failure(detail: "Switching to remove silence must reuse the measured evidence tape.")
        }
        let keep = quiet.suggestions
        let seconds = Double(clip.sourceDurationTicks) / Double(Project.timescale)
        guard !keep.isEmpty,
              keep.allSatisfy({ $0.start.isFinite && $0.end.isFinite &&
                  $0.start >= 0 && $0.start < $0.end && $0.end <= seconds }),
              zip(keep, keep.dropFirst()).allSatisfy({ $0.0.end <= $0.1.start }),
              keep.reduce(0.0, { $0 + $1.end - $1.start }) < seconds else {
            throw Failure(detail: "Known quiet spans should produce nonempty, ordered, bounded retained windows.")
        }
        for time in [6.5, 11.5, 17.5] {
            guard keep.contains(where: { $0.start <= time && time < $0.end }) else {
                throw Failure(detail: "Remove silence discarded known activity at \(time)s (one cue alone is enough to protect it).")
            }
        }
        let quietProbes = [3.0, 8.5, 14.5]
        let removed = quietProbes.filter { time in
            !keep.contains(where: { $0.start <= time && time < $0.end })
        }
        // Native decode uncertainty can legitimately protect a bin. Require
        // real evidence of removing a quiet interior without insisting that
        // every theoretically quiet bin was observed by the decoder.
        guard !removed.isEmpty else {
            throw Failure(detail: "Remove silence failed to exclude any synthetic quiet interior.")
        }
        notes.append("Remove silence kept all three active probes and excluded \(removed.count)/3 quiet interior probes.")
        let wholeProject = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        guard let pacing = HighlightReviewRequest(original: clip, asset: asset, project: wholeProject,
                suggestions: keep, profile: .removeSilence, cacheHit: quiet.cacheHit,
                observationCount: quiet.observationCount),
              pacing.candidates.count == keep.count else {
            throw Failure(detail: "Pacing review did not preserve all proposed retained windows.")
        }
        let scale = Double(Project.timescale)
        for (window, candidate) in zip(keep, pacing.candidates) {
            let from = Int64((window.start * scale).rounded())
            let to = Int64((window.end * scale).rounded())
            let preview = pacing.previewProject(candidate)
            guard candidate.sourceStartTicks == clip.sourceStartTicks + from,
                  candidate.durationTicks == to - from,
                  candidate.sourceStartTicks + candidate.durationTicks <= clip.sourceStartTicks + clip.sourceDurationTicks,
                  preview.clips.first?.sourceStartTicks == candidate.sourceStartTicks,
                  preview.clips.first?.sourceDurationTicks == candidate.durationTicks else {
                throw Failure(detail: "Pacing review did not map a retained window to its exact source ticks.")
            }
            try preview.validate()
        }
        notes.append("Remove silence reused \(quiet.observationCount) observations; retained ordered windows: " +
                     keep.map { "[\($0.start), \($0.end))" }.joined(separator: ", "))
        // The separate, direct montage-export action uses the same transient
        // project builder as the review sheet, without editing the workspace.
        let montage = try pacing.montageProject(ids: pacing.candidates.map(\.id))
        let orderedMontage = montage.clips.sorted { $0.timelineStartTicks < $1.timelineStartTicks }
        var endTick: Int64 = 0
        guard orderedMontage.count == pacing.candidates.count else {
            throw Failure(detail: "Montage must include all accepted review windows.")
        }
        for item in orderedMontage {
            guard item.timelineStartTicks == endTick, item.assetID == asset.id,
                  item.visualLayout == clip.visualLayout else {
                throw Failure(detail: "Direct montage is not gapless or lost the source framing.")
            }
            endTick += item.sourceDurationTicks
        }
        guard endTick > 0, endTick < clip.sourceDurationTicks else {
            throw Failure(detail: "Direct montage duration did not shorten the source.")
        }
        let montageURL = root.appendingPathComponent("direct-montage.mp4")
        let render = try await MediaPipeline.prepare(montage)
        try await MediaPipeline.export(render, to: montageURL)
        let actualMontage = AVURLAsset(url: montageURL)
        let actualDuration = try await actualMontage.load(.duration).seconds
        let actualAudio = try await actualMontage.loadTracks(withMediaType: .audio)
        guard actualDuration.isFinite, abs(actualDuration - Double(endTick) / scale) <= 0.1,
              !actualAudio.isEmpty else {
            throw Failure(detail: "Exported montage has wrong duration or missing audio.")
        }
        notes.append("Direct gapless montage MP4 verified: \(actualDuration)s, original project unchanged.")

        let trimmed = Clip(assetID: asset.id, sourceStartTicks: Int64(Project.timescale)*8,
                           sourceDurationTicks: Int64(Project.timescale)*7)
        let changedRange = try await HighlightScan.suggest(asset: asset, clip: trimmed, profile: .highlights)
        guard !changedRange.cacheHit, changedRange.observationCount > 0 else {
            throw Failure(detail: "A different source range incorrectly reused full-clip evidence.")
        }
        let inner = changedRange.suggestions
        guard inner.count == 1, let localized = inner.first,
              localized.peakTime >= 2.0, localized.peakTime <= 5.2,
              localized.start >= 0, localized.end <= 7 else {
            throw Failure(detail: "Trimmed highlight timestamps were not relative to the selected source range.")
        }
        let project = Project(assets: [asset], clips: [trimmed], canvasWidth: 320, canvasHeight: 180)
        guard let review = HighlightReviewRequest(original: trimmed, asset: asset, project: project, suggestions: inner),
              let candidate = review.candidates.first,
              candidate.sourceStartTicks >= trimmed.sourceStartTicks,
              candidate.sourceStartTicks + candidate.durationTicks <= trimmed.sourceStartTicks + trimmed.sourceDurationTicks,
              review.previewProject(candidate).clips.first?.sourceStartTicks == candidate.sourceStartTicks else {
            throw Failure(detail: "Highlight review did not correctly project relative suggestions to real source ticks.")
        }
        try review.previewProject(candidate).validate()
        notes.append("Trimmed 8–15s event at \(localized.peakTime)s; review converts to actual source ticks.")

        // A one-tick offset with the same duration may produce nearly the
        // same semantic ranking, but its exact source clock/key is different.
        // A second scan of that exact key is required to hit the new tape.
        let shifted = Clip(assetID: asset.id, sourceStartTicks: trimmed.sourceStartTicks + 1,
                           sourceDurationTicks: trimmed.sourceDurationTicks)
        let shiftedFirst = try await HighlightScan.suggest(asset: asset, clip: shifted, profile: .highlights)
        guard !shiftedFirst.cacheHit, shiftedFirst.observationCount > 0,
              !shiftedFirst.suggestions.isEmpty,
              shiftedFirst.suggestions.allSatisfy({ $0.start >= 0 && $0.start < $0.end &&
                  $0.end <= 7 && $0.peakTime >= $0.start && $0.peakTime < $0.end }) else {
            throw Failure(detail: "One-tick shifted trim must miss the old exact key and remain source-relative.")
        }
        let shiftedAgain = try await HighlightScan.suggest(asset: asset, clip: shifted, profile: .highlights)
        guard shiftedAgain.cacheHit, shiftedAgain.observationCount == shiftedFirst.observationCount,
              shiftedAgain.suggestions == shiftedFirst.suggestions,
              clip == originalClip, project.clips == [trimmed], wholeProject.clips == [clip],
              try Data(contentsOf: originalURL) == originalBytes else {
            throw Failure(detail: "Shifted key replay changed evidence, source bytes or the source clip/project ranges.")
        }
        notes.append("Shift by one source tick: cache miss, exact repeat hit, original file byte-identical and clip ranges unchanged.")
    }

    private static func writeAudio(_ path: URL) throws {
        let rate = 16_000, seconds = 20, count = rate * seconds
        var data = Data()
        data.reserveCapacity(44 + count*4)
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        func u32(_ v: UInt32) { var q = v.littleEndian; withUnsafeBytes(of: &q) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var q = v.littleEndian; withUnsafeBytes(of: &q) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(UInt32(36 + count*4)); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(2); u32(UInt32(rate)); u32(UInt32(rate*4)); u16(4); u16(16)
        text("data"); u32(UInt32(count*4))
        for index in 0..<count {
            let t = Double(index) / Double(rate)
            let loud = (6..<7).contains(t) || (10.25..<12.75).contains(t)
            let scale = loud ? 0.82 : 0.022
            let sample = Int16((sin(t * 2 * .pi * 440) * scale * Double(Int16.max)).rounded())
            u16(UInt16(bitPattern: sample)); u16(UInt16(bitPattern: -sample))
        }
        try data.write(to: path, options: .atomic)
    }

    private static func writeVideo(_ path: URL) async throws {
        let w = 320, h = 180, fps = 16, frames = 20*fps
        let writer = try AVAssetWriter(outputURL: path, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        guard writer.canAdd(input) else { throw Failure(detail: "Cannot add video input.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(detail: "Cannot start video fixture.") }
        writer.startSession(atSourceTime: .zero)
        var finished = false
        defer { if !finished, writer.status == .writing { writer.cancelWriting() } }
        guard let pool = adaptor.pixelBufferPool else { throw Failure(detail: "No pixel buffer pool.") }
        for i in 0..<frames {
            try Task.checkCancellation()
            let deadline = Date().addingTimeInterval(30)
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard Date() < deadline, writer.status == .writing else { throw writer.error ?? Failure(detail: "Video writer timed out.") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let b = buffer else {
                throw Failure(detail: "Video fixture buffer unavailable.")
            }
            let t = Double(i)/Double(fps)
            let pattern = (10.25..<12.75).contains(t) || (16.25..<18.75).contains(t)
            guard CVPixelBufferLockBaseAddress(b, []) == kCVReturnSuccess else { throw Failure(detail: "Pixel lock failed.") }
            let result: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(b, []) }
                guard let context = CGContext(data: CVPixelBufferGetBaseAddress(b), width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
                // Sustained spatial motion, not a global luminance flash.
                // Quarter-second phase inversion aligns with the short-clip
                // sampler while keeping display-average intensity constant.
                context.setFillColor(red: 0.44, green: 0.44, blue: 0.44, alpha: 1)
                context.fill(CGRect(x: 0,y: 0,width: w,height: h))
                if pattern {
                    let phase = i / (fps / 4)
                    for y in 0..<6 {
                        for x in 0..<8 {
                            let shade: CGFloat = ((x+y+phase) % 2 == 0) ? 0.92 : 0.06
                            context.setFillColor(red: shade, green: shade, blue: shade, alpha: 1)
                            context.fill(CGRect(x: x*(w/8), y: y*(h/6), width: w/8, height: h/6))
                        }
                    }
                } else {
                    context.setFillColor(red: 0.3, green: 0.6, blue: 0.8, alpha: 1)
                    context.fill(CGRect(x: 12 + i % 8, y: 12, width: 16, height: 16))
                }
                return true
            }()
            guard result, adaptor.append(b, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))) else {
                throw writer.error ?? Failure(detail: "Video fixture frame failed.")
            }
        }
        writer.endSession(atSourceTime: CMTime(seconds: 20, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(detail: "Fixture encoding failed.") }
        finished = true
    }

    private static func mux(video: URL, audio: URL, target: URL) async throws {
        let v = AVURLAsset(url: video), a = AVURLAsset(url: audio)
        let comp = AVMutableComposition()
        for (asset,type) in [(v,AVMediaType.video),(a,AVMediaType.audio)] {
            guard let source = try await asset.loadTracks(withMediaType: type).first,
                  let dest = comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure(detail: "Fixture input track missing.") }
            let range = try await source.load(.timeRange)
            try dest.insertTimeRange(range, of: source, at: .zero)
        }
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality),
              export.supportedFileTypes.contains(.mp4) else { throw Failure(detail: "Fixture cannot mux.") }
        try await export.export(to: target, as: .mp4)
    }
}
#endif
