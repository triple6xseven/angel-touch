import Foundation

/// A picture-only transition at an exact adjacent cut. No overlap, retiming or
/// change to source handles/audio timing. Both clip IDs identify the cut.
public struct ClipTransition: Codable, Equatable, Sendable {
    public enum Style:String,Codable,CaseIterable,Sendable {case black,white,softBlur,zoom}
    public var fromClipID: UUID
    public var toClipID: UUID
    public var durationTicks: Int64
    public var style:Style

    public init(fromClipID: UUID, toClipID: UUID, durationTicks: Int64 = 360, style:Style = .black) {
        self.fromClipID = fromClipID
        self.toClipID = toClipID
        self.durationTicks = durationTicks
        self.style = style
    }

    private enum CodingKeys:String,CodingKey {case fromClipID,toClipID,durationTicks,style}
    public init(from decoder:Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        fromClipID=try c.decode(UUID.self,forKey:.fromClipID)
        toClipID=try c.decode(UUID.self,forKey:.toClipID)
        durationTicks=try c.decode(Int64.self,forKey:.durationTicks)
        style=try c.decodeIfPresent(Style.self,forKey:.style) ?? .black
    }
    public func encode(to encoder:Encoder)throws {
        var c=encoder.container(keyedBy:CodingKeys.self)
        try c.encode(fromClipID,forKey:.fromClipID);try c.encode(toClipID,forKey:.toClipID)
        try c.encode(durationTicks,forKey:.durationTicks)
        if style != .black {try c.encode(style,forKey:.style)}
    }
}

public struct DipWindow: Equatable, Sendable {
    public let start: Int64
    public let cut: Int64
    public let end: Int64
    public let style:ClipTransition.Style

    public init(start:Int64,cut:Int64,end:Int64,style:ClipTransition.Style = .black) {
        self.start=start;self.cut=cut;self.end=end;self.style=style
    }

    public func opacity(at tick: Double) -> Double {
        let (left,lo)=cut.subtractingReportingOverflow(start)
        let (right,ro)=end.subtractingReportingOverflow(cut)
        guard !lo,!ro,left>0,right>0,tick.isFinite,tick>=Double(start),tick<=Double(end) else {return 0}
        if tick<=Double(cut) {return min(1,max(0,(tick-Double(start))/Double(left)))}
        return min(1,max(0,(Double(end)-tick)/Double(right)))
    }

    /// Creative transitions use a smooth bounded pulse; legacy black keeps
    /// the exact existing linear native behavior.
    public func amount(at tick:Double)->Double {
        let x=opacity(at:tick)
        return style == .black ? x : x*x*(3-2*x)
    }
}

public extension Project {
    func dipWindow(_ transition: ClipTransition) -> DipWindow? {
        resolvedDipWindow(transition, clip: { id in clips.first { $0.id == id } },
                          asset: { id in assets.first { $0.id == id } })
    }

    private func resolvedDipWindow(_ transition: ClipTransition,
                                   clip: (UUID) -> Clip?, asset: (UUID) -> MediaAsset?) -> DipWindow? {
        guard transition.fromClipID != transition.toClipID,
              (80...1200).contains(transition.durationTicks), transition.durationTicks.isMultiple(of: 2),
              let a = clip(transition.fromClipID),
              let b = clip(transition.toClipID),
              a.track == 0, b.track == 0, !a.reversed, !b.reversed,
              let sourceA = asset(a.assetID), sourceA.kind != .audio,
              let sourceB = asset(b.assetID), sourceB.kind != .audio
        else { return nil }
        let h = transition.durationTicks / 2
        let (cut, overflow) = a.timelineStartTicks.addingReportingOverflow(a.timelineDurationTicks)
        let (end, endOverflow) = cut.addingReportingOverflow(h)
        guard !overflow, !endOverflow, cut == b.timelineStartTicks,
              cut >= h, a.timelineDurationTicks >= h, b.timelineDurationTicks >= h else { return nil }
        return DipWindow(start: cut - h, cut: cut, end: end, style:transition.style)
    }

    // A caller can prune an intermediate graph before validating it. Build
    // first-match indexes rather than trapping on an unexpected duplicate ID.
    private func transitionIndex() -> (clips: [UUID: Int], assets: [UUID: Int]) {
        var neededClips = Set<UUID>()
        for transition in transitions {
            neededClips.insert(transition.fromClipID)
            neededClips.insert(transition.toClipID)
        }
        var neededAssets = Set<UUID>()
        var clipOffsets: [UUID: Int] = [:]
        var assetOffsets: [UUID: Int] = [:]
        // Store only referenced endpoints, not a second index of the whole
        // editorial graph. At most 256 clip offsets in a valid project.
        clipOffsets.reserveCapacity(neededClips.count)
        for (offset, clip) in clips.enumerated() {
            if neededClips.remove(clip.id) != nil {
                clipOffsets[clip.id] = offset
                neededAssets.insert(clip.assetID)
            }
            if neededClips.isEmpty { break }
        }
        assetOffsets.reserveCapacity(neededAssets.count)
        for (offset, asset) in assets.enumerated() {
            if neededAssets.remove(asset.id) != nil {
                assetOffsets[asset.id] = offset
            }
            if neededAssets.isEmpty { break }
        }
        return (clipOffsets, assetOffsets)
    }

    /// The main timeline is unchanged. At most one transition is active per instant.
    func transitionWindows() throws -> [DipWindow] {
        guard transitions.count <= 128 else { throw TimelineError.invalidTransition }
        guard !transitions.isEmpty else { return [] }
        let index = transitionIndex()
        var incoming = Set<UUID>()
        var windows: [DipWindow] = []
        for t in transitions {
            guard incoming.insert(t.toClipID).inserted,
                  let w = resolvedDipWindow(t, clip: { id in index.clips[id].map { clips[$0] } },
                                            asset: { id in index.assets[id].map { assets[$0] } })
            else { throw TimelineError.invalidTransition }
            windows.append(w)
        }
        windows.sort { $0.start < $1.start }
        for (lhs, rhs) in zip(windows, windows.dropFirst()) where lhs.end > rhs.start {
            throw TimelineError.invalidTransition
        }
        return windows
    }

    func previousPicture(before clipID: UUID) -> Clip? {
        guard let clip = clips.first(where: { $0.id == clipID }), clip.track == 0,
              !clip.reversed, assets.first(where: { $0.id == clip.assetID })?.kind != .audio
        else { return nil }
        return clips.first { a in
            guard a.id != clipID, a.track == 0, !a.reversed,
                  let asset = assets.first(where: { $0.id == a.assetID }), asset.kind != .audio else { return false }
            let (end, overflow) = a.timelineStartTicks.addingReportingOverflow(a.timelineDurationTicks)
            return !overflow && end == clip.timelineStartTicks
        }
    }

    /// Change one incoming transition atomically; nil removes it.
    mutating func setDip(into clipID: UUID, durationTicks: Int64?) throws {
        try setTransition(into:clipID,durationTicks:durationTicks,style:.black)
    }

    mutating func setTransition(into clipID:UUID,durationTicks:Int64?,style:ClipTransition.Style) throws {
        try validate()
        var candidate = self
        candidate.transitions.removeAll { $0.toClipID == clipID }
        if let durationTicks {
            guard let from = previousPicture(before: clipID) else { throw TimelineError.invalidTransition }
            candidate.transitions.append(.init(fromClipID: from.id, toClipID: clipID, durationTicks: durationTicks,style:style))
        }
        try candidate.validate()
        self = candidate
    }

    /// Maximum symmetric window at this cut, preserving neighboring
    /// transition windows. No timeline or source adjustment.
    func maximumTransitionDuration(into id:UUID)->Int64? {
        guard let next=clips.first(where:{$0.id==id}),let previous=previousPicture(before:id) else {return nil}
        let cut=next.timelineStartTicks
        var half=min(600,min(previous.timelineDurationTicks,next.timelineDurationTicks))
        for transition in transitions where transition.toClipID != id {
            guard let window=dipWindow(transition) else {return nil}
            if window.end<=cut {half=min(half,cut-window.end)}
            else if window.start>=cut {half=min(half,window.start-cut)}
            else {return nil}
        }
        return half>=40 ? half*2:nil
    }

    /// A trim/delete/split can invalidate a previously legal cut. Preserve
    /// unaffected pairs and remove invalid ones deterministically.
    mutating func pruneTransitions() {
        guard !transitions.isEmpty else { return }
        let index = transitionIndex()
        var valid: [ClipTransition] = []
        var windows: [DipWindow] = []
        var incoming = Set<UUID>()
        for transition in transitions {
            guard !incoming.contains(transition.toClipID),
                  let w = resolvedDipWindow(transition, clip: { id in index.clips[id].map { clips[$0] } },
                                            asset: { id in index.assets[id].map { assets[$0] } }),
                  windows.allSatisfy({ $0.end <= w.start || w.end <= $0.start })
            else { continue }
            valid.append(transition)
            windows.append(w)
            incoming.insert(transition.toClipID)
        }
        transitions = valid
    }
}
