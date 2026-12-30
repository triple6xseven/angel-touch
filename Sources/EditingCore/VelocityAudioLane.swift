/// Bounded native-track routing, not persisted project state. Variable-rate
/// spans must not transition directly from a scaled portion to a unity
/// portion on the same AVFoundation track: two real encodes lost that tail.
/// Keep unity pieces independent and alternate scaled pieces so adjacent
/// different-rate spans never share a native track. A separate gain-routing
/// dimension remains the caller's responsibility. Constant-rate clips
/// also require their own stable slots: the 2×, 4× and 0.25× portions of
/// a single logical soundtrack must not share a mixed-rate native track.
public enum VelocityAudioLane: Int, CaseIterable, Hashable, Sendable {
    case ordinary, variableUnity, variableScaledEven, variableScaledOdd
    case constantQuarter, constantHalf, constantDouble, constantQuadruple

    public static func route(piece: VelocityPiece?, index: Int, speed: PlaybackSpeed? = nil) -> Self {
        guard let piece else {
            switch speed {
            case .quarter: return .constantQuarter
            case .half: return .constantHalf
            case .double: return .constantDouble
            case .quadruple: return .constantQuadruple
            case nil: return .ordinary
            }
        }
        if piece.sourceTicks == piece.timelineTicks { return .variableUnity }
        return index.isMultiple(of: 2) ? .variableScaledEven : .variableScaledOdd
    }
}
