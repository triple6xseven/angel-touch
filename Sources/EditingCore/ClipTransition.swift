import Foundation

/// A picture-only dip at an exact adjacent cut. No overlap, retiming or
/// change to source handles/audio timing. Both clip IDs identify the cut.
public struct ClipTransition: Codable, Equatable, Sendable {
    public var fromClipID: UUID
    public var toClipID: UUID
    public var durationTicks: Int64

    public init(fromClipID: UUID, toClipID: UUID, durationTicks: Int64 = 360) {
        self.fromClipID = fromClipID
        self.toClipID = toClipID
        self.durationTicks = durationTicks
    }
}

public struct DipWindow: Equatable, Sendable {
    public let start: Int64
    public let cut: Int64
    public let end: Int64

    public func opacity(at tick: Double) -> Double {
        guard tick.isFinite, tick >= Double(start), tick <= Double(end) else { return 0 }
        if tick <= Double(cut) { return (tick - Double(start)) / Double(cut - start) }
        return (Double(end) - tick) / Double(end - cut)
    }
}

public extension Project {
    func dipWindow(_ transition: ClipTransition) -> DipWindow? {
        guard transition.fromClipID != transition.toClipID,
              (80...1200).contains(transition.durationTicks), transition.durationTicks.isMultiple(of: 2),
              let a = clips.first(where: { $0.id == transition.fromClipID }),
              let b = clips.first(where: { $0.id == transition.toClipID }),
              a.track == 0, b.track == 0, !a.reversed, !b.reversed,
              let sourceA = assets.first(where: { $0.id == a.assetID }), sourceA.kind != .audio,
              let sourceB = assets.first(where: { $0.id == b.assetID }), sourceB.kind != .audio
        else { return nil }
        let h = transition.durationTicks / 2
        let (cut, overflow) = a.timelineStartTicks.addingReportingOverflow(a.timelineDurationTicks)
        let (end, endOverflow) = cut.addingReportingOverflow(h)
        guard !overflow, !endOverflow, cut == b.timelineStartTicks,
              cut >= h, a.timelineDurationTicks >= h, b.timelineDurationTicks >= h else { return nil }
        return DipWindow(start: cut - h, cut: cut, end: end)
    }

    /// The main timeline is unchanged. At most one transition is active per instant.
    func transitionWindows() throws -> [DipWindow] {
        guard transitions.count <= 128 else { throw TimelineError.invalidTransition }
        var incoming = Set<UUID>()
        var windows: [DipWindow] = []
        for t in transitions {
            guard incoming.insert(t.toClipID).inserted, let w = dipWindow(t)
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
        try validate()
        var candidate = self
        candidate.transitions.removeAll { $0.toClipID == clipID }
        if let durationTicks {
            guard let from = previousPicture(before: clipID) else { throw TimelineError.invalidTransition }
            candidate.transitions.append(.init(fromClipID: from.id, toClipID: clipID, durationTicks: durationTicks))
        }
        try candidate.validate()
        self = candidate
    }

    /// A trim/delete/split can invalidate a previously legal cut. Preserve
    /// unaffected pairs and remove invalid ones deterministically.
    mutating func pruneTransitions() {
        let old = transitions
        var valid: [ClipTransition] = []
        for transition in old {
            guard let w = dipWindow(transition), valid.allSatisfy({ existing in
                guard let e = dipWindow(existing) else { return false }
                return existing.toClipID != transition.toClipID && (e.end <= w.start || w.end <= e.start)
            }) else { continue }
            valid.append(transition)
        }
        transitions = valid
    }
}
