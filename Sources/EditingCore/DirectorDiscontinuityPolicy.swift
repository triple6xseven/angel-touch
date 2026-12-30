// SPDX-License-Identifier: MIT
import Foundation

/// Distinguish an observed broad visual jump from an isolated discontinuity.
/// Neighbors are real measured activity, not assumed zero at a source edge,
/// decoder gap or ambiguous earlier jump. No timestamp is generated here.
public enum DirectorDiscontinuityPolicy {
    public enum Disposition: Equatable, Sendable {
        case motion(Double)
        case unknown
        case bracketedDiscontinuity

        public var motion: Double? {
            if case .motion(let value)=self {return value}
            return nil
        }
    }

    /// Preserves the existing motion treatment of isolated broad jumps;
    /// the Director may publish a bracket only if both adjoining activity
    /// intervals were measured and are below the existing quiet threshold.
    public static func classify(activity: Double?, broadJump: Bool,
                                earlierActivity: Double?, followingActivity: Double?) -> Disposition {
        func valid(_ value:Double?) -> Double? {
            guard let value,value.isFinite,(0...1).contains(value) else{return nil}
            return value
        }
        guard let activity=valid(activity) else{return .unknown}
        guard broadJump else{return .motion(activity)}
        let earlier=valid(earlierActivity),following=valid(followingActivity)
        if earlier.map({$0>=0.10}) == true || following.map({$0>=0.10}) == true {return .motion(activity)}
        if earlier != nil && following != nil {return .bracketedDiscontinuity}
        return .unknown
    }
}
