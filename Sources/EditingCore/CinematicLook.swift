// SPDX-License-Identifier: MIT

/// Original, editable SDR recipes: same controls for photos and timeline
/// clips; no proprietary LUTs, baked frames, or project schema changes.
public enum CinematicLook: String, CaseIterable, Identifiable, Sendable {
    case pineMist = "Pine Mist", silverRain = "Silver Rain"
    case blueHour = "Blue Hour", amberDusk = "Amber Dusk"
    case moonshade = "Moonshade", cedarHaze = "Cedar Haze"

    public var id: Self { self }

    public var grade: ClipColorGrade {
        let p: (Int, Int, Int, Int)
        switch self {
        case .pineMist: p = (0, 86, 69, -23)
        case .silverRain: p = (1, 91, 36, -9)
        case .blueHour: p = (-2, 106, 76, -40)
        case .amberDusk: p = (0, 109, 91, 34)
        case .moonshade: p = (-3, 110, 51, -28)
        case .cedarHaze: p = (1, 79, 80, 13)
        }
        // Parameters above are static and regression-tested against the
        // existing validated grade contract.
        return ClipColorGrade(exposureQuarterStops: p.0, contrastPercent: p.1,
                              saturationPercent: p.2, warmthPercent: p.3) ?? .neutral
    }
}
