import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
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
private func loadPoster(_ url: URL) throws -> CGImage {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 1920,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw PipelineIssue.unsupported("This image could not be decoded.") }
    return image
}

// A still is a real H.264 video source. One immutable pixel buffer is reused;
// no frames are retained in a timeline array. The duration is exactly 3 seconds.
private func writeStillMovie(imageAt source: URL?, to output: URL) async throws {
    let poster = try source.map(loadPoster)
    let w = max(16, ((poster?.width ?? 16) + 1) / 2 * 2)
    let h = max(16, ((poster?.height ?? 16) + 1) / 2 * 2)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h
    ])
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

@MainActor
struct PreparedMedia {
    fileprivate let composition: AVMutableComposition
    fileprivate let visuals: AVMutableVideoComposition
    fileprivate let audioMix: AVAudioMix?
    fileprivate let duration: CMTime
    fileprivate let hasAudio: Bool
    // AVAssetTrack references an owning asset; keep inputs alive through export.
    fileprivate let sources: [AVURLAsset]
    func makePlayerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = visuals
        item.audioMix = audioMix
        return item
    }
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

    // A logical timeline lane may need two simultaneous pictures, so the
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
        var supportsGradeGeometry: Bool
    }

    /// One actual, inserted native audio segment (not the whole clip when
    /// its source track starts late or ends early). The envelope remains tied
    /// to absolute source coordinates after a trim, split, or timeline move.
    private struct AudioSegment {
        let source: CMTimeRange
        let timelineStart: CMTime
        let envelope: ClipAudioEnvelope?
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
            let mapped = segment.timelineStart + delta
            guard delta.isNumeric, mapped.isNumeric,
                  CMTimeCompare(start + delta, boundary) == 0,
                  CMTimeCompare(mapped - segment.timelineStart, delta) == 0,
                  result.last.map({ mapped > $0.time }) ?? true else { throw PipelineIssue.invalidTime }
            result.append(AudioPoint(time: mapped, gain: try sourceGain(segment.envelope, at: boundary)))
        }
        return result
    }

    private static func buildAudioMix(lanes: [Int: AVMutableCompositionTrack],
                                      segments: [CMPersistentTrackID: [AudioSegment]]) throws -> AVAudioMix? {
        var built: [(track: AVMutableCompositionTrack, points: [[AudioPoint]])] = []
        for lane in lanes.keys.sorted() {
            try Task.checkCancellation()
            guard let track = lanes[lane], let spans = segments[track.trackID], !spans.isEmpty else {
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
            // Tracks not named by an AVAudioMix retain their default unity
            // gain. Keep explicit resets on every segment of affected lanes.
            if laneHasNonUnity { built.append((track, points)) }
        }
        // No mix for clean projects, visual-only lanes, or clips whose
        // trims removed all non-unity portions of their anchored envelopes.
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
                    // Each range has an explicit initial volume, even the
                    // first 1→1 range of a default clip following a faded or
                    // muted clip. A constant ramp resets the lane without an
                    // overlapping, unbounded setVolume at the same time.
                    // No ramp straddles a break, gap, or segment boundary.
                    parameters.setVolumeRamp(fromStartVolume: a.gain, toEndVolume: b.gain,
                                             timeRange: range)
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

    private static func blackSource() async throws -> AVURLAsset {
        let root = try mediaFolder()
        let path = root.appendingPathComponent("black-v1.mov")
        if !FileManager.default.fileExists(atPath: path.path) {
            let temp = root.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
            defer { try? FileManager.default.removeItem(at: temp) }
            try await writeStillMovie(imageAt: nil, to: temp)
            if !FileManager.default.fileExists(atPath: path.path) { try FileManager.default.moveItem(at: temp, to: path) }
        }
        return AVURLAsset(url: path, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    }

    static func prepare(_ project: Project) async throws -> PreparedMedia {
        try project.validate()
        guard !project.clips.isEmpty else { throw PipelineIssue.empty }
        guard !project.clips.contains(where: { $0.reversed }) else {
            throw PipelineIssue.unsupported("Reverse rendering is not available in this build. Undo the reverse edit.")
        }
        guard project.canvasWidth <= 4096, project.canvasHeight <= 4096,
              project.canvasWidth.isMultiple(of: 2), project.canvasHeight.isMultiple(of: 2)
        else { throw PipelineIssue.unsupported("Use an even canvas size up to 4096 pixels per side.") }
        let comp = AVMutableComposition()
        let canvas = CGSize(width: project.canvasWidth, height: project.canvasHeight)
        let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
        var opened: [UUID: AVURLAsset] = [:]
        var videoLanes: [PictureLane: AVMutableCompositionTrack] = [:]
        var audioLanes: [Int: AVMutableCompositionTrack] = [:]
        let evaluateAudioEnvelopes = project.clips.contains { clip in
            guard let envelope = clip.audioEnvelope else { return false }
            return envelope.gainPercent != 100 || envelope.fadeInTicks > 0 || envelope.fadeOutTicks > 0
        }
        // The default all-unity project allocates neither segment records nor
        // AVAudioMix input parameters. When needed, collect every actual lane
        // segment, including defaults, to reset their gain at each boundary.
        var audioSegments: [CMPersistentTrackID: [AudioSegment]] = [:]
        // A candidate only requests metadata validation. The actual choice
        // of compositor is made from inserted picture layers below, so a
        // trimmed-out or otherwise absent graded picture does not activate it.
        let hasGradeCandidate = project.clips.contains { $0.colorGrade.map { !$0.isNeutral } ?? false }
        var metadata: [UUID: VideoMetadata] = [:]
        var insertedEnds: [CMPersistentTrackID: CMTime] = [:]
        var layers: [Layer] = []
        let totalTicks = project.clips.map { $0.timelineStartTicks + $0.sourceDurationTicks }.max()!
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
                    to destination: AVMutableCompositionTrack, at position: CMTime) throws {
            let previous = insertedEnds[destination.trackID] ?? .zero
            guard position >= previous else { throw PipelineIssue.malformed }
            if position > previous {
                destination.insertEmptyTimeRange(CMTimeRange(start: previous, end: position))
            }
            try destination.insertTimeRange(portion, of: source, at: position)
            insertedEnds[destination.trackID] = position + portion.duration
        }
        for clip in project.clips.sorted(by: { $0.timelineStartTicks < $1.timelineStartTicks }) {
            try Task.checkCancellation()
            guard let asset = assets[clip.assetID] else { throw PipelineIssue.malformed }
            let av: AVURLAsset
            if let cached = opened[asset.id] { av = cached }
            else {
                let orig = try mediaURL(for: asset)
                let url = asset.kind == .image
                    ? orig.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("still.mov") : orig
                guard FileManager.default.fileExists(atPath: url.path) else { throw PipelineIssue.missing }
                av = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                opened[asset.id] = av
            }
            let source = CMTimeRange(start: tick(clip.sourceStartTicks), duration: tick(clip.sourceDurationTicks))
            let at = tick(clip.timelineStartTicks)
            // Track start times need not match asset start: preserve delayed audio
            // and trim offsets instead of moving a soundtrack ahead of its picture.
            for type in [AVMediaType.video, AVMediaType.audio] {
                guard let src = try await av.loadTracks(withMediaType: type).first else { continue }
                let actual = try await src.load(.timeRange)
                let portion = CMTimeRangeGetIntersection(source, otherRange: actual)
                guard portion.isValid, portion.duration > .zero else { continue }
                let position = at + (portion.start - source.start)
                if type == .audio {
                    let dest = try lane(clip.track, type, in: &audioLanes)
                    try append(portion, of: src, to: dest, at: position)
                    if evaluateAudioEnvelopes {
                        let offset = portion.start - source.start
                        guard offset.isNumeric, position.isNumeric,
                              CMTimeCompare(source.start + offset, portion.start) == 0,
                              CMTimeCompare(position - at, offset) == 0 else { throw PipelineIssue.invalidTime }
                        audioSegments[dest.trackID, default: []].append(AudioSegment(
                            source: portion, timelineStart: position, envelope: clip.audioEnvelope))
                    }
                    continue
                }

                let info: VideoMetadata
                if let cached = metadata[asset.id] { info = cached }
                else {
                    info = try await videoMetadata(src, checkGradeGeometry: hasGradeCandidate)
                    metadata[asset.id] = info
                }
                let geometry = try ClipGeometry.layers(layout: clip.visualLayout,
                    naturalSize: info.naturalSize, preferredTransform: info.preferredTransform,
                    canvasSize: canvas)
                guard !geometry.isEmpty, geometry.count <= 2 else { throw PipelineIssue.malformed }
                if geometry.contains(where: { $0.sourceCrop != nil }), !info.supportsPixelCrop {
                    throw PipelineIssue.unsupported("Cropping requires a video with stable square-pixel dimensions.")
                }

                let grade: ClipColorGrade? = clip.colorGrade.flatMap { $0.isNeutral ? nil : $0 }
                // Both views use exactly the same source interval and grade;
                // splitting the visual never advances, repeats or doubles sound.
                for (index, picture) in geometry.enumerated() {
                    let key = PictureLane(track: clip.track, layer: index)
                    let dest = try lane(key, .video, in: &videoLanes)
                    try append(portion, of: src, to: dest, at: position)
                    layers.append(Layer(start: position, end: position + portion.duration,
                        order: clip.track, picture: index, track: dest,
                        sourceCrop: picture.sourceCrop, transform: picture.transform,
                        sourceSize: info.naturalSize, grade: grade,
                        supportsGradeGeometry: info.supportsGradeGeometry))
                }
            }
        }
        let useGradeCompositor = layers.contains { $0.grade != nil }
        if useGradeCompositor, !layers.allSatisfy({ $0.supportsGradeGeometry }) {
            // Every currently visible source (graded or not) will use the
            // custom compositor. Reject ambiguous source coordinates instead
            // of rendering a padded/offset/anisotropic frame against the
            // clean-aperture transform or silently falling back to no grade.
            throw PipelineIssue.unsupported("Color grading requires all picture sources to have stable, square-pixel full-frame dimensions.")
        }
        // Explicit black plate: leading gaps, gaps after a non-ripple trim, and
        // audio-only edits have real video frames rather than undefined pixels.
        let backgroundAsset = try await blackSource()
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
        if useGradeCompositor {
            var instructions: [GradeVideoInstruction] = []
            // The very same boundary sweep and front-to-back ordering as the
            // native graph. Ungraded layers stay nil; the black plate is a
            // neutral source only when no picture is active.
            try BoundarySweep.forEach(from: CMTime.zero, to: end, spans: spans,
                orderedBefore: { lhs, rhs in
                    let a = layers[lhs], b = layers[rhs]
                    return a.order == b.order ? a.picture < b.picture : a.order > b.order
                }) { start, until, active in
                try Task.checkCancellation()
                var stack = active.map { index in
                    let layer = layers[index]
                    return GradeCompositionLayer(trackID: layer.track.trackID,
                                                 sourceSize: layer.sourceSize, sourceCrop: layer.sourceCrop,
                                                 transform: layer.transform, grade: layer.grade)
                }
                if stack.isEmpty {
                    stack.append(GradeCompositionLayer(trackID: plate.trackID,
                                                       sourceSize: blackSize, sourceCrop: nil,
                                                       transform: blackTransform, grade: nil))
                }
                let instruction = GradeVideoInstruction(timeRange: CMTimeRange(start: start, end: until),
                                                        canvasSize: canvas, layers: stack)
                try instruction.validate()
                instructions.append(instruction)
            }
            visuals.customVideoCompositorClass = GradeVideoCompositor.self
            // The grade math is defined in a linear Rec.709 working pipeline;
            // the custom compositor and streaming caption export use SDR
            // signaling, without changing the neutral native path's colors.
            visuals.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            visuals.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            visuals.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            visuals.instructions = instructions
        } else {
            var instructions: [AVMutableVideoCompositionInstruction] = []
            try BoundarySweep.forEach(from: CMTime.zero, to: end, spans: spans,
                orderedBefore: { lhs, rhs in
                    let a = layers[lhs], b = layers[rhs]
                    return a.order == b.order ? a.picture < b.picture : a.order > b.order
                }) { start, until, active in
                try Task.checkCancellation()
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: start, end: until)
                var stack = active.map { index -> AVVideoCompositionLayerInstruction in
                    let layer = layers[index]
                    let l = AVMutableVideoCompositionLayerInstruction(assetTrack: layer.track)
                    // Crop in raw-source coordinates (before display orientation),
                    // then map the visible pixels onto the canvas. A new
                    // instruction per interval prevents leaking one clip's crop
                    // into a following clip sharing the same native picture lane.
                    if let crop = layer.sourceCrop { l.setCropRectangle(crop, at: start) }
                    l.setTransform(layer.transform, at: start)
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
                }
                instruction.layerInstructions = stack
                instructions.append(instruction)
            }
            visuals.instructions = instructions
        }
        let audioMix: AVAudioMix?
        if evaluateAudioEnvelopes {
            audioMix = try buildAudioMix(lanes: audioLanes, segments: audioSegments)
        } else {
            audioMix = nil
        }
        try Task.checkCancellation()
        return PreparedMedia(composition: comp, visuals: visuals, audioMix: audioMix, duration: end,
                             hasAudio: !audioLanes.isEmpty, sources: Array(opened.values) + [backgroundAsset])
    }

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

    static func export(_ prepared: PreparedMedia, to destination: URL,
                       captionPlan: CaptionBurnPlan? = nil) async throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp4" else {
            throw PipelineIssue.unsupported("Choose a local MP4 export destination.")
        }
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
        }
        try Task.checkCancellation()
        guard prepared.visuals.animationTool == nil else { throw PipelineIssue.cannotRender }
        if let plan = captionPlan {
            let overlay = try captionOverlayForExport(prepared, plan: plan)
            // Captioned MP4s use the streaming frame reader/writer. There is
            // deliberately no AVAssetExportSession fallback: a captioned
            // request cannot silently produce a clean MP4.
            defer { withExtendedLifetime(overlay) {} }
            try await CaptionBurnExport.export(composition: prepared.composition,
                                               visuals: prepared.visuals, audioMix: prepared.audioMix,
                                               duration: prepared.duration, overlay: overlay, to: scratch)
            guard prepared.visuals.animationTool == nil else { throw PipelineIssue.cannotRender }
        } else {
            guard let session = AVAssetExportSession(asset: prepared.composition, presetName: AVAssetExportPresetHighestQuality),
                  session.supportedFileTypes.contains(.mp4) else { throw PipelineIssue.cannotRender }
            session.videoComposition = prepared.visuals
            session.audioMix = prepared.audioMix
            session.shouldOptimizeForNetworkUse = true
            try Task.checkCancellation()
            try await session.export(to: scratch, as: .mp4)
        }
        try Task.checkCancellation()
        // Re-open our temporary output; a successful callback alone does not
        // prove a muxed video and any expected audio survived the round trip.
        let encoded = AVURLAsset(url: scratch, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let seconds = try await encoded.load(.duration).seconds
        let encodedVideo = try await encoded.loadTracks(withMediaType: .video)
        guard !encodedVideo.isEmpty, seconds.isFinite, seconds > 0,
              abs(seconds - prepared.duration.seconds) <= 0.10 else {
            throw PipelineIssue.unsupported("The exported video did not match the timeline duration.")
        }
        if captionPlan != nil {
            guard encodedVideo.count == 1, let track = encodedVideo.first else { throw PipelineIssue.cannotRender }
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            guard size == prepared.visuals.renderSize, transform.isIdentity else {
                throw PipelineIssue.unsupported("The caption export did not preserve the prepared canvas geometry.")
            }
        }
        if prepared.hasAudio, (try await encoded.loadTracks(withMediaType: .audio)).isEmpty {
            throw PipelineIssue.unsupported("The export lost its audio track.")
        }
        try Task.checkCancellation()
        guard !fm.fileExists(atPath: destination.path) else { throw PipelineIssue.alreadyExists }
        try fm.moveItem(at: scratch, to: destination)
    }
}
