// SPDX-License-Identifier: MIT
import Foundation
import ImageIO
import EditingCore

/// Owns only the derived still until the caller commits the timeline edit.
/// Capture the actual clean composition, including the privacy/visual stack,
/// never the app screen, hidden source pixels, or a separately rendered guess.
@MainActor
enum FreezeFrameMedia {
    struct Result {
        let project: Project
        let clipID: UUID
        let imported: MediaAsset
    }

    static func create(project: Project, selectedClipID: UUID, playhead: Int64,
                       duration: Int64, prepared: PreparedMedia) async throws -> Result {
        let insertion = try FreezeFrameInsertion(project: project, selectedClipID: selectedClipID,
                                                 playhead: playhead, duration: duration)
        let end = project.clips.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Angel-Quick-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Freeze.png")
        _ = try await QuickOutput.frame(prepared, requestedTick: insertion.tick, durationTicks: end, to: url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (properties[kCGImagePropertyPixelWidth] as? Int) == project.canvasWidth,
              (properties[kCGImagePropertyPixelHeight] as? Int) == project.canvasHeight
        else { throw FreezeFrameError.invalidStill }
        let asset = try await MediaPipeline.importFile(url)
        do {
            try Task.checkCancellation()
            let result = try insertion.completing(with: asset)
            return Result(project: result.project, clipID: result.clipID, imported: asset)
        } catch {
            try? MediaPipeline.discardUncommittedImport(asset)
            throw error
        }
    }
}
