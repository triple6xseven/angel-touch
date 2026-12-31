// SPDX-License-Identifier: MIT
import SwiftUI
@preconcurrency import AVFoundation
@preconcurrency import CoreGraphics
import ImageIO
import EditingCore

/// Requests are opportunistic. There is deliberately no pending decode
/// queue: a busy caller can display its explicit fallback and retry briefly.
/// The original recording is never copied into this cache or modified.
@MainActor
enum TimelineThumbnails {
    enum Outcome {
        case image(CGImage)
        case busy
        case unavailable
    }

    enum Purpose: Hashable, Sendable {
        case timeline, projectCover
        nonisolated var width: Int { self == .timeline ? 128 : 512 }
        nonisolated var videoHeight: Int { self == .timeline ? 72 : 512 }
        nonisolated var entryLimit: Int { self == .timeline ? 32 : 12 }
        nonisolated var byteLimit: Int { (self == .timeline ? 4 : 8) * 1024 * 1024 }
    }

    private struct Key: Hashable {
        let identity: EvidenceCache.Key
        let kind: String
        let purpose: Purpose
    }

    private struct Entry {
        let key: Key
        let image: CGImage
        let bytes: Int
    }

    private enum DecodeIssue: Error { case unavailable }

    private static let maximumDecoders = 2
    private static var entries: [Entry] = [] // most recently used first
    private static var retainedBytes: [Purpose: Int] = [:]
    private static var active: Set<Key> = []

    private static func remove(at index: Int) {
        let entry = entries.remove(at: index)
        retainedBytes[entry.key.purpose, default: 0] -= entry.bytes
    }

    /// A stable source tick, not the current playback time. Exposed for the
    /// simulator fixture as well as the timeline thumbnails.
    static func load(asset: MediaAsset, sourceTick: Int64, purpose: Purpose = .timeline) async -> Outcome {
        guard !Task.isCancelled,
              let cacheTick = ThumbnailSourceClock.cacheTick(kind: asset.kind, durationTicks: asset.durationTicks,
                                                               requestedTick: sourceTick),
              let url = try? MediaPipeline.mediaURL(for: asset),
              let identity = EvidenceCache.key(for: url, assetID: asset.id,
                                                startTicks: cacheTick, durationTicks: 1)
        else { return .unavailable }
        let key = Key(identity: identity, kind: asset.kind.rawValue, purpose: purpose)

        func isCurrent() -> Bool {
            !Task.isCancelled &&
            EvidenceCache.key(for: url, assetID: asset.id,
                              startTicks: cacheTick, durationTicks: 1) == identity
        }

        // A changed source identity must not return an older cached image.
        if let position = entries.firstIndex(where: { $0.key == key }) {
            guard isCurrent() else {
                remove(at: position)
                return .unavailable
            }
            let entry = entries.remove(at: position)
            entries.insert(entry, at: 0)
            return .image(entry.image)
        }
        guard active.count < maximumDecoders, !active.contains(key),
              purpose != .projectCover || !active.contains(where: { $0.purpose == .projectCover })
        else { return .busy }
        active.insert(key)
        // Keep the slot occupied until the actual worker exits, including
        // when cancellation has been requested but native decode is draining.
        defer { _ = active.remove(key) }

        let kind = asset.kind
        let worker = Task.detached(priority: .utility) {
            try await decode(url: url, kind: kind, sourceTick: cacheTick, purpose: purpose)
        }
        do {
            let frame = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            guard isCurrent() else { return .unavailable }
            let (bytes, overflow) = frame.bytesPerRow.multipliedReportingOverflow(by: frame.height)
            guard !overflow, bytes > 0, bytes <= purpose.byteLimit else { return .unavailable }

            // Same key requests are excluded while decoding; replacement is
            // also handled explicitly for a stale/evicted entry.
            if let prior = entries.firstIndex(where: { $0.key == key }) {
                remove(at: prior)
            }
            // Drop other identities for this exact asset/tick after a
            // replacement, so stale frames do not consume the cache budget.
            for index in entries.indices.reversed() where
                entries[index].key.purpose == purpose &&
                entries[index].key.identity.assetID == key.identity.assetID &&
                entries[index].key.identity.startTicks == key.identity.startTicks {
                remove(at: index)
            }
            // Evict only within this profile: higher-resolution covers
            // cannot evict the cheap montage frames.
            while entries.filter({ $0.key.purpose == purpose }).count >= purpose.entryLimit ||
                  retainedBytes[purpose, default: 0] + bytes > purpose.byteLimit {
                guard let oldest = entries.lastIndex(where: { $0.key.purpose == purpose }) else {
                    return .unavailable
                }
                remove(at: oldest)
            }
            entries.insert(Entry(key: key, image: frame, bytes: bytes), at: 0)
            retainedBytes[purpose, default: 0] += bytes
            return .image(frame)
        } catch {
            // No placeholder bitmap is returned as if a media frame had
            // decoded successfully. Only the view supplies a fallback icon.
            return .unavailable
        }
    }

    private nonisolated static func decode(url: URL, kind: MediaAsset.Kind,
                                           sourceTick: Int64, purpose: Purpose) async throws -> CGImage {
        try Task.checkCancellation()
        switch kind {
        case .audio, .subjectMatte:
            throw DecodeIssue.unavailable
        case .image:
            // ImageIO decodes a bounded thumbnail and applies EXIF rotation
            // and mirroring without expanding the full-resolution image.
            return try autoreleasepool {
                let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: purpose.width,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
                else { throw DecodeIssue.unavailable }
                try Task.checkCancellation()
                return try independentBitmap(image, maxWidth: purpose.width, maxHeight: purpose.width,
                                             decodeLimit: purpose.width, cover: purpose == .projectCover)
            }
        case .video:
            let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let range = try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                guard let track = try await source.loadTracks(withMediaType: .video).first
                else { throw DecodeIssue.unavailable }
                return try await track.load(.timeRange)
            }, onCancel: { source.cancelLoading() })
            try Task.checkCancellation()
            let requested = CMTime(value: sourceTick, timescale: Project.timescale)
            let end = CMTimeRangeGetEnd(range)
            guard range.isValid, range.start.isNumeric, end.isNumeric,
                  requested >= range.start, requested < end else { throw DecodeIssue.unavailable }

            let generator = AVAssetImageGenerator(asset: source)
            generator.appliesPreferredTrackTransform = true
            // Timeline stays at 128×72. Draft covers retain orientation
            // in a separately bounded 512×512 square decode budget.
            generator.maximumSize = CGSize(width: purpose.width, height: purpose.width)
            // Bound seek approximation so thumbnails don't jump to arbitrary
            // far-away keyframes. This view represents the requested source
            // position; nearest presentation frame within 100ms is sufficient.
            let tolerance = CMTime(value: 60, timescale: 600)
            let before = min(tolerance, requested - range.start)
            let after = min(tolerance, end - requested)
            generator.requestedTimeToleranceBefore = before
            generator.requestedTimeToleranceAfter = after
            defer { generator.cancelAllCGImageGeneration() }
            let decoded = try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                return try await generator.image(at: requested)
            }, onCancel: { generator.cancelAllCGImageGeneration() })
            try Task.checkCancellation()
            guard decoded.actualTime.isNumeric, decoded.actualTime >= range.start,
                  decoded.actualTime < end,
                  decoded.actualTime >= requested - before,
                  decoded.actualTime <= requested + after
            else { throw DecodeIssue.unavailable }
            return try autoreleasepool {
                try independentBitmap(decoded.image, maxWidth: purpose.width, maxHeight: purpose.videoHeight,
                                      decodeLimit: purpose.width, cover: purpose == .projectCover)
            }
        }
    }

    /// Retain only a small independent 8-bit bitmap, not an AVFoundation
    /// decoder surface or a source image provider backed by a large image.
    private nonisolated static func independentBitmap(_ image: CGImage, maxWidth: Int,
                                                      maxHeight: Int, decodeLimit: Int, cover: Bool) throws -> CGImage {
        let sourceWidth = image.width, sourceHeight = image.height
        guard sourceWidth > 0, sourceHeight > 0,
              sourceWidth <= decodeLimit, sourceHeight <= decodeLimit
        else { throw DecodeIssue.unavailable }
        let scale = min(1, min(Double(maxWidth) / Double(sourceWidth), Double(maxHeight) / Double(sourceHeight)))
        let width = max(1, Int((Double(sourceWidth) * scale).rounded(.down)))
        let height = max(1, Int((Double(sourceHeight) * scale).rounded(.down)))
        guard width <= maxWidth, height <= maxHeight,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw DecodeIssue.unavailable }
        bitmap.setBlendMode(.copy)
        bitmap.interpolationQuality = cover ? .high : .medium
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        try Task.checkCancellation()
        guard let copy = bitmap.makeImage() else { throw DecodeIssue.unavailable }
        return copy
    }
}

/// A real, small frame preview for a timeline cell. Its task is tied to the
/// immutable source request, not the player's periodically changing clock.
@MainActor
struct TimelineThumbnailView: View {
    let asset: MediaAsset
    let sourceTick: Int64
    var purpose: TimelineThumbnails.Purpose = .timeline

    private struct RequestIdentity: Hashable {
        let assetID: UUID
        let filename: String
        let kind: String
        let duration: Int64
        let tick: Int64
        let purpose: TimelineThumbnails.Purpose
    }

    private struct Presented {
        let request: RequestIdentity
        let image: CGImage
    }

    @State private var displayed: Presented?
    @State private var activeIdentity: RequestIdentity?

    private var identity: RequestIdentity {
        RequestIdentity(assetID: asset.id, filename: asset.filename, kind: asset.kind.rawValue,
                        duration: asset.durationTicks, tick: sourceTick, purpose: purpose)
    }

    var body: some View {
        let request = identity
        GeometryReader { geometry in
            ZStack {
                fallback
                if let displayed, displayed.request == request {
                    Image(decorative: displayed.image, scale: 1, orientation: .up)
                        .resizable().interpolation(purpose == .projectCover ? .high : .medium).scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .task(id: request) {
            activeIdentity = request
            displayed = nil
            guard asset.kind != .audio else { return }
            // No queued decoder work: retry a busy slot a bounded number
            // of times while this exact cell's task remains visible.
            for attempt in 0..<5 {
                guard !Task.isCancelled, activeIdentity == request else { return }
                let outcome = await TimelineThumbnails.load(asset: asset, sourceTick: sourceTick, purpose: purpose)
                guard !Task.isCancelled, activeIdentity == request else { return }
                switch outcome {
                case .image(let frame):
                    displayed = Presented(request: request, image: frame)
                    return
                case .unavailable:
                    return
                case .busy:
                    if attempt < 4 {
                        do { try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 150_000_000) }
                        catch { return }
                    }
                }
            }
        }
        .onDisappear {
            activeIdentity = nil
            displayed = nil
        }
        .accessibilityLabel(Text(accessibilityDescription))
    }

    private var fallback: some View {
        ZStack {
            Color.white.opacity(0.065)
            VStack(spacing: 2) {
                Image(systemName: asset.kind == .audio ? "speaker.wave.2" : asset.kind == .image ? "photo" : "film")
                    .font(.system(size: 12, weight: .medium))
                Text(asset.kind == .audio ? "Audio" : "Preview")
                    .font(.system(size: 8, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
        }
    }

    private var accessibilityDescription: String {
        if asset.kind == .audio { return "Audio clip" }
        if displayed?.request == identity { return asset.kind == .image ? "Image thumbnail" : "Video frame thumbnail" }
        return "Media thumbnail unavailable"
    }
}
