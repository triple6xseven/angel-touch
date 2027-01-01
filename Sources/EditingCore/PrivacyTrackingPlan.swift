// SPDX-License-Identifier: MIT
import Foundation

/// A read-only motion sampling schedule rooted at the user-reviewed source
/// position. Each direction starts from the same observation; no direction
/// can use a result from the other direction as its seed.
public struct PrivacyTrackingPlan: Equatable, Sendable {
    public let start: Int64
    public let end: Int64
    public let anchor: Int64
    public let backward: [Int64]
    public let forward: [Int64]

    public static let step: Int64 = 100
    public static let minimumDuration: Int64 = 120
    public static let maximumDuration: Int64 = 300 * Int64(Project.timescale)

    public init?(sourceStart: Int64, duration: Int64, anchorOffset: Int64) {
        guard sourceStart >= 0,(Self.minimumDuration...Self.maximumDuration).contains(duration),
              anchorOffset >= 0,anchorOffset < duration else {return nil}
        let (end,overflow)=sourceStart.addingReportingOverflow(duration)
        guard !overflow else {return nil}
        let anchor=sourceStart+anchorOffset
        var left:[Int64]=[],right:[Int64]=[]
        var tick=anchor
        while tick>sourceStart {
            tick -= min(Self.step,tick-sourceStart)
            left.append(tick)
        }
        tick=anchor
        while tick<end-1 {
            tick += min(Self.step,end-1-tick)
            right.append(tick)
        }
        // Anchor plus both directions and the exclusive terminal boundary.
        guard left.count+right.count+2 <= PrivacyMask.maximumSamples else {return nil}
        self.start=sourceStart;self.end=end;self.anchor=anchor
        backward=left;forward=right
    }

    /// The caller may retain the prior region for an equal decoded PTS
    /// only at the terminal endpoint, never for a missing interior sample.
    public func permitsRepeatedFrame(at tick: Int64, backwards: Bool) -> Bool {
        backwards ? backward.last == tick && tick == start : forward.last == tick && tick == end-1
    }
}
