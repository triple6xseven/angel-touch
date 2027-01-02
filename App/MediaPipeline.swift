import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import EditingCore

private enum PipelineIssue: LocalizedError {
    case unsupported(String), missing, invalidTime, malformed, cannotRender, empty, alreadyExists
    var errorDescription: String? {
        switch self {
        case .unsupported(let reason): return reason
        case .missing: return "The selected file is no longer available."
        case .invalidTime: return "The recording has no usable duration."
        case .malformed: return "Invalid project media reference."
        case .cannotRender: return "This device could not prepare the media for rendering."
        case .empty: return "Add a clip before previewing or exporting."
        case .alreadyExists: return "An export with this filename already exists."
        }
    }
}

private func validateName(_ name: String) throws {
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
          !name.contains("\\"), !name.utf8.contains(0) else { throw PipelineIssue.malformed }
}

private func tick(_ value: Int64) -> CMTime { CMTime(value: value, timescale: Project.timescale) }

private func mediaFolder() throws -> URL {
    let fm = FileManager.default
    let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                             appropriateFor: nil, create: true)
    let directory = support.appendingPathComponent("ZXC-Media", isDirectory: true)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

// File providers can vend cloud-backed URLs. Keep the scope and coordination alive
// for the entire copy, not for the lifetime of a project or a player.
private func stageFile(_ source: URL, to destination: URL) throws {
    let scope = source.startAccessingSecurityScopedResource()
    defer { if scope { source.stopAccessingSecurityScopedResource() } }
    var coordinationError: NSError?
    var copyError: Error?
    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
        do {
            let resource = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard resource.isRegularFile == true, resource.isSymbolicLink != true
            else { throw PipelineIssue.unsupported("Choose a media file, not a folder or link.") }
            try FileManager.default.copyItem(at: url, to: destination)
        } catch { copyError = error }
    }
    if let copyError { throw copyError }
    if let coordinationError { throw coordinationError }
}

// ImageIO downsamples while decoding and normalizes EXIF orientation. Never expand
// the full-resolution photo into memory just to produce a 1080p-class still proxy.
private func loadPoster(_ url: URL, maxPixelSize: Int = 1920) throws -> CGImage {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw PipelineIssue.unsupported("This image could not be decoded.") }
    return image
}

// A still is a real H.264 video source. One immutable pixel buffer is reused;
// no frames are retained in a timeline array. The duration is exactly 3 seconds.
private func writeStillMovie(imageAt source: URL?, to output: URL, maxPixelSize: Int = 1920) async throws {
    let poster = try source.map { try loadPoster($0, maxPixelSize: maxPixelSize) }
    let w = max(16, ((poster?.width ?? 16) + 1) / 2 * 2)
    let h = max(16, ((poster?.height ?? 16) + 1) / 2 * 2)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
    let codec: AVVideoCodecType = max(w, h) > 1920 ? .hevc : .h264
    let settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: w, AVVideoHeightKey: h]
    guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
        throw PipelineIssue.unsupported("This device cannot encode the requested still-image resolution.")
    }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    let bgra = kCVPixelFormatType_32BGRA
    let attributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: bgra,
        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
    ]
    let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
    guard writer.canAdd(input) else { throw PipelineIssue.cannotRender }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? PipelineIssue.cannotRender }
    writer.startSession(atSourceTime: .zero)
    var finished = false
    defer {
        if !finished {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: output)
        }
    }
    var slot: CVPixelBuffer?
    guard let pool = adapter.pixelBufferPool,
          CVPixelBufferPoolCreatePixelBuffer(nil, pool, &slot) == kCVReturnSuccess, let buffer = slot
    else { throw PipelineIssue.cannotRender }
    do {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw PipelineIssue.cannotRender }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
        else { throw PipelineIssue.cannotRender }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(bounds)
        if let poster { ctx.draw(poster, in: bounds) }
    }
    // A one-frame-per-second constant signal needs only three input samples.
    // The video composition supplies a 30fps clock for the finished edit.
    for second in 0..<3 {
        let deadline = Date().addingTimeInterval(30)
        while !input.isReadyForMoreMediaData {
            try Task.checkCancellation()
            guard writer.status == .writing, Date() < deadline else { throw writer.error ?? PipelineIssue.cannotRender }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try Task.checkCancellation()
        guard adapter.append(buffer, withPresentationTime: CMTime(value: Int64(second), timescale: 1))
        else { throw writer.error ?? PipelineIssue.cannotRender }
    }
    writer.endSession(atSourceTime: CMTime(value: 3, timescale: 1))
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? PipelineIssue.cannotRender }
    finished = true
}

/// Only temporary export proxies are owned here. Retain them through the
/// prepared composition and clean them when the last reference is released.
private final class RenderTemporaryFiles {
    let directory: URL
    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("angel-render-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
struct PreparedMedia {
    fileprivate let composition: AVMutableComposition
    fileprivate let visuals: AVMutableVideoComposition
    fileprivate let audioMix: AVAudioMix?
    fileprivate let duration: CMTime
    fileprivate let hasAudio: Bool
    fileprivate let hasPicture: Bool
    fileprivate let hasScaledPicture: Bool
    // AVAssetTrack references an owning asset; keep inputs alive through export.
    fileprivate let sources: [AVURLAsset]
    fileprivate let temporaryFiles: RenderTemporaryFiles?
    fileprivate let highResolutionPreflight: Bool
    func makePlayerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: composition)
        if let preview = visuals.mutableCopy() as? AVMutableVideoComposition {
            let edge = max(preview.renderSize.width, preview.renderSize.height)
            // The graded custom compositor currently requires exact canvas
            // geometry and does not accept a scaled native render context.
            // Preserve its qualified path; neutral preview remains scaled.
            preview.renderScale = preview.customVideoCompositorClass == nil ? Float(min(1, 1920 / edge)) : 1
            item.videoComposition = preview
        } else { item.videoComposition = visuals }
        item.audioMix = audioMix
        return item
    }
}

/// An internal movie is not an export or a project asset. Its lease owns
/// exactly one disposable directory; keep it alive as long as AVPlayer uses it.
final class CompatiblePreviewMovie: Sendable {
    let url: URL
    private let directory: URL
    init(directory: URL) {
        self.directory = directory
        url = directory.appendingPathComponent("Preview.mp4")
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
enum MediaPipeline {
    static func mediaURL(for asset: MediaAsset) throws -> URL {
        try validateName(asset.filename)
        return try mediaFolder().appendingPathComponent(asset.id.uuidString, isDirectory: true)
            .appendingPathComponent("original", isDirectory: true).appendingPathComponent(asset.filename)
    }

    /// Roll back an import exclusively owned by an edit that never committed.
    /// Do not call for a clip deletion: other clips can reference the same asset.
    static func discardUncommittedImport(_ asset: MediaAsset) throws {
        let folder = try mediaFolder().appendingPathComponent(asset.id.uuidString, isDirectory: true)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    static func importFile(_ source: URL) async throws -> MediaAsset {
        guard source.isFileURL else { throw PipelineIssue.unsupported("Choose an item from Files or Photos.") }
        let filename = source.lastPathComponent
        try validateName(filename)
        let id = UUID()
        let folder = try mediaFolder().appendingPathComponent(id.uuidString, isDirectory: true)
        let originals = folder.appendingPathComponent("original", isDirectory: true)
        let target = originals.appendingPathComponent(filename)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        do {
            try await Task.detached(priority: .userInitiated) { try stageFile(source, to: target) }.value
            try Task.checkCancellation()
            if UTType(filenameExtension: target.pathExtension)?.conforms(to: .image) == true {
                try await writeStillMovie(imageAt: target, to: folder.appendingPathComponent("still.mov"))
                try Task.checkCancellation()
                return MediaAsset(id: id, filename: filename, kind: .image, durationTicks: 1_800)
            }
            let av = AVURLAsset(url: target, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let videos = try await av.loadTracks(withMediaType: .video)
            let kind: MediaAsset.Kind
            if !videos.isEmpty { kind = .video }
            else if !(try await av.loadTracks(withMediaType: .audio)).isEmpty { kind = .audio }
            else { throw PipelineIssue.unsupported("This file has no video or audio track.") }
            let duration = try await av.load(.duration)
            guard duration.isNumeric, duration > .zero else { throw PipelineIssue.invalidTime }
            let ticks = CMTimeConvertScale(duration, timescale: Project.timescale, method: .roundTowardZero)
            guard ticks.isNumeric, ticks.value > 0 else { throw PipelineIssue.invalidTime }
            try Task.checkCancellation()
            return MediaAsset(id: id, filename: filename, kind: kind, durationTicks: ticks.value)
        } catch {
            // This directory was created for this import only.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    // A logical timeline lane may need up to four simultaneous pictures, so the
    // AVFoundation track identity includes the picture index. Audio has its
    // own map and is inserted only once even when the picture is duplicated.
    private struct PictureLane: Hashable {
        let track: Int
        let layer: Int
    }

    private struct Layer {
        var start: CMTime
        var end: CMTime
        var order: Int
        var picture: Int
        var track: AVMutableCompositionTrack
        var sourceCrop: CGRect?
        var transform: CGAffineTransform
        var sourceSize: CGSize
        var grade: ClipColorGrade?
        var chromaKey: ChromaKeySettings?
        var privacyMask: PrivacyMask?
        var cleanPlatePatch: CleanPlatePatch?
        var subjectMatte:GradeSubjectMatteSource?
        var pictureEffects: [TimedPictureEffect]
        let timeMap: ClipTimeMap
        var supportsGradeGeometry: Bool
        let motion: MotionPath?
        let fittedSize: CGSize

        func placement(at time: CMTime, canvas: CGSize) throws -> CGAffineTransform {
            guard let motion else { return transform }
            let elapsed = CMTimeSubtract(time, tick(motion.timelineStartTicks)).seconds
            guard elapsed.isFinite else { throw PipelineIssue.invalidTime }
            let pose = motion.pose(elapsedTicks: elapsed * Double(Project.timescale))
            // Zoom around the display center after orientation and user crop.
            // Base pan distances on the picture bounds, excluding black bars.
            let zoom = CGFloat(pose.zoom)
            let dx = (1 - zoom) * canvas.width / 2 + CGFloat(pose.x) * fittedSize.width
            let dy = (1 - zoom) * canvas.height / 2 + CGFloat(pose.y) * fittedSize.height
            return transform.concatenating(CGAffineTransform(a: zoom, b: 0, c: 0, d: zoom, tx: dx, ty: dy))
        }
    }

    /// One actual, inserted native audio segment (not the whole clip when
    /// its source track starts late or ends early). The envelope remains tied
    /// to absolute source coordinates after a trim, split, or timeline move.
    private struct AudioSegment {
        let source: CMTimeRange
        let timelineStart: CMTime
        let envelope: ClipAudioEnvelope?
        let speed: PlaybackSpeed?
        let velocity: VelocityPiece?
    }

    private struct NativeRateSpan {
        let source: CMTimeRange
        let at: CMTime
        let output: CMTime
        let velocity: VelocityPiece?
    }

    /// Keep native track delays at rational CMTime precision, including
    /// sub-project-tick audio and video positions.
    private static func scaledTime(_ source: CMTime, speed: PlaybackSpeed?, velocity: VelocityPiece? = nil) throws -> CMTime {
        guard source.isNumeric, source >= .zero else { throw PipelineIssue.invalidTime }
        let numerator: Int32, denominator: Int32
        if let velocity {
            guard speed == nil, let a = Int32(exactly: velocity.timelineUnit),
                  let b = Int32(exactly: velocity.sourceUnit) else { throw PipelineIssue.invalidTime }
            numerator = a; denominator = b
        } else if let speed {
            numerator = speed.timelineUnits; denominator = speed.sourceUnits
        } else { return source }
        let target = CMTimeMultiplyByRatio(source, multiplier: numerator, divisor: denominator)
        guard target.isNumeric,
              CMTimeCompare(CMTimeMultiplyByRatio(target, multiplier: denominator, divisor: numerator), source) == 0
        else { throw PipelineIssue.invalidTime }
        return target
    }

    // Separate gain and rate routing. Two independently decoded native
    // exports lost the unity-speed tail on a track containing earlier scaled
    // segments (even explicit unity mix events did not fix it). Keep the
    // ordinary fast path, isolate constant rates, variable unity and alternate scaled spans.
    // Bound tracks to eight rate slots × two gain classes per logical lane,
    // creating only occupied slots and inserting each source span once.
    private struct AudioLane: Hashable {
        let track: Int
        let adjusted: Bool
        let rate: VelocityAudioLane
    }

    private struct AudioPoint {
        let time: CMTime
        let gain: Float
    }

    /// Source gain is evaluated at exact integer project ticks whenever
    /// possible. Fractional track endpoints use local interpolation between
    /// envelope breakpoints: subtract the integer anchor before converting
    /// elapsed time to Double so a large absolute timestamp cannot swallow
    /// a fractional tick. The envelope is piecewise linear by construction.
    private static func sourceGain(_ envelope: ClipAudioEnvelope?, at time: CMTime) throws -> Float {
        guard let envelope else { return 1 }
        guard time.isNumeric else { throw PipelineIssue.invalidTime }
        let exact = CMTimeConvertScale(time, timescale: Project.timescale, method: .roundTowardZero)
        let gain: Double
        if exact.isNumeric, CMTimeCompare(exact, time) == 0 {
            gain = envelope.gain(atExactSourceTick: exact.value)
        } else {
            let ticks = envelope.breakpointTicks
            guard let bounds = zip(ticks, ticks.dropFirst()).first(where: { pair in
                CMTimeCompare(tick(pair.0), time) < 0 && CMTimeCompare(time, tick(pair.1)) < 0
            }) else { throw PipelineIssue.invalidTime }
            let lower = tick(bounds.0), upper = tick(bounds.1)
            let local = time - lower
            let length = upper - lower
            guard local.isNumeric, length.isNumeric, local > .zero, local < length,
                  CMTimeCompare(lower + local, time) == 0 else { throw PipelineIssue.invalidTime }
            let progress = local.seconds / length.seconds
            guard progress.isFinite, progress >= 0, progress <= 1 else { throw PipelineIssue.invalidTime }
            let a = envelope.gain(atExactSourceTick: bounds.0)
            let b = envelope.gain(atExactSourceTick: bounds.1)
            gain = a + (b - a) * progress
        }
        // AVFoundation's native volume range is [0, 1]. A single track gain
        // is not a compressor/limiter: overlapping lanes may still clip.
        guard gain.isFinite, gain >= -1e-12, gain <= 1 + 1e-12 else { throw PipelineIssue.malformed }
        return Float(min(1, max(0, gain)))
    }

    private static func audioPoints(_ segment: AudioSegment) throws -> [AudioPoint] {
        let start = segment.source.start
        let end = CMTimeRangeGetEnd(segment.source)
        guard segment.source.isValid, start.isNumeric, end.isNumeric, end > start,
              segment.timelineStart.isNumeric, segment.timelineStart >= .zero else {
            throw PipelineIssue.invalidTime
        }
        var boundaries = [start]
        if let envelope = segment.envelope {
            let points = envelope.breakpointTicks
            guard let first = points.first, let last = points.last,
                  start >= tick(first), end <= tick(last) else { throw PipelineIssue.malformed }
            // Core supplies sorted deduplicated breakpoints; only exact
            // intersections inside the ACTUAL native audio segment are used.
            for boundary in points {
                let time = tick(boundary)
                if time > start, time < end { boundaries.append(time) }
            }
        }
        boundaries.append(end)
        var result: [AudioPoint] = []
        result.reserveCapacity(boundaries.count)
        for boundary in boundaries {
            let delta = boundary - start
            let scaled = try scaledTime(delta, speed: segment.speed, velocity: segment.velocity)
            let mapped = segment.timelineStart + scaled
            guard delta.isNumeric, mapped.isNumeric,
                  CMTimeCompare(start + delta, boundary) == 0,
                  CMTimeCompare(mapped - segment.timelineStart, scaled) == 0,
                  result.last.map({ mapped > $0.time }) ?? true else { throw PipelineIssue.invalidTime }
            result.append(AudioPoint(time: mapped, gain: try sourceGain(segment.envelope, at: boundary)))
        }
        return result
    }

    private static func buildAudioMix(lanes: [AudioLane: AVMutableCompositionTrack],
                                      segments: [CMPersistentTrackID: [AudioSegment]],
                                      explicitVariableRates: Set<CMPersistentTrackID>) throws -> AVAudioMix? {
        var built: [(track: AVMutableCompositionTrack, points: [[AudioPoint]])] = []
        for lane in lanes.keys.sorted(by: {
            if $0.track != $1.track { return $0.track < $1.track }
            if $0.rate != $1.rate { return $0.rate.rawValue < $1.rate.rawValue }
            return !$0.adjusted && $1.adjusted
        }) {
            try Task.checkCancellation()
            guard let track = lanes[lane] else { throw PipelineIssue.malformed }
            let variable = explicitVariableRates.contains(track.trackID)
            guard lane.adjusted || variable else { continue }
            guard let spans = segments[track.trackID], !spans.isEmpty else {
                throw PipelineIssue.malformed
            }
            var points: [[AudioPoint]] = []
            points.reserveCapacity(spans.count)
            var previousEnd = CMTime.zero
            var laneHasNonUnity = false
            for span in spans {
                try Task.checkCancellation()
                let values = try audioPoints(span)
                guard let first = values.first, let last = values.last,
                      first.time >= previousEnd, last.time > first.time else { throw PipelineIssue.malformed }
                previousEnd = last.time
                laneHasNonUnity = laneHasNonUnity || values.contains(where: { $0.gain != 1 })
                points.append(values)
            }
            // Explicit mix and separate native rate lanes are complementary.
            // Neutral variable lanes must participate in the final mix;
            // ordinary unadjusted projects still need no mix.
            if laneHasNonUnity || variable { built.append((track, points)) }
        }
        // No mix for ordinary clean projects, visual-only lanes, or clips
        // whose trims removed every adjustment and have no variable-rate span.
        guard !built.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        var inputParameters: [AVAudioMixInputParameters] = []
        inputParameters.reserveCapacity(built.count)
        for lane in built {
            try Task.checkCancellation()
            let parameters = AVMutableAudioMixInputParameters(track: lane.track)
            for points in lane.points {
                try Task.checkCancellation()
                for (a, b) in zip(points, points.dropFirst()) {
                    let range = CMTimeRange(start: a.time, end: b.time)
                    guard range.isValid, range.duration.isNumeric, range.duration > .zero,
                          CMTimeCompare(CMTimeRangeGetEnd(range), b.time) == 0 else { throw PipelineIssue.invalidTime }
                    // Explicit volume events are used for flat ranges rather
                    // than relying on AVFoundation to reset a constant ramp.
                    // Events are installed in time order; each changing ramp
                    // ends at its next boundary. No ramp crosses a segment.
                    if a.gain == b.gain {
                        parameters.setVolume(a.gain, at: a.time)
                    } else {
                        parameters.setVolumeRamp(fromStartVolume: a.gain, toEndVolume: b.gain,
                                                 timeRange: range)
                    }
                }
            }
            inputParameters.append(parameters)
        }
        mix.inputParameters = inputParameters
        return mix
    }

    private struct VideoMetadata {
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let supportsPixelCrop: Bool
        let supportsGradeGeometry: Bool
    }

    private static func videoMetadata(_ track: AVAssetTrack, checkGradeGeometry: Bool = false) async throws -> VideoMetadata {
        let naturalSize = try await track.load(.naturalSize)
        let preferred = try await track.load(.preferredTransform)
        let formats = try await track.load(.formatDescriptions)

        // AVFoundation's built-in crop rectangle is expressed relative to the
        // source buffer's clean aperture in square-pixel coordinates. For
        // anamorphic/resized or varying-dimension media naturalSize alone does
        // not identify that space; fail explicitly if an edit needs it.
        func near(_ a: CGSize, _ b: CGSize) -> Bool {
            abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
        }
        let supportsPixelCrop = !formats.isEmpty && formats.allSatisfy { format in
            let aperture = CMVideoFormatDescriptionGetPresentationDimensions(
                format, usePixelAspectRatio: false, useCleanAperture: true)
            let presented = CMVideoFormatDescriptionGetPresentationDimensions(
                format, usePixelAspectRatio: true, useCleanAperture: true)
            return near(aperture, presented) && near(aperture, naturalSize)
        }
        // A custom frame compositor receives decoded pixel buffers, not a
        // clean-aperture-adjusted view of them. Require an unambiguous full
        // pixel grid for every participating picture on the graded path. Do
        // not run these extra format checks on the neutral native path.
        let supportsGradeGeometry: Bool
        if checkGradeGeometry, supportsPixelCrop,
           let w = Int(exactly: Double(naturalSize.width)),
           let h = Int(exactly: Double(naturalSize.height)), w > 0, h > 0 {
            func matches(_ size: CGSize) -> Bool {
                abs(size.width - naturalSize.width) <= 1e-6 && abs(size.height - naturalSize.height) <= 1e-6
            }
            supportsGradeGeometry = formats.allSatisfy { format in
                guard CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video else { return false }
                let pixels = CMVideoFormatDescriptionGetDimensions(format)
                let aperture = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
                let presentation = CMVideoFormatDescriptionGetPresentationDimensions(
                    format, usePixelAspectRatio: true, useCleanAperture: true)
                return Int(pixels.width) == w && Int(pixels.height) == h &&
                    matches(aperture.size) && matches(presentation) &&
                    abs(aperture.minX) <= 1e-6 && abs(aperture.minY) <= 1e-6
            }
        } else {
            supportsGradeGeometry = false
        }
        return VideoMetadata(naturalSize: naturalSize,
                             preferredTransform: preferred, supportsPixelCrop: supportsPixelCrop,
                             supportsGradeGeometry: supportsGradeGeometry)
    }

    /// The black plate is a regenerable app cache, shared by every movie
    /// preparation. Existence alone does not prove a usable native video.
    private static func blackSource(root override: URL? = nil) async throws -> AVURLAsset {
        let root = try override ?? mediaFolder()
        let path = root.appendingPathComponent("black-v1.mov")
        let fm = FileManager.default
        func candidate(_ url: URL) -> AVURLAsset {
            AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        }
        let cached = candidate(path)
        if try await usableBlackPlate(cached, at: path) { return cached }

        let temp = root.appendingPathComponent("plate-" + UUID().uuidString).appendingPathExtension("mov")
        defer { try? fm.removeItem(at: temp) }
        try await writeStillMovie(imageAt: nil, to: temp)
        let generated = candidate(temp)
        guard try await usableBlackPlate(generated, at: temp) else { throw PipelineIssue.cannotRender }
        try Task.checkCancellation()
        // Other preparations can interleave while AVFoundation loads. Reuse
        // a valid winner instead of replacing its file. Replace only this
        // fixed generated regular file, never a project original or symlink.
        let current = candidate(path)
        if try await usableBlackPlate(current, at: path) { return current }
        try Task.checkCancellation()
        guard (try? fm.destinationOfSymbolicLink(atPath:path.path)) == nil else { throw PipelineIssue.malformed }
        if fm.fileExists(atPath:path.path) {
            let values = try path.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false else { throw PipelineIssue.malformed }
            _ = try fm.replaceItemAt(path, withItemAt: temp)
        } else {
            try fm.moveItem(at:temp,to:path)
        }
        let repaired = candidate(path)
        guard try await usableBlackPlate(repaired, at: path) else { throw PipelineIssue.cannotRender }
        return repaired
    }

    private static func usableBlackPlate(_ asset: AVURLAsset, at url: URL) async throws -> Bool {
        guard try await usableStillProxy(asset, at: url) else { return false }
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard tracks.count == 1, let track = tracks.first,
                  try await asset.loadTracks(withMediaType:.audio).isEmpty else { return false }
            let size = try await track.load(.naturalSize)
            let range = try await track.load(.timeRange)
            try Task.checkCancellation()
            return size.width == 16 && size.height == 16 && range.start == .zero &&
                range.duration == CMTime(value: 3, timescale: 1)
        } catch {
            try Task.checkCancellation()
            return false
        }
    }

    private static func regularNonemptyFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let bytes = values.fileSize, bytes > 0 else { return false }
        return true
    }

    private static func usableStillProxy(_ asset: AVURLAsset, at url: URL) async throws -> Bool {
        guard regularNonemptyFile(url) else { return false }
        do {
            try Task.checkCancellation()
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return false }
            let range = try await track.load(.timeRange)
            let size = try await track.load(.naturalSize)
            try Task.checkCancellation()
            return range.isValid && range.start.isNumeric && range.duration.isNumeric &&
                range.duration > .zero && size.width.isFinite && size.height.isFinite &&
                size.width > 0 && size.height > 0
        } catch {
            try Task.checkCancellation()
            return false
        }
    }

    static func prepare(_ project: Project, fullResolutionStills: Bool = false,
                        debugGeneratedPlateRoot: URL? = nil) async throws -> PreparedMedia {
#if !DEBUG
        guard debugGeneratedPlateRoot == nil else { throw PipelineIssue.malformed }
#endif
        try project.validate()
        guard !project.clips.isEmpty else { throw PipelineIssue.empty }
        guard !project.clips.contains(where: { $0.reversed }) else {
            throw PipelineIssue.unsupported("Reverse rendering is not available in this build. Undo the reverse edit.")
        }
        guard let resolution = CanvasResolution(width: project.canvasWidth, height: project.canvasHeight)
        else { throw PipelineIssue.unsupported("Use even dimensions within the 7680 × 4320 UHD 8K pixel budget.") }
        let creativeTransitions = project.transitions.contains { $0.style != .black }
        let hasGradeCandidate = creativeTransitions || project.clips.contains { ($0.colorGrade.map { !$0.isNeutral } ?? false) || $0.chromaKey != nil || $0.privacyMask != nil || $0.cleanPlate != nil || $0.subjectMatte != nil || $0.hasPictureEffects }
        if hasGradeCandidate, resolution.exceedsUHD {
            throw PipelineIssue.unsupported("Color grade, green screen, privacy masks, subject cutout, background repair and creative transitions currently support up to 4K. Choose a smaller canvas; effects are never silently removed.")
        }
        let preflight = fullResolutionStills && resolution.exceedsUHD
        if preflight { try await requireHighResolutionEncoder(resolution) }
        let comp = AVMutableComposition()
        let canvas = CGSize(width: project.canvasWidth, height: project.canvasHeight)
        let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
        var opened: [UUID: AVURLAsset] = [:]
        var temporaryFiles: RenderTemporaryFiles?
        var videoLanes: [PictureLane: AVMutableCompositionTrack] = [:]
        var matteLanes:[Int:AVMutableCompositionTrack]=[:]
        var audioLanes: [AudioLane: AVMutableCompositionTrack] = [:]
        var hasScaledPicture = false
        let evaluateAudioEnvelopes = project.clips.contains { clip in
            guard let envelope = clip.audioEnvelope else { return false }
            return envelope.gainPercent != 100 || envelope.fadeInTicks > 0 || envelope.fadeOutTicks > 0
        }
        // Ordinary all-unity projects allocate neither segment records nor
        // AVAudioMix input parameters. Variable rate uses explicit per-span
        // events even at unity. Adjusted and neutral audio stay separate.
        var audioSegments: [CMPersistentTrackID: [AudioSegment]] = [:]
        var explicitVariableRates: Set<CMPersistentTrackID> = []
        // A candidate only requests metadata validation. The actual choice
        // of compositor is made from inserted picture layers below, so a
        // trimmed-out or otherwise absent graded picture does not activate it.
        var metadata: [UUID: VideoMetadata] = [:]
        var cleanPlates: [(UUID, CleanPlate, CleanPlatePatch)] = []
        var cleanPlatePixels = 0
        var insertedEnds: [CMPersistentTrackID: CMTime] = [:]
        var layers: [Layer] = []
        let totalTicks = project.clips.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max()!
        let end = tick(totalTicks)
        func lane<Key: Hashable>(_ key: Key, _ type: AVMediaType,
                                in lanes: inout [Key: AVMutableCompositionTrack]) throws -> AVMutableCompositionTrack {
            if let existing = lanes[key] { return existing }
            guard let dest = comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw PipelineIssue.cannotRender }
            lanes[key] = dest
            return dest
        }
        // Never insert into a previously written segment: that would silently
        // shift later samples on the same AVMutableCompositionTrack.
        func append(_ portion: CMTimeRange, of source: AVAssetTrack,
                    to destination: AVMutableCompositionTrack, at position: CMTime,
                    outputDuration: CMTime? = nil) throws {
            let previous = insertedEnds[destination.trackID] ?? .zero
            guard position >= previous else { throw PipelineIssue.malformed }
            if position > previous {
                destination.insertEmptyTimeRange(CMTimeRange(start: previous, end: position))
            }
            try destination.insertTimeRange(portion, of: source, at: position)
            if let outputDuration, outputDuration != portion.duration {
                destination.scaleTimeRange(CMTimeRange(start: position, duration: portion.duration),
                                           toDuration: outputDuration)
            }
            insertedEnds[destination.trackID] = position + (outputDuration ?? portion.duration)
        }
        for clip in project.clips.sorted(by: { $0.timelineStartTicks < $1.timelineStartTicks }) {
            try Task.checkCancellation()
            guard let asset = assets[clip.assetID], let timeMap = clip.timeMap else { throw PipelineIssue.malformed }
            let av: AVURLAsset
            if let cached = opened[asset.id] { av = cached }
            else {
                let orig = try mediaURL(for: asset)
                var url = asset.kind == .image
                    ? orig.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("still.mov") : orig
                if asset.kind == .image, fullResolutionStills,
                   resolution.maximumDimension > 1920 || project.clips.contains(where: {
                       $0.assetID == asset.id && $0.visualLayout != nil
                   }) {
                    guard let size = try await SourcePixelGeometry.dimensions(for: asset) else {
                        throw PipelineIssue.unsupported("Could not verify original photo dimensions for full-quality export.")
                    }
                    if max(size.width, size.height) > 1920 {
                    // Read the original, not the 1920-pixel preview proxy.
                    // Oversized sources are bounded by the actual 8K pixel budget.
                    let sourceEdge = Double(max(size.width, size.height))
                    let sourceArea = Double(size.width) * Double(size.height)
                    let maxEdge = resolution.exceedsUHD ? CanvasResolution.maximumSide : 4096
                    let pixelBudget = resolution.exceedsUHD ? CanvasResolution.maximumPixels : 3840 * 2160
                    // A small project must not request an unsupported 8K
                    // intermediate simply because the still is large.
                    let regions = project.clips.filter { $0.assetID == asset.id }.compactMap(\.visualLayout)
                    let fractions = regions.flatMap { layout in
                        layout.sourceRegions.flatMap { [$0.width, $0.height] }
                    }
                    let fraction = max(0.01, fractions.min() ?? 1)
                    let wanted = min(Double(maxEdge), Double(resolution.maximumDimension) / fraction)
                    let scale = min(1.0, Double(maxEdge) / sourceEdge,
                                    sqrt(Double(pixelBudget) / sourceArea), wanted / sourceEdge)
                    let targetEdge = max(1920, Int(sourceEdge * scale))
                    if temporaryFiles == nil { temporaryFiles = try RenderTemporaryFiles() }
                    guard let temporaryFiles else { throw PipelineIssue.cannotRender }
                    url = temporaryFiles.directory.appendingPathComponent(asset.id.uuidString).appendingPathExtension("mov")
                    try await writeStillMovie(imageAt: orig, to: url, maxPixelSize: targetEdge)
                    try Task.checkCancellation()
                    }
                }
                if asset.kind == .image {
                    // Older drafts own the original, not the derived render proxy.
                    // A missing, empty or unreadable proxy must not prevent reopening
                    // a valid document. Recover into this composition's temporary
                    // storage; never replace the saved source or a prior proxy.
                    let candidate = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                    if try await usableStillProxy(candidate, at: url) {
                        av = candidate
                    } else {
                        try Task.checkCancellation()
                        guard url.lastPathComponent == "still.mov" else { throw PipelineIssue.cannotRender }
                        guard regularNonemptyFile(orig) else { throw PipelineIssue.missing }
                        if temporaryFiles == nil { temporaryFiles = try RenderTemporaryFiles() }
                        guard let temporaryFiles else { throw PipelineIssue.cannotRender }
                        let recovered = temporaryFiles.directory.appendingPathComponent("recovered-" + asset.id.uuidString + ".mov")
                        try await writeStillMovie(imageAt: orig, to: recovered)
                        try Task.checkCancellation()
                        let rebuilt = AVURLAsset(url: recovered, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                        guard try await usableStillProxy(rebuilt, at: recovered) else { throw PipelineIssue.cannotRender }
                        av = rebuilt
                    }
                } else {
                    guard FileManager.default.fileExists(atPath: url.path) else { throw PipelineIssue.missing }
                    av = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                }
                opened[asset.id] = av
            }
            let source = CMTimeRange(start: tick(timeMap.sourceStart), duration: tick(timeMap.sourceDuration))
            let at = tick(timeMap.timelineStart)
            let motionPath = MotionPath(clip: clip)
            let rateSpans: [NativeRateSpan]
            if let plan = clip.velocityPlan {
                guard let spans = plan.nativeSpans(sourceStart: timeMap.sourceStart, timelineStart: timeMap.timelineStart),
                      spans.count == plan.pieces.count else { throw PipelineIssue.invalidTime }
                rateSpans = try zip(spans, plan.pieces).map { span, piece in
                    let range = CMTimeRange(start: tick(span.sourceStart), duration: tick(span.sourceDuration))
                    let output = tick(span.timelineDuration)
                    guard CMTimeCompare(try scaledTime(range.duration, speed: nil, velocity: piece), output) == 0
                    else { throw PipelineIssue.invalidTime }
                    return NativeRateSpan(source: range, at: tick(span.timelineStart), output: output, velocity: piece)
                }
            } else {
                let output = tick(timeMap.timelineDuration)
                guard CMTimeCompare(try scaledTime(source.duration, speed: clip.playbackSpeed), output) == 0
                else { throw PipelineIssue.invalidTime }
                rateSpans = [NativeRateSpan(source: source, at: at, output: output, velocity: nil)]
            }
            // Track start times need not match asset start: preserve delayed audio
            // and trim offsets instead of moving a soundtrack ahead of its picture.
            for type in [AVMediaType.video, AVMediaType.audio] {
                guard let src = try await av.loadTracks(withMediaType: type).first else {
                    if type == .video,clip.subjectMatte != nil {throw PipelineIssue.malformed}
                    continue
                }
                let actual = try await src.load(.timeRange)
                var sourceMatte:(AVAssetTrack,CMTimeRange,CGSize)?
                if type == .video,let matte=clip.subjectMatte {
                    guard let matteAsset=assets[matte.assetID],matteAsset.kind == .subjectMatte,
                          CMTimeRangeEqual(CMTimeRangeGetIntersection(actual, otherRange: source),source) else{throw PipelineIssue.malformed}
                    let avMatte:AVURLAsset
                    if let cached=opened[matteAsset.id] {avMatte=cached}
                    else {
                        avMatte=AVURLAsset(url:try mediaURL(for:matteAsset),options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
                        opened[matteAsset.id]=avMatte
                    }
                    let tracks=try await avMatte.loadTracks(withMediaType:.video)
                    guard tracks.count==1,let matteTrack=tracks.first,
                          try await avMatte.loadTracks(withMediaType:.audio).isEmpty else{throw PipelineIssue.malformed}
                    let range=try await matteTrack.load(.timeRange)
                    let size=try await matteTrack.load(.naturalSize)
                    let orientation=try await matteTrack.load(.preferredTransform)
                    guard range.start == .zero,range.duration==tick(matte.sourceDurationTicks),
                          orientation == .identity,let w=Int(exactly:size.width),let h=Int(exactly:size.height),
                          (1...512).contains(w),(1...512).contains(h) else{throw PipelineIssue.malformed}
                    sourceMatte=(matteTrack,range,size)
                }
                let still = asset.kind == .image && type == .video
                // Native source geometry is invariant across all rate pieces.
                // Cache it lazily: a track with no intersection must not load
                // a reference frame or validate an unused crop.
                var visual: (VideoMetadata, [ClipGeometry.Layer], CleanPlatePatch?)?
                // Each verified source segment is intersected with the actual
                // native track range, preserving delayed/short embedded audio.
                // Append and scale strictly in chronological order, never
                // mutate previously inserted segments, reuse same track key.
                for (spanIndex, span) in rateSpans.enumerated() {
                    try Task.checkCancellation()
                    let portion = still ? actual : CMTimeRangeGetIntersection(span.source, otherRange: actual)
                    guard portion.isValid, portion.duration > .zero else { continue }
                    let offset = still ? CMTime.zero : portion.start - span.source.start
                    let scaledOffset = try scaledTime(offset, speed: clip.playbackSpeed, velocity: span.velocity)
                    let position = span.at + scaledOffset
                    let outputDuration = still ? span.output : try scaledTime(portion.duration, speed: clip.playbackSpeed, velocity: span.velocity)
                    guard position.isNumeric, outputDuration.isNumeric, outputDuration > .zero,
                          CMTimeCompare(position - span.at, scaledOffset) == 0,
                          position + outputDuration <= span.at + span.output else { throw PipelineIssue.invalidTime }
                    if type == .audio {
                        var adjusted: AudioSegment?
                        if evaluateAudioEnvelopes, clip.audioEnvelope != nil {
                            guard CMTimeCompare(span.source.start + offset, portion.start) == 0
                            else { throw PipelineIssue.invalidTime }
                            let segment = AudioSegment(source: portion, timelineStart: position,
                                                       envelope: clip.audioEnvelope, speed: clip.playbackSpeed, velocity: span.velocity)
                            if try audioPoints(segment).contains(where: { $0.gain != 1 }) { adjusted = segment }
                        }
                        let key = AudioLane(track: clip.track, adjusted: adjusted != nil,
                                            rate: VelocityAudioLane.route(piece: span.velocity, index: spanIndex, speed: clip.playbackSpeed))
                        let dest = try lane(key, type, in: &audioLanes)
                        try append(portion, of: src, to: dest, at: position, outputDuration: outputDuration)
                        if let adjusted {
                            audioSegments[dest.trackID, default: []].append(adjusted)
                            if span.velocity != nil { explicitVariableRates.insert(dest.trackID) }
                        } else if let velocity = span.velocity {
                            // Insert only the original audio once. A unity event
                            // resets the native mix at each verified rate boundary.
                            explicitVariableRates.insert(dest.trackID)
                            audioSegments[dest.trackID, default: []].append(AudioSegment(
                                source: portion, timelineStart: position, envelope: nil,
                                speed: nil, velocity: velocity))
                        }
                        continue
                    }

                    if !still, CMTimeCompare(outputDuration, portion.duration) != 0 { hasScaledPicture = true }
                    if visual == nil {
                        let info: VideoMetadata
                        if let cached = metadata[asset.id] { info = cached }
                        else {
                            info = try await videoMetadata(src, checkGradeGeometry: hasGradeCandidate)
                            metadata[asset.id] = info
                        }
                        let geometry = try ClipGeometry.layers(layout: clip.visualLayout,
                            naturalSize: info.naturalSize, preferredTransform: info.preferredTransform,
                            canvasSize: canvas)
                        guard !geometry.isEmpty, geometry.count <= 2 + ClipVisualLayout.maximumExtraWindows else { throw PipelineIssue.malformed }
                        if geometry.contains(where: { $0.sourceCrop != nil }), !info.supportsPixelCrop {
                            throw PipelineIssue.unsupported("Cropping requires a video with stable square-pixel dimensions.")
                        }

                        let patch: CleanPlatePatch?
                        if let plate = clip.cleanPlate {
                            if let cached = cleanPlates.first(where: { $0.0 == asset.id && $0.1 == plate }) {
                                patch = cached.2
                            } else {
                                guard cleanPlates.count < CleanPlateFilter.maximumPatches, info.supportsGradeGeometry else {
                                    throw CleanPlateFilter.Issue.budget
                                }
                                let loaded = try await CleanPlateFilter.load(asset: av, plate: plate, size: info.naturalSize,
                                    remainingPixels: CleanPlateFilter.maximumTotalPixels - cleanPlatePixels)
                                cleanPlatePixels += loaded.pixelCount
                                cleanPlates.append((asset.id, plate, loaded))
                                patch = loaded
                            }
                        } else { patch = nil }
                        visual = (info, geometry, patch)
                    }
                    guard let (info, geometry, patch) = visual else { throw PipelineIssue.malformed }
                    let admittedMatte:GradeSubjectMatteSource?
                    if let matte=clip.subjectMatte {
                        guard let (matteTrack,range,maskSize)=sourceMatte else{throw PipelineIssue.malformed}
                        let maskRange=CMTimeRange(start:portion.start-tick(matte.sourceStartTicks),duration:portion.duration)
                        guard CMTimeRangeEqual(CMTimeRangeGetIntersection(range, otherRange: maskRange),maskRange) else{throw PipelineIssue.malformed}
                        let dest=try lane(clip.track,.video,in:&matteLanes)
                        try append(maskRange,of:matteTrack,to:dest,at:position,outputDuration:outputDuration)
                        admittedMatte=GradeSubjectMatteSource(trackID:dest.trackID,size:maskSize)
                    } else {admittedMatte=nil}
                    let grade: ClipColorGrade? = clip.colorGrade.flatMap { $0.isNeutral ? nil : $0 }
                    // All views use exactly the same source interval and grade;
                    // splitting the visual never advances, repeats or doubles sound.
                    for (index, picture) in geometry.enumerated() {
                        let key = PictureLane(track: clip.track, layer: index)
                        let dest = try lane(key, .video, in: &videoLanes)
                        try append(portion, of: src, to: dest, at: position,
                                   outputDuration: outputDuration)
                        let bounds = picture.sourceCrop ?? CGRect(origin: .zero, size: info.naturalSize)
                        layers.append(Layer(start: position, end: position + outputDuration,
                            order: clip.track, picture: index, track: dest,
                            sourceCrop: picture.sourceCrop, transform: picture.transform,
                            sourceSize: info.naturalSize, grade: grade, chromaKey: clip.chromaKey,
                            privacyMask: clip.privacyMask, cleanPlatePatch: patch, subjectMatte:admittedMatte,pictureEffects: clip.pictureEffects, timeMap: timeMap,
                            supportsGradeGeometry: info.supportsGradeGeometry,
                            motion: motionPath, fittedSize: bounds.applying(picture.transform).size))
                    }
                }
            }
        }
        let useGradeCompositor = creativeTransitions || layers.contains { $0.grade != nil || $0.chromaKey != nil || $0.privacyMask != nil || $0.cleanPlatePatch != nil || $0.subjectMatte != nil || !$0.pictureEffects.isEmpty }
        if useGradeCompositor, !layers.allSatisfy({ $0.supportsGradeGeometry }) {
            // Every currently visible source (graded or not) will use the
            // custom compositor. Reject ambiguous source coordinates instead
            // of rendering a padded/offset/anisotropic frame against the
            // clean-aperture transform or silently falling back to no grade.
            throw PipelineIssue.unsupported("Color grading, green screen, privacy masks and background repair require all picture sources to have stable, square-pixel full-frame dimensions.")
        }
        // Explicit black plate: leading gaps, gaps after a non-ripple trim, and
        // audio-only edits have real video frames rather than undefined pixels.
        let backgroundAsset = try await blackSource(root: debugGeneratedPlateRoot)
        guard let black = try await backgroundAsset.loadTracks(withMediaType: .video).first else { throw PipelineIssue.cannotRender }
        let plate = try lane(PictureLane(track: -1, layer: 0), .video, in: &videoLanes)
        let blackRange = try await black.load(.timeRange)
        guard blackRange.duration > .zero else { throw PipelineIssue.invalidTime }
        try plate.insertTimeRange(blackRange, of: black, at: .zero)
        plate.scaleTimeRange(CMTimeRange(start: .zero, duration: blackRange.duration), toDuration: end)
        let blackSize: CGSize
        if useGradeCompositor {
            let info = try await videoMetadata(black, checkGradeGeometry: true)
            guard info.supportsGradeGeometry else { throw PipelineIssue.cannotRender }
            blackSize = info.naturalSize
        } else {
            blackSize = try await black.load(.naturalSize)
        }
        guard blackSize.width.isFinite, blackSize.height.isFinite,
              blackSize.width > 0, blackSize.height > 0 else { throw PipelineIssue.cannotRender }
        let blackTransform = CGAffineTransform(scaleX: canvas.width / blackSize.width,
                                               y: canvas.height / blackSize.height)
        let visuals = AVMutableVideoComposition()
        visuals.renderSize = canvas
        visuals.frameDuration = CMTime(value: 1, timescale: 30)
        let spans = layers.map { BoundarySweep.Span(start: $0.start, end: $0.end) }
        let dips = try project.transitionWindows()
        var motionCuts: Set<Int64> = []
        for layer in layers {
            if let motion = layer.motion { motionCuts.formUnion(motion.interiorCuts) }
        }
        let cuts = dips.flatMap { [tick($0.start), tick($0.cut), tick($0.end)] } + motionCuts.sorted().map(tick)
        if useGradeCompositor {
            var instructions: [GradeVideoInstruction] = []
            // The very same boundary sweep and front-to-back ordering as the
            // native graph. Ungraded layers stay nil; the black plate is a
            // neutral source only when no picture is active.
            try BoundarySweep.forEach(from: CMTime.zero, to: end, spans: spans, extraCuts: cuts,
                orderedBefore: { lhs, rhs in
                    let a = layers[lhs], b = layers[rhs]
                    return a.order == b.order ? a.picture < b.picture : a.order > b.order
                }) { start, until, active in
                try Task.checkCancellation()
                var stack = try active.map { index in
                    let layer = layers[index]
                    return GradeCompositionLayer(trackID: layer.track.trackID,
                                                 sourceSize: layer.sourceSize, sourceCrop: layer.sourceCrop,
                                                 transform: try layer.placement(at: start, canvas: canvas),
                                                 grade: layer.grade, chromaKey: layer.chromaKey,
                                                 endTransform: try layer.placement(at: until, canvas: canvas),
                                                 privacyMask: layer.privacyMask, cleanPlatePatch: layer.cleanPlatePatch,
                                                 timeMap: layer.timeMap, pictureEffects: layer.pictureEffects,subjectMatte:layer.subjectMatte)
                }
                if stack.isEmpty {
                    stack.append(GradeCompositionLayer(trackID: plate.trackID,
                                                       sourceSize: blackSize, sourceCrop: nil,
                                                       transform: blackTransform, grade: nil))
                }
                let instruction = GradeVideoInstruction(timeRange: CMTimeRange(start: start, end: until),
                                                        canvasSize: canvas, layers: stack,
                                                        dip: dips.first { tick($0.start) <= start && until <= tick($0.end) })
                try instruction.validate()
                instructions.append(instruction)
            }
            visuals.customVideoCompositorClass = GradeVideoCompositor.self
            // The matrix uses linear sRGB/Rec.709 primaries. Match the
            // compositor's actual nonlinear IEC sRGB output contract;
            // do not reinterpret its RGB samples as a 709 transfer curve.
            // Neutral native projects keep their existing color path.
            visuals.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            visuals.colorTransferFunction = AVVideoTransferFunction_IEC_sRGB
            visuals.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            visuals.instructions = instructions
        } else {
            var instructions: [AVMutableVideoCompositionInstruction] = []
            try BoundarySweep.forEach(from: CMTime.zero, to: end, spans: spans, extraCuts: cuts,
                orderedBefore: { lhs, rhs in
                    let a = layers[lhs], b = layers[rhs]
                    return a.order == b.order ? a.picture < b.picture : a.order > b.order
                }) { start, until, active in
                try Task.checkCancellation()
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: start, end: until)
                var stack = try active.map { index -> AVVideoCompositionLayerInstruction in
                    let layer = layers[index]
                    let l = AVMutableVideoCompositionLayerInstruction(assetTrack: layer.track)
                    // Crop in raw-source coordinates (before display orientation),
                    // then map the visible pixels onto the canvas. A new
                    // instruction per interval prevents leaking one clip's crop
                    // into a following clip sharing the same native picture lane.
                    if let crop = layer.sourceCrop { l.setCropRectangle(crop, at: start) }
                    let first = try layer.placement(at: start, canvas: canvas)
                    let last = try layer.placement(at: until, canvas: canvas)
                    if first == last {
                        l.setTransform(first, at: start)
                    } else {
                        l.setTransformRamp(fromStart: first, toEnd: last, timeRange: instruction.timeRange)
                    }
                    return l
                }
                // The built-in compositor's background is opaque black. Use
                // the plate only in intervals without any picture, not as a
                // third decoded layer during ordinary two-view playback.
                instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
                if stack.isEmpty {
                    let plateInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: plate)
                    plateInstruction.setTransform(blackTransform, at: start)
                    stack.append(plateInstruction)
                } else if let dip = dips.first(where: { tick($0.start) <= start && until <= tick($0.end) }) {
                    let fade = AVMutableVideoCompositionLayerInstruction(assetTrack: plate)
                    fade.setTransform(blackTransform, at: start)
                    func opacity(_ time: CMTime) -> Float {
                        let elapsed = CMTimeSubtract(time, tick(dip.start)).seconds * Double(Project.timescale)
                        let half = Double(dip.cut - dip.start)
                        return Float(max(0, min(1, elapsed <= half ? elapsed / half : (2 * half - elapsed) / half)))
                    }
                    fade.setOpacityRamp(fromStartOpacity: opacity(start), toEndOpacity: opacity(until),
                                        timeRange: instruction.timeRange)
                    stack.insert(fade, at: 0)
                }
                instruction.layerInstructions = stack
                instructions.append(instruction)
            }
            visuals.instructions = instructions
        }
        let audioMix: AVAudioMix?
        if evaluateAudioEnvelopes || !explicitVariableRates.isEmpty {
            audioMix = try buildAudioMix(lanes: audioLanes, segments: audioSegments,
                                         explicitVariableRates: explicitVariableRates)
        } else {
            audioMix = nil
        }
        try Task.checkCancellation()
        if project.clips.contains(where: { $0.playbackSpeed != nil || $0.velocityPlan != nil }) {
            // Validate native composition timing independently of our model.
            // A writer must never hide an overlong retimed track by trimming
            // the export. Emit exact track durations to diagnose SDK behavior.
            let actualDuration = try await comp.load(.duration)
            guard CMTimeCompare(actualDuration, end) == 0 else {
                var details: [String] = []
                for track in try await comp.load(.tracks) {
                    let actualRange = try await track.load(.timeRange)
                    details.append("\(track.mediaType.rawValue): \(actualRange.start.seconds)+\(actualRange.duration.seconds)")
                }
                throw PipelineIssue.unsupported("Native retimed composition duration \(actualDuration.seconds)s differs from timeline \(end.seconds)s; " + details.joined(separator: ", "))
            }
        }
        return PreparedMedia(composition: comp, visuals: visuals, audioMix: audioMix, duration: end,
                             hasAudio: !audioLanes.isEmpty, hasPicture: !layers.isEmpty, hasScaledPicture: hasScaledPicture, sources: Array(opened.values) + [backgroundAsset], temporaryFiles: temporaryFiles, highResolutionPreflight: preflight)
    }

    private static func requireHighResolutionEncoder(_ size: CanvasResolution) async throws {
        // Hardware preflight is not a successful export. On older phones
        // reject unsupported dimensions before decoding/allocating output frames.
        let supported = await Task.detached(priority: .userInitiated) {
            var session: VTCompressionSession?
            let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
            let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                width: Int32(size.width), height: Int32(size.height), codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: spec, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &session)
            guard status == noErr, let session else { return false }
            defer { VTCompressionSessionInvalidate(session) }
            return VTCompressionSessionPrepareToEncodeFrames(session) == noErr
        }.value
        try Task.checkCancellation()
        guard supported else {
            throw PipelineIssue.unsupported("This iPhone cannot initialize a hardware HEVC encoder for \(size.width) × \(size.height). Choose 4K or lower; nothing was exported.")
        }
    }

#if DEBUG
    static func qualifyExactHEVC(_ prepared: PreparedMedia, to destination: URL) async throws -> String {
        let size = prepared.visuals.renderSize
        guard let width = Int(exactly: Double(size.width)), let height = Int(exactly: Double(size.height)),
              let resolution = CanvasResolution(width: width, height: height) else { throw PipelineIssue.cannotRender }
        // The simulator may not expose an HEVC encoder. Explicitly record
        // unsupported capability instead of reporting a false successful test.
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
            width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { return "Exact HEVC smoke: unavailable on Simulator (status \(status))." }
        let ready = VTCompressionSessionPrepareToEncodeFrames(session)
        VTCompressionSessionInvalidate(session)
        guard ready == noErr else { return "Exact HEVC smoke: encoder preparation unavailable (status \(ready))." }
        try await ExactHEVCExporter.export(asset: prepared.composition, composition: prepared.visuals, audioMix: prepared.audioMix,
                                           duration: prepared.duration, size: resolution, to: destination)
        let encoded = AVURLAsset(url: destination)
        let tracks = try await encoded.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let video = tracks.first else {
            throw PipelineIssue.unsupported("Exact HEVC smoke did not produce one video track.")
        }
        let natural = try await video.load(.naturalSize)
        let formats = try await video.load(.formatDescriptions)
        let length = try await encoded.load(.duration)
        let encodedAudio = try await encoded.loadTracks(withMediaType: .audio)
        guard natural == size, !formats.isEmpty,
              formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC }),
              abs(length.seconds - prepared.duration.seconds) < 0.1,
              !prepared.hasAudio || !encodedAudio.isEmpty else {
            throw PipelineIssue.unsupported("Exact HEVC smoke failed to preserve dimensions, audio or duration.")
        }
        return "Exact HEVC smoke: actual \(width) × \(height) HEVC MP4 duration and audio verified."
    }
#endif

    /// Caption burn-in is a separate, bounded frame-overlay export. The
    /// AVPlayer uses the original composition; an offline Core Animation tool
    /// must never be attached to its graph (or a copy thereof).
    private static func captionOverlayForExport(_ prepared: PreparedMedia,
                                                 plan: CaptionBurnPlan) throws -> CaptionFrameOverlay {
        let source = prepared.visuals
        let frameDuration = CMTime(value: 1, timescale: 30)
        guard plan.durationTicks > 0, !plan.intervals.isEmpty,
              prepared.duration.isNumeric, prepared.duration > .zero,
              CMTimeCompare(prepared.duration, tick(plan.durationTicks)) == 0,
              source.animationTool == nil,
              source.frameDuration.isNumeric,
              CMTimeCompare(source.frameDuration, frameDuration) == 0,
              CMTimeCompare(source.frameDuration, tick(CaptionBurnPlan.frameTicks)) == 0,
              let width = Int(exactly: Double(source.renderSize.width)),
              let height = Int(exactly: Double(source.renderSize.height)),
              width > 0, height > 0, width <= 4096, height <= 4096,
              width.isMultiple(of: 2), height.isMultiple(of: 2) else {
            throw PipelineIssue.unsupported("The caption plan does not match the prepared 30 fps timeline or canvas.")
        }
        try Task.checkCancellation()
        let overlay = try CaptionBurnRenderer.prepare(plan, renderSize: source.renderSize,
                                                      frameDuration: source.frameDuration)
        try Task.checkCancellation()
        guard source.animationTool == nil else { throw PipelineIssue.cannotRender }
        return overlay
    }

    private static func exactProjectTicks(_ time: CMTime) -> Int64? {
        guard time.isNumeric, time.epoch == 0 else { return nil }
        let ticks = CMTimeConvertScale(time, timescale: Project.timescale, method: .roundHalfAwayFromZero)
        guard ticks.isNumeric, CMTimeCompare(ticks, time) == 0 else { return nil }
        return ticks.value
    }

    /// Only small timelines may automatically spend work on a compatible
    /// preview. Longer/larger projects keep the explicit retry affordance.
    static func canRenderCompatiblePreview(_ prepared: PreparedMedia) -> Bool {
        guard let ticks = exactProjectTicks(prepared.duration) else { return false }
        let size = prepared.visuals.renderSize
        guard let width = Int(exactly: size.width), let height = Int(exactly: size.height) else { return false }
        return PreviewCompatibilityBudget.permits(durationTicks: ticks, width: width, height: height)
    }

    /// The normal offline renderer uses the same authored composition, mix
    /// and exact clock, but the result no longer needs live compositing in
    /// AVPlayer. Never substitute originals, blank media or an unchecked
    /// partial render. The lease is private, not an export receipt.
    static func renderCompatiblePreview(_ prepared: PreparedMedia) async throws -> CompatiblePreviewMovie {
        guard canRenderCompatiblePreview(prepared), let ticks = exactProjectTicks(prepared.duration) else {
            throw PipelineIssue.cannotRender
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Angel-Compatible-Preview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let result = CompatiblePreviewMovie(directory: root)
        try await export(prepared, to: result.url)
        try await ExportTrackCoverageCheck.verify(original: prepared.composition, output: result.url,
            expectedTicks: ticks, forceDecodedVideo: true, forceDecodedAudio: true)
        try Task.checkCancellation()
        return result
    }

    /// The duration of a muxed file can be correct while one track has
    /// ended much earlier. Compare each observed extent to the actual
    /// authored graph, not the last opaque native export callback.
    private static func hasRetimedCoverage(_ url: URL, prepared: PreparedMedia, durationTicks: Int64) async throws -> Bool {
        func clock(_ t: CMTime) -> Int64? {
            guard t.isNumeric, t.epoch == 0 else { return nil }
            let converted = CMTimeConvertScale(t, timescale:Project.timescale, method:.roundHalfAwayFromZero)
            return converted.isNumeric ? converted.value : nil
        }
        let output = AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
        let picture = try await output.loadTracks(withMediaType:.video)
        let sound = try await output.loadTracks(withMediaType:.audio)
        guard picture.count == 1, let video = picture.first,
              let container = clock(try await output.load(.duration)),
              let videoEnd = clock(CMTimeRangeGetEnd(try await video.load(.timeRange))) else { return false }
        var expectedAudioEnd: Int64?
        for track in try await prepared.composition.loadTracks(withMediaType:.audio) {
            guard let lane = track as? AVCompositionTrack else { return false }
            for segment in lane.segments where !segment.isEmpty {
                guard let end = clock(CMTimeRangeGetEnd(segment.timeMapping.target)), end > 0 else { return false }
                expectedAudioEnd = max(expectedAudioEnd ?? 0,min(durationTicks,end))
            }
        }
        guard prepared.hasAudio == (expectedAudioEnd != nil) else { return false }
        let audioEnd: Int64?
        if expectedAudioEnd != nil {
            guard sound.count == 1, let audio = sound.first,
                  let end = clock(CMTimeRangeGetEnd(try await audio.load(.timeRange))) else { return false }
            audioEnd = end
        } else {
            guard sound.isEmpty else { return false }
            audioEnd = nil
        }
        return RetimedExportCoverage.accepts(duration:durationTicks,container:container,pictureEnd:videoEnd,
                                              expectedAudioEnd:expectedAudioEnd,audioEnd:audioEnd)
    }

#if DEBUG
    /// Diagnostic-only comparison for the exact same immutable synthetic
    /// graph. The shipping export still has to pass its own native assertion.
    static func debugExactRender(_ prepared: PreparedMedia, to destination: URL) async throws {
        guard let ticks = exactProjectTicks(prepared.duration),
              CaptionFrameSequence(durationTicks: ticks) != nil,
              let width = Int(exactly: Double(prepared.visuals.renderSize.width)),
              let height = Int(exactly: Double(prepared.visuals.renderSize.height)),
              let resolution = CanvasResolution(width: width, height: height), !resolution.exceedsUHD
        else { throw PipelineIssue.cannotRender }
        let overlay = CaptionFrameOverlay.clean(width: width, height: height, durationTicks: ticks)
        try await CaptionBurnExport.export(composition: prepared.composition, visuals: prepared.visuals,
            audioMix: prepared.audioMix, duration: prepared.duration, overlay: overlay,
            blackOnly: !prepared.hasPicture, to: destination)
    }
#endif

    /// Only private, not-yet-pinned output is eligible. A confirmed missing
    /// video span triggers a single alternate picture/audio render from the
    /// unchanged prepared graph. Both candidates face the original coverage
    /// gate; no gap is filled by relabelling timestamps or repeating pixels.
    @discardableResult
    static func recoverQueuedVideoCandidate(_ prepared: PreparedMedia, at scratch: URL,
                                             nativeCandidate: Bool, debugPicturePrefix: URL? = nil) async throws -> Bool {
        guard let ticks = exactProjectTicks(prepared.duration) else { throw PipelineIssue.invalidTime }
        let size = prepared.visuals.renderSize
        guard let width = Int(exactly: Double(size.width)), let height = Int(exactly: Double(size.height)),
              let resolution = CanvasResolution(width: width, height: height) else { throw PipelineIssue.cannotRender }
        guard ExportTrackCoverage.permitsVideoRetry(durationTicks: ticks, withinUHD: !resolution.exceedsUHD,
                                                    nativeCandidate: nativeCandidate, videoGap: true) else { return false }
        do {
            try await ExportTrackCoverageCheck.verify(original: prepared.composition, output: scratch, expectedTicks: ticks)
            return false
        } catch let gap as ExportTrackCoverageCheck.Gap where gap.kind == .video {
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: scratch)
            let overlay = CaptionFrameOverlay.clean(width: width, height: height, durationTicks: ticks)
            try await CaptionBurnExport.export(composition: prepared.composition, visuals: prepared.visuals,
                audioMix: prepared.audioMix, duration: prepared.duration, overlay: overlay,
                blackOnly: !prepared.hasPicture, to: scratch, boundedQueuedSuffixRecovery: true,
                debugPicturePrefix: debugPicturePrefix)
            try await ExportTrackCoverageCheck.verify(original: prepared.composition, output: scratch,
                                                      expectedTicks: ticks, forceDecodedVideo: true, forceDecodedAudio: true)
            return true
        }
    }

    static func export(_ prepared: PreparedMedia, to destination: URL,
                       captionPlan: CaptionBurnPlan? = nil, queuedCoverageRecovery: Bool = false,
                       debugCaptionPicturePrefix: URL? = nil,
                       debugNativeDecodeFailure: Bool = false,
                       debugNativeDecodeRecovery: ((Bool) -> Void)? = nil) async throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp4" else {
            throw PipelineIssue.unsupported("Choose a local MP4 export destination.")
        }
#if DEBUG
        guard debugCaptionPicturePrefix == nil || (captionPlan != nil && queuedCoverageRecovery) else {
            throw PipelineIssue.cannotRender
        }
#else
        guard debugCaptionPicturePrefix == nil, !debugNativeDecodeFailure, debugNativeDecodeRecovery == nil
        else { throw PipelineIssue.cannotRender }
#endif
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw PipelineIssue.alreadyExists }
        let scratch = destination.deletingLastPathComponent()
            .appendingPathComponent("zxc-export-" + UUID().uuidString).appendingPathExtension("mp4")
        guard !fm.fileExists(atPath: scratch.path) else { throw PipelineIssue.alreadyExists }
        defer {
            try? fm.removeItem(at: scratch)
            withExtendedLifetime(prepared.composition) {}
            withExtendedLifetime(prepared.visuals) {}
            withExtendedLifetime(prepared.audioMix) {}
            withExtendedLifetime(prepared.sources) {}
            withExtendedLifetime(prepared.temporaryFiles) {}
        }
        try Task.checkCancellation()
        guard prepared.visuals.animationTool == nil else { throw PipelineIssue.cannotRender }
        let render = prepared.visuals.renderSize
        guard let width = Int(exactly: Double(render.width)), let height = Int(exactly: Double(render.height)),
              let resolution = CanvasResolution(width: width, height: height) else { throw PipelineIssue.cannotRender }
        if captionPlan != nil, resolution.exceedsUHD { throw CaptionBurnPlanError.canvasLimit }
        if resolution.exceedsUHD, !prepared.highResolutionPreflight {
            try await requireHighResolutionEncoder(resolution)
        }
        try Task.checkCancellation()
        var nativeCandidate = false
        var recoveredDecodeFailure = false
        if let plan = captionPlan {
            let overlay = try captionOverlayForExport(prepared, plan: plan)
            // Captioned MP4s use the streaming frame reader/writer. There is
            // deliberately no AVAssetExportSession fallback: a captioned
            // request cannot silently produce a clean MP4.
            defer { withExtendedLifetime(overlay) {} }
            let bounded = CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: plan.durationTicks,
                withinUHD: !resolution.exceedsUHD, queued: queuedCoverageRecovery)
            let extended = try await CaptionBurnExport.export(composition: prepared.composition,
                                               visuals: prepared.visuals, audioMix: prepared.audioMix,
                                               duration: prepared.duration, overlay: overlay, blackOnly: !prepared.hasPicture, to: scratch,
                                               boundedQueuedSuffixRecovery: bounded, debugPicturePrefix: debugCaptionPicturePrefix)
            guard prepared.visuals.animationTool == nil else { throw PipelineIssue.cannotRender }
            // Only a genuinely regenerated extended suffix needs the extra
            // independent full decode. Captions are still applied at their
            // exact project ticks by the ordinary streaming overlay.
            if extended {
                try await ExportTrackCoverageCheck.verify(original: prepared.composition, output: scratch,
                    expectedTicks: plan.durationTicks, forceDecodedVideo: true, forceDecodedAudio: true)
            }
        } else if prepared.hasScaledPicture, !prepared.hasAudio, !resolution.exceedsUHD,
                  let durationTicks = exactProjectTicks(prepared.duration),
                  CaptionFrameSequence(durationTicks: durationTicks) != nil {
            // The native MP4 preset can omit the last retimed picture even
            // when its container duration is correct. Use the existing exact
            // picture writer only for silent bounded retimed movies, with no
            // subtitle overlay. Audio-bearing/unscaled export is unchanged.
            let overlay = CaptionFrameOverlay.clean(width: width, height: height, durationTicks: durationTicks)
            try await CaptionBurnExport.export(composition: prepared.composition, visuals: prepared.visuals,
                                               audioMix: prepared.audioMix, duration: prepared.duration,
                                               overlay: overlay, blackOnly: !prepared.hasPicture, to: scratch)
        } else if resolution.exceedsUHD {
            // iOS 18 lacks Apple's iOS 26 8K preset. Explicit reader/writer
            // keeps the exact composition size instead of trusting a preset.
            try await ExactHEVCExporter.export(asset: prepared.composition, composition: prepared.visuals, audioMix: prepared.audioMix,
                                               duration: prepared.duration, size: resolution, to: scratch)
        } else {
            let preset = resolution.maximumDimension > 1920
                ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
            guard let session = AVAssetExportSession(asset: prepared.composition, presetName: preset),
                  session.supportedFileTypes.contains(.mp4) else { throw PipelineIssue.cannotRender }
            session.videoComposition = prepared.visuals
            session.audioMix = prepared.audioMix
            // The project clock defines the requested range, not the native
            // exporter's inference from the last (possibly sparse or scaled)
            // source sample. The decoded output is still validated below.
            session.timeRange = CMTimeRange(start: .zero, duration: prepared.duration)
            session.shouldOptimizeForNetworkUse = true
            do {
#if DEBUG
                if debugNativeDecodeFailure {
                    // Exercise the real shipping recovery with the exact native
                    // error identity observed in Build 284. No output is fabricated.
                    throw NSError(domain: AVFoundationErrorDomain, code: -11821)
                }
#endif
                try await session.export(to: scratch, as: .mp4)
                nativeCandidate = true
            } catch {
                try Task.checkCancellation()
                let nativeError = error as NSError
                guard let ticks = exactProjectTicks(prepared.duration),
                      RetimedExportCoverage.permitsDecodeRecovery(domain: nativeError.domain,
                        code: nativeError.code, durationTicks: ticks,
                        hasScaledPicture: prepared.hasScaledPicture, hasAudio: prepared.hasAudio,
                        withinUHD: !resolution.exceedsUHD) ||
                      ExportTrackCoverage.permitsQueuedDecodeRetry(domain:nativeError.domain,
                        code:nativeError.code,durationTicks:ticks,withinUHD:!resolution.exceedsUHD,
                        queued:queuedCoverageRecovery) else { throw error }
                if fm.fileExists(atPath: scratch.path) { try fm.removeItem(at: scratch) }
                let overlay = CaptionFrameOverlay.clean(width: width, height: height, durationTicks: ticks)
                try await CaptionBurnExport.export(composition: prepared.composition, visuals: prepared.visuals,
                    audioMix: prepared.audioMix, duration: prepared.duration, overlay: overlay,
                    blackOnly: !prepared.hasPicture, to: scratch, boundedQueuedSuffixRecovery: true)
                guard try await hasRetimedCoverage(scratch, prepared: prepared, durationTicks: ticks)
                else { throw PipelineIssue.unsupported("The alternate export lost picture or audio coverage. No incomplete file was published.") }
                try await ExportTrackCoverageCheck.verify(original: prepared.composition, output: scratch,
                    expectedTicks: ticks, forceDecodedVideo: true, forceDecodedAudio: true)
                recoveredDecodeFailure = true
            }
            if !recoveredDecodeFailure, prepared.hasScaledPicture, prepared.hasAudio, !resolution.exceedsUHD,
               let durationTicks = exactProjectTicks(prepared.duration),
               CaptionFrameSequence(durationTicks: durationTicks) != nil,
               try await hasRetimedCoverage(scratch,prepared:prepared,durationTicks:durationTicks) == false {
                // Build 263 produced 13.366s of picture and 6.663s of
                // audio for a 13.5s graph. Discard these private scratch
                // bytes and use the exact picture/independent audio writer.
                // Keep the successful one-pass fast path for normal exports.
                try Task.checkCancellation()
                try fm.removeItem(at:scratch)
                nativeCandidate = false
                let overlay = CaptionFrameOverlay.clean(width:width,height:height,durationTicks:durationTicks)
                try await CaptionBurnExport.export(composition:prepared.composition,visuals:prepared.visuals,
                    audioMix:prepared.audioMix,duration:prepared.duration,overlay:overlay,
                    blackOnly:!prepared.hasPicture,to:scratch)
                guard try await hasRetimedCoverage(scratch,prepared:prepared,durationTicks:durationTicks)
                else { throw PipelineIssue.unsupported("The retimed export lost picture or audio coverage. No incomplete file was published.") }
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--angel-speed-smoke") {
                    let marker = fm.temporaryDirectory.appendingPathComponent("Angel-retimed-extent-retry.txt")
                    try? Data("RETIMED_EXTENT_RETRY_V1: actual failed native candidate discarded and replacement extent verified".utf8).write(to:marker,options:.atomic)
                }
#endif
            }
        }
        try Task.checkCancellation()
        if queuedCoverageRecovery {
            try await recoverQueuedVideoCandidate(prepared, at: scratch, nativeCandidate: nativeCandidate)
        }
        // Re-open our temporary output; a successful callback alone does not
        // prove a muxed video and any expected audio survived the round trip.
        let encoded = AVURLAsset(url: scratch, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let seconds = try await encoded.load(.duration).seconds
        let tracks = try await encoded.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let video = tracks.first, seconds.isFinite, seconds > 0,
              abs(seconds - prepared.duration.seconds) <= 0.10 else {
            var details: [String] = []
            for track in try await encoded.load(.tracks) {
                let range = try await track.load(.timeRange)
                details.append("\(track.mediaType.rawValue): \(range.start.seconds)+\(range.duration.seconds)")
            }
            throw PipelineIssue.unsupported("The exported video did not match the timeline duration: expected \(prepared.duration.seconds)s, observed \(seconds)s, \(tracks.count) picture tracks; " + details.joined(separator: ", "))
        }
        let actualSize = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let displayed = CGRect(origin: .zero, size: actualSize).applying(transform).standardized.size
        guard abs(displayed.width - render.width) < 0.01,
              abs(displayed.height - render.height) < 0.01 else {
            throw PipelineIssue.unsupported("Encoder did not produce the requested \(width) × \(height) dimensions. No lower-resolution file was published.")
        }
        if captionPlan != nil, (actualSize != render || !transform.isIdentity) {
            throw PipelineIssue.unsupported("The caption export did not preserve the prepared canvas geometry.")
        }
        let formats = try await video.load(.formatDescriptions)
        guard !formats.isEmpty, resolution.maximumDimension <= 1920 ||
              formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC }) else {
            throw PipelineIssue.unsupported("High-resolution export requires verified HEVC video.")
        }
        if prepared.hasAudio, (try await encoded.loadTracks(withMediaType: .audio)).isEmpty {
            throw PipelineIssue.unsupported("The export lost its audio track.")
        }
        try Task.checkCancellation()
        guard !fm.fileExists(atPath: destination.path) else { throw PipelineIssue.alreadyExists }
        try fm.moveItem(at: scratch, to: destination)
#if DEBUG
        debugNativeDecodeRecovery?(recoveredDecodeFailure)
#endif
    }
}
