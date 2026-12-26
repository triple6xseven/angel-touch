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

    private struct Key: Hashable {
        let identity: EvidenceCache.Key
        let kind: String
    }

    private struct Entry {
        let key: Key
        let image: CGImage
        let bytes: Int
    }

    private enum DecodeIssue: Error { case unavailable }

    private nonisolated static let videoWidth = 128
    private nonisolated static let videoHeight = 72
    private nonisolated static let stillLimit = 128
    private static let maximumEntries = 32
    private static let maximumBytes = 4 * 1024 * 1024
    private static let maximumDecoders = 2
    private static var entries: [Entry] = [] // most recently used first
    private static var retainedBytes = 0
    private static var active: Set<Key> = []

    /// A stable source tick, not the current playback time. Exposed for the
    /// simulator fixture as well as the timeline thumbnails.
    static func load(asset: MediaAsset, sourceTick: Int64) async -> Outcome {
        guard !Task.isCancelled, asset.kind != .audio,
              sourceTick >= 0, sourceTick < asset.durationTicks,
              let url = try? MediaPipeline.mediaURL(for: asset),
              let identity = EvidenceCache.key(for: url, assetID: asset.id,
                                                startTicks: sourceTick, durationTicks: 1)
        else { return .unavailable }
        let key = Key(identity: identity, kind: asset.kind.rawValue)

        func isCurrent() -> Bool {
            !Task.isCancelled &&
            EvidenceCache.key(for: url, assetID: asset.id,
                              startTicks: sourceTick, durationTicks: 1) == identity
        }

        // A changed source identity must not return an older cached image.
        if let position = entries.firstIndex(where: { $0.key == key }) {
            guard isCurrent() else {
                retainedBytes -= entries.remove(at: position).bytes
                return .unavailable
            }
            let entry = entries.remove(at: position)
            entries.insert(entry, at: 0)
            return .image(entry.image)
        }
        guard active.count < maximumDecoders, !active.contains(key) else { return .busy }
        active.insert(key)
        // Keep the slot occupied until the actual worker exits, including
        // when cancellation has been requested but native decode is draining.
        defer { _ = active.remove(key) }

        let kind = asset.kind
        let worker = Task.detached(priority: .utility) {
            try await decode(url: url, kind: kind, sourceTick: sourceTick)
        }
        do {
            let frame = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            guard isCurrent() else { return .unavailable }
            let (bytes, overflow) = frame.bytesPerRow.multipliedReportingOverflow(by: frame.height)
            guard !overflow, bytes > 0, bytes <= maximumBytes else { return .unavailable }

            // Same key requests are excluded while decoding; replacement is
            // also handled explicitly for a stale/evicted entry.
            if let prior = entries.firstIndex(where: { $0.key == key }) {
                retainedBytes -= entries.remove(at: prior).bytes
            }
            // Drop other identities for this exact asset/tick after a
            // replacement, so stale frames do not consume the cache budget.
            for index in entries.indices.reversed() where
                entries[index].key.identity.assetID == key.identity.assetID &&
                entries[index].key.identity.startTicks == key.identity.startTicks {
                retainedBytes -= entries.remove(at: index).bytes
            }
            while !entries.isEmpty &&
                  (entries.count >= maximumEntries || retainedBytes + bytes > maximumBytes) {
                retainedBytes -= entries.removeLast().bytes
            }
            guard entries.count < maximumEntries, retainedBytes + bytes <= maximumBytes
            else { return .unavailable }
            entries.insert(Entry(key: key, image: frame, bytes: bytes), at: 0)
            retainedBytes += bytes
            return .image(frame)
        } catch {
            // No placeholder bitmap is returned as if a media frame had
            // decoded successfully. Only the view supplies a fallback icon.
            return .unavailable
        }
    }

    private nonisolated static func decode(url: URL, kind: MediaAsset.Kind,
                                           sourceTick: Int64) async throws -> CGImage {
        try Task.checkCancellation()
        switch kind {
        case .audio:
            throw DecodeIssue.unavailable
        case .image:
            // ImageIO decodes a bounded thumbnail and applies EXIF rotation
            // and mirroring without expanding the full-resolution image.
            return try autoreleasepool {
                let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: stillLimit,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { throw DecodeIssue.unavailable }
                try Task.checkCancellation()
                return try independentBitmap(image, maxWidth: stillLimit, maxHeight: stillLimit)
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
            // Bound both decoder dimensions before/after right-angle
            // orientation, then fit the independent bitmap into 128×72.
            // A portrait decode must not be rejected just because its
            // upright height exceeds the landscape cell height.
            generator.maximumSize = CGSize(width: videoWidth, height: videoWidth)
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
                try independentBitmap(decoded.image, maxWidth: videoWidth, maxHeight: videoHeight)
            }
        }
    }

    /// Retain only a small independent 8-bit bitmap, not an AVFoundation
    /// decoder surface or a source image provider backed by a large image.
    private nonisolated static func independentBitmap(_ image: CGImage, maxWidth: Int,
                                                      maxHeight: Int) throws -> CGImage {
        let sourceWidth = image.width, sourceHeight = image.height
        guard sourceWidth > 0, sourceHeight > 0,
              sourceWidth <= stillLimit, sourceHeight <= stillLimit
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
        bitmap.interpolationQuality = .medium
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

    private struct RequestIdentity: Hashable {
        let assetID: UUID
        let filename: String
        let kind: String
        let duration: Int64
        let tick: Int64
    }

    private struct Presented {
        let request: RequestIdentity
        let image: CGImage
    }

    @State private var displayed: Presented?
    @State private var activeIdentity: RequestIdentity?

    private var identity: RequestIdentity {
        RequestIdentity(assetID: asset.id, filename: asset.filename, kind: asset.kind.rawValue,
                        duration: asset.durationTicks, tick: sourceTick)
    }

    var body: some View {
        let request = identity
        GeometryReader { geometry in
            ZStack {
                fallback
                if let displayed, displayed.request == request {
                    Image(decorative: displayed.image, scale: 1, orientation: .up)
                        .resizable().scaledToFill()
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
                let outcome = await TimelineThumbnails.load(asset: asset, sourceTick: sourceTick)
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
