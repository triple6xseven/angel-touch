// SPDX-License-Identifier: MIT

/// A nonpersistent source-boundary cursor. Output offset comes exclusively
/// from the edited plan's shared ClipTimeMap, not the pre-edit player clock.
public struct VisionVelocityCursor: Equatable, Sendable {
    public let sourceOffset: Int64
    public let outputOffset: Int64
    public let section: Int
    public let snappedSplit: Int64?

    public init?(draft: VelocityDraft, sourceOffset: Int64) {
        guard let section=draft.section(atSourceOffset:sourceOffset),
              let map=draft.plan.timeMap(sourceStart:0,timelineStart:0),
              let output=map.timelineBoundary(atSourceTick:sourceOffset) else { return nil }
        self.sourceOffset=sourceOffset;outputOffset=output;self.section=section
        snappedSplit=draft.snappedSplit(atSourceOffset:sourceOffset)
    }

    public static func nudged(_ source:Int64,by delta:Int64,duration:Int64)->Int64? {
        guard duration>0,source>=0,source<=duration else { return nil }
        let (next,overflow)=source.addingReportingOverflow(delta)
        return overflow ? (delta>0 ? duration:0) : min(duration,max(0,next))
    }

    public static func offset(fraction:Double,duration:Int64)->Int64? {
        guard fraction.isFinite,duration>0 else { return nil }
        if fraction<=0{return 0}
        if fraction>=1{return duration}
        let value=(fraction*Double(duration)).rounded()
        return Int64(exactly:value).map{min(duration,max(0,$0))} ?? duration
    }
}
