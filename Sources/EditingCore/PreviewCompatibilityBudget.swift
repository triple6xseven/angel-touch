// SPDX-License-Identifier: MIT
/// Automatic compatibility recovery is intentionally smaller than an export.
/// Bound both clip length and pixel-frame work; no unbounded background video
/// transcode is started after a native live view fails.
public enum PreviewCompatibilityBudget {
    public static let maximumDurationTicks = Int64(Project.timescale) * 30
    public static let maximumPixelFrames: Int64 = 300_000_000

    public static func permits(durationTicks: Int64, width: Int, height: Int) -> Bool {
        guard durationTicks > 0, durationTicks <= maximumDurationTicks,
              let resolution = CanvasResolution(width: width, height: height),
              resolution.maximumDimension <= 1920, width * height <= 1920 * 1080 else { return false }
        let grid = Int64(Project.timescale) / 30
        // The duration is already bounded, so the frame count and canvas
        // multiplication cannot overflow, including a partial final frame.
        let frames = (durationTicks + grid - 1) / grid
        return Int64(width * height) * frames <= maximumPixelFrames
    }
}
