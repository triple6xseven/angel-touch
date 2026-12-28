/// Bounded native-track routing, not persisted project state. Variable-rate
/// spans must not transition directly from a scaled portion to a unity
/// portion on the same AVFoundation track: two real encodes lost that tail.
/// Keep unity pieces independent and alternate scaled pieces so adjacent
/// different-rate spans never share a native track. A separate gain-routing
/// dimension remains the caller's responsibility.
public enum VelocityAudioLane: Int, CaseIterable, Hashable, Sendable {
    case ordinary, variableUnity, variableScaledEven, variableScaledOdd

    public static func route(piece: VelocityPiece?, index: Int) -> Self {
        guard let piece else { return .ordinary }
        if piece.sourceTicks == piece.timelineTicks { return .variableUnity }
        return index.isMultiple(of: 2) ? .variableScaledEven : .variableScaledOdd
    }
}
