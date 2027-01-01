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

    /// Only call after a successful reader EOF. A short omitted suffix
    /// may be fetched from the original graph, one actual frame at a time.
    /// No missing interior ticks or synthetic duplicates are accepted.
    /// Six ticks (200 ms) is a hard work bound; never reconstruct an empty
    /// long stream. A genuine one-frame movie is the sole empty-prefix case.
    public var terminalRecoveryTick: Int64? {
        let missing = frameCount - acceptedCount
        guard (1...6).contains(missing), acceptedCount > 0 || frameCount == 1 else { return nil }
        return acceptedCount * CaptionBurnPlan.frameTicks
    }

    /// Short queued caption streams reach the same native picture-reader
    /// EOF as alternate clean exports. Long, non-queued and 8K requests
    /// retain the ordinary six-frame bound.
    public static func permitsQueuedSuffixRecovery(durationTicks: Int64, withinUHD: Bool, queued: Bool) -> Bool {
        queued && withinUHD && (1...Int64(Project.timescale) * 60).contains(durationTicks)
    }

    /// Extended work budget only for a confirmed queued reader EOF.
    /// A 41/60-frame prefix was independently observed on a 2s
    /// movie. Bound reconstruction by time, canvas area and decoded prefix.
    /// This does not change the ordinary six-frame caption recovery cap.
    public static func queuedRecoveryFrameLimit(width: Int, height: Int) -> Int64 {
        guard (1...4096).contains(width), (1...4096).contains(height) else { return 0 }
        return min(24, 64_000_000 / (Int64(width) * Int64(height)))
    }

    public func queuedTerminalRecoveryTick(width: Int, height: Int) -> Int64? {
        let missing = frameCount - acceptedCount
        guard frameCount <= 1_800, acceptedCount >= (frameCount + 1) / 2,
              missing > 0, missing <= Self.queuedRecoveryFrameLimit(width: width, height: height)
        else { return nil }
        return acceptedCount * CaptionBurnPlan.frameTicks
    }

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

    /// Native readers may represent 1/30 s using a clock whose timescale is
    /// not divisible by 30 (e.g. 1,000 or 1,000,000,000). Accept only the
    /// unique nearest representation of the NEXT exact project tick, and
    /// only when representation error is at most half a project tick. This
    /// never rounds arbitrary jitter, fills a missing frame, or advances a
    /// cursor for a duplicate; the writer still receives the exact 600Hz tick.
    public mutating func acceptNative(value: Int64, timescale: Int32) -> Int64? {
        guard acceptedCount < frameCount, value >= 0, timescale > 0 else { return nil }
        let expected = acceptedCount * CaptionBurnPlan.frameTicks
        let nativeScale = Int64(timescale)
        let projectScale = Int64(Project.timescale)
        // Duration is limited to one hour and nativeScale is Int32; the
        // product is well below Int64.max. Use integer arithmetic throughout.
        let numerator = expected * nativeScale
        let whole = numerator / projectScale
        let remainder = numerator % projectScale
        // Core Media may reduce an exact rational timestamp, including the
        // actual first composed frame observed as 0/1 instead of 0/600.
        // Exact equality is safe at ANY positive timescale. A coarse clock
        // may not approximate a different frame; rounding is restricted to
        // clocks at least as fine as the 30fps grid and still uses the bound below.
        if remainder == 0 {
            guard value == whole, accept(tick: expected) else { return nil }
            return expected
        }
        guard timescale >= 30 else { return nil }
        let nearest = whole + (remainder * 2 >= projectScale ? 1 : 0)
        guard value == nearest else { return nil }
        let error = abs(nearest * projectScale - numerator)
        guard error * 2 <= nativeScale, accept(tick: expected) else { return nil }
        return expected
    }

}
