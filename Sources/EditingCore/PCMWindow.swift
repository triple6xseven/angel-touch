// SPDX-License-Identifier: MIT

/// Exact 48 kHz sample-window intersection. Decoder trim is already reflected
/// in effectiveStart/End; never apply attached trim a second time.
public struct PCMWindow: Equatable, Sendable {
    public let offset: Int
    public let count: Int
    public let start: Int64
    public var end: Int64 { start + Int64(count) }

    public static func clip(rawStart: Int64, rawCount: Int, effectiveStart: Int64,
                            effectiveEnd: Int64, timelineEnd: Int64,
                            previousEnd: Int64?) -> PCMWindow? {
        guard rawCount > 0, rawCount <= 48_000 * 4, timelineEnd > 0 else { return nil }
        let (rawEnd, overflow) = rawStart.addingReportingOverflow(Int64(rawCount))
        guard !overflow, effectiveStart >= rawStart, effectiveEnd <= rawEnd,
              effectiveStart < effectiveEnd else { return nil }
        let start = max(0, effectiveStart), end = min(timelineEnd, effectiveEnd)
        guard end > start, previousEnd.map({ start >= $0 }) ?? true else { return nil }
        return PCMWindow(offset: Int(start - rawStart), count: Int(end - start), start: start)
    }
}
