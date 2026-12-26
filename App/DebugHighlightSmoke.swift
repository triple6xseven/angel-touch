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
        let results = try await HighlightScan.scan(asset: asset, clip: clip)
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
        let trimmed = Clip(assetID: asset.id, sourceStartTicks: Int64(Project.timescale)*8,
                           sourceDurationTicks: Int64(Project.timescale)*7)
        let inner = try await HighlightScan.scan(asset: asset, clip: trimmed)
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
