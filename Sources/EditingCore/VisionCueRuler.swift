// SPDX-License-Identifier: MIT
import Foundation

/// Ephemeral identity and edited text of a review row. Never creates or
/// replaces an observed CaptionCue or invents time for corrected words.
public struct VisionCueDraft: Equatable, Sendable {
    public let id:UUID
    public let text:String
    public let start:Int64
    public let duration:Int64
    public init(id:UUID,text:String,start:Int64,duration:Int64) {
        self.id=id; self.text=text;self.start=start;self.duration=duration
    }
}

public struct VisionCueRuler: Equatable, Sendable {
    public struct Span: Equatable, Sendable, Identifiable {
        public let id:UUID
        public let text:String
        public let range:Range<Int64>
        /// Only geometry intersects; an out-of-selection timing remains invalid.
        public let clipped:Bool
    }
    public let range:Range<Int64>
    public let spans:[Span]

    public init?(drafts:[VisionCueDraft],range:Range<Int64>) {
        guard range.lowerBound>=0,!range.isEmpty,drafts.count<=CaptionCue.maximumCountPerAsset else{return nil}
        self.range=range
        var ids=Set<UUID>()
        spans=drafts.compactMap{ draft in
            guard ids.insert(draft.id).inserted,draft.start>=0,draft.duration>0 else{return nil}
            let (end,overflow)=draft.start.addingReportingOverflow(draft.duration)
            guard !overflow else{return nil}
            let left=max(range.lowerBound,draft.start),right=min(range.upperBound,end)
            guard left<right else{return nil}
            return Span(id:draft.id,text:draft.text,range:left..<right,
                        clipped:left != draft.start || right != end)
        }
    }

    /// Adjacent intervals are half-open. Ambiguous overlapping drafts do not
    /// imply a selected word or silently choose the first row.
    public func uniqueRow(at tick:Int64)->UUID? {
        guard range.contains(tick) else{return nil}
        var match:UUID?
        for span in spans where span.range.contains(tick) {
            guard match==nil else{return nil}
            match=span.id
        }
        return match
    }

    public func adjacent(to id:UUID?,forward:Bool)->UUID? {
        guard let id,let index=spans.firstIndex(where:{$0.id==id}) else {
            return forward ? spans.first?.id:spans.last?.id
        }
        let next=index+(forward ? 1 : -1)
        return spans.indices.contains(next) ? spans[next].id:nil
    }

    /// One half-open point geometry for both the drawn band and hit testing.
    /// Work in local offsets before conversion to avoid losing small intervals
    /// at large absolute source ticks. A band unrepresentable in points is absent.
    public func bounds(of span: Span, width: Double) -> Range<Double>? {
        guard width.isFinite, width > 0, span.range.lowerBound >= range.lowerBound,
              span.range.upperBound <= range.upperBound else { return nil }
        let length = Double(range.upperBound - range.lowerBound)
        let lower = Double(span.range.lowerBound - range.lowerBound) / length * width
        let upper = Double(span.range.upperBound - range.lowerBound) / length * width
        guard lower < upper else { return nil }
        return lower..<upper
    }

    public func hit(position: Double, width: Double) -> UUID? {
        guard position.isFinite, width.isFinite, width > 0, position >= 0, position < width else { return nil }
        var match: UUID?
        for span in spans {
            guard let bounds = bounds(of: span, width: width), bounds.contains(position) else { continue }
            guard match == nil else { return nil }
            match = span.id
        }
        return match
    }

    public func hit(fraction: Double) -> UUID? { hit(position: fraction, width: 1) }
}
