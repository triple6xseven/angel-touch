// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Photos
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Local input and output boundaries for Photo Studio. The caller retains
/// each temporary file for as long as a renderer or a share action needs it.
enum StudioSource {
    private enum Issue: LocalizedError {
        case invalidImage, unavailableFrame, writeFailed, permission

        var errorDescription: String? {
            switch self {
            case .invalidImage:
                return "Choose an image that’s available on this device."
            case .unavailableFrame:
                return "Couldn’t read this frame. Move the playhead to another part of the clip."
            case .writeFailed:
                return "Couldn’t create a PNG. Check available storage and try again."
            case .permission:
                return "Allow Angel Touch to add photos in Settings, or share the PNG to Files."
            }
        }
    }

    /// Only access a Files provider inside the coordinated read. If a cloud
    /// provider is still resolving the URL, cancellation stops the wait.
    static func files(_ url: URL) async throws -> PickerOwnedFile {
        try Task.checkCancellation()
        guard url.isFileURL else { throw Issue.invalidImage }
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            var failure: NSError?
            var result: Result<PickerOwnedFile, Error>?
            coordinator.coordinate(readingItemAt: url, options: [], error: &failure) { readable in
                result = Result {
                    try Task.checkCancellation()
                    guard try imageType(at: readable).conforms(to: .image) else { throw Issue.invalidImage }
                    return try PickerOwnedFile.copy(readable, image: true)
                }
            }
            try Task.checkCancellation()
            if let failure { throw failure }
            guard let result else { throw Issue.invalidImage }
            return try result.get()
        }, onCancel: { coordinator.cancel() })
    }

    /// Decode from the original recording in source time. An end-of-clip
    /// playhead sits on an exclusive boundary, so seek just inside the track.
    static func frame(url: URL, seconds: Double) async throws -> PickerOwnedFile {
        try Task.checkCancellation()
        guard url.isFileURL, seconds.isFinite, seconds >= 0 else { throw Issue.unavailableFrame }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 4096, height: 4096)
        generator.dynamicRangePolicy = .forceSDR
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image: CGImage
        do {
            image = try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                guard let track = try await asset.loadTracks(withMediaType: .video).first
                else { throw Issue.unavailableFrame }
                let range = try await track.load(.timeRange)
                let end = CMTimeRangeGetEnd(range)
                guard range.isValid, range.start.isNumeric, end.isNumeric, end > range.start
                else { throw Issue.unavailableFrame }
                let target = CMTime(seconds: min(seconds, end.seconds), preferredTimescale: 600_000)
                let last = end - CMTime(value: 1, timescale: 600_000)
                let time = max(range.start, min(target, last))
                try Task.checkCancellation()
                return try await generator.image(at: time).image
            }, onCancel: {
                asset.cancelLoading()
                generator.cancelAllCGImageGeneration()
            })
        } catch {
            try Task.checkCancellation()
            throw Issue.unavailableFrame
        }
        try Task.checkCancellation()
        guard image.width <= 4096, image.height <= 4096 else { throw Issue.unavailableFrame }

        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("angel-frame-" + UUID().uuidString,
                                                                     isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = PickerOwnedFile(url: directory.appendingPathComponent("Frame.png"), directory: directory)
        guard let output = CGImageDestinationCreateWithURL(file.url as CFURL, UTType.png.identifier as CFString,
                                                           1, nil) else { throw Issue.writeFailed }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw Issue.writeFailed }
        try Task.checkCancellation()
        return file
    }

    /// Explicit Save only. Add the PNG itself to preserve alpha and avoid
    /// re-encoding. Let Photos finish the transaction before releasing the file.
    static func save(_ url: URL) async throws {
        try Task.checkCancellation()
        guard try imageType(at: url) == .png else { throw Issue.invalidImage }
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        try Task.checkCancellation()
        guard status == .authorized || status == .limited else { throw Issue.permission }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
        }
    }

    private static func imageType(at url: URL) throws -> UTType {
        guard url.isFileURL else { throw Issue.invalidImage }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0, let id = CGImageSourceGetType(source),
              let type = UTType(id as String) else { throw Issue.invalidImage }
        return type
    }
}

#if DEBUG
extension StudioSource {
    /// Exercise staging and the real video decoder without authorizing a
    /// Photos transaction or touching the user's library.
    static func qualify(photo: URL, video: URL) async throws -> String {
        let staged = try await files(photo)
        defer { staged.discard() }
        guard staged.url != photo, try Data(contentsOf: staged.url) == Data(contentsOf: photo)
        else { throw Issue.invalidImage }
        let frozen = try await frame(url: video, seconds: 1)
        defer { frozen.discard() }
        guard try imageType(at: frozen.url) == .png,
              let source = CGImageSourceCreateWithURL(frozen.url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == 320, image.height == 180 else { throw Issue.unavailableFrame }
        return "Photo Studio: verified owned Files copy and a decoded 320 × 180 PNG from the MP4."
    }
}
#endif
