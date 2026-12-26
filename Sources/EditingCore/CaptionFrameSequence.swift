// SPDX-License-Identifier: MIT

/// Constant-storage, exact 30fps frame-sequence guard for caption burn-in.
/// Frames start at tick zero; each next frame advances by the plan's frame
/// duration. A partial last frame is required if the movie ends between grid
/// points. A writer must check `isComplete` before ending the session.
public struct CaptionFrameSequence: Equatable, Sendable {
    public let frameCount: Int64
    public private(set) var acceptedCount: Int64 = 0

    public init?(durationTicks: Int64) {
        let step = CaptionBurnPlan.frameTicks
        guard step > 0, durationTicks > 0,
              durationTicks <= CaptionBurnPlan.maximumDurationTicks
        else { return nil }
        // ceil(duration / step), without overflowing duration + step - 1.
        frameCount = (durationTicks - 1) / step + 1
    }

    public var isComplete: Bool { acceptedCount == frameCount }

    /// Accept only the next exact grid tick. Failed observations (negative,
    /// duplicate, skipped, out of order or extra) do not advance the cursor.
    public mutating func accept(tick: Int64) -> Bool {
        guard acceptedCount < frameCount else { return false }
        // Because acceptedCount < ceil(duration / step), its product with
        // step is <= duration - 1. The validated duration limit also bounds
        // both the multiplication and the following increment.
        let expected = acceptedCount * CaptionBurnPlan.frameTicks
        guard tick == expected else { return false }
        acceptedCount += 1
        return true
    }
}
