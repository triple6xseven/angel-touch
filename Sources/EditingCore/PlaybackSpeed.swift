// SPDX-License-Identifier: MIT
import Foundation

/// Exactly representable, forward-only constant rates on the 600 Hz project
/// clock. Store the intent, not a rounded floating-point multiplier.
public enum PlaybackSpeed: Int, Codable, CaseIterable, Hashable, Sendable {
    case quarter = 25, half = 50, double = 200, quadruple = 400

    public var sourceUnits: Int32 {
        switch self { case .quarter, .half: return 1; case .double: return 2; case .quadruple: return 4 }
    }
    public var timelineUnits: Int32 {
        switch self { case .quarter: return 4; case .half: return 2; case .double, .quadruple: return 1 }
    }
    public var label: String {
        switch self { case .quarter: return "0.25×"; case .half: return "0.5×"; case .double: return "2×"; case .quadruple: return "4×" }
    }
    public func duration(forSourceTicks ticks: Int64) -> Int64? {
        let divisor = Int64(sourceUnits)
        guard ticks > 0, ticks.isMultiple(of: divisor) else { return nil }
        let (target, overflow) = (ticks / divisor).multipliedReportingOverflow(by: Int64(timelineUnits))
        return !overflow && target > 0 ? target : nil
    }
    public func alignsSourceOffset(_ ticks: Int64) -> Bool { ticks.isMultiple(of: Int64(sourceUnits)) }
    public func alignsTimelineOffset(_ ticks: Int64) -> Bool { ticks.isMultiple(of: Int64(timelineUnits)) }
}

public enum PlaybackSpeedError: LocalizedError, Equatable, Sendable {
    case unsupportedClip, unalignedBoundary
    public var errorDescription: String? {
        switch self {
        case .unsupportedClip: return "Speed is available for forward video and audio, not photos or reverse clips."
        case .unalignedBoundary: return "This cut does not align with the speed grid. Move the cut by a few timeline ticks or choose 1× first."
        }
    }
}
