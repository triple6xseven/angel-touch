// SPDX-License-Identifier: MIT
import Foundation

/// A UI preference, entirely independent of Project encoding, edit history
/// and renderer settings. An absent/unknown value preserves the installed UI.
public enum VisionInterfaceMode: String, CaseIterable, Sendable {
    case og, vision
    public static let storageKey = "angel.interface.layout.v1"
    public static func read(_ stored: String?) -> Self {
        stored.flatMap(Self.init(rawValue:)) ?? .og
    }
}

public enum VisionSurface: String, CaseIterable, Sendable {
    case edit, library, director, captions, color, velocity

    public var order: [VisionRegion] {
        switch self {
        case .edit: [.header, .preview, .inspector, .timeline, .commands]
        case .library: [.header, .secondary, .inspector, .preview, .timeline, .commands]
        case .director: [.header, .preview, .secondary, .inspector, .timeline, .commands]
        case .captions: [.header, .preview, .timeline, .inspector, .commands, .secondary]
        case .color: [.header, .preview, .secondary, .timeline, .inspector, .commands]
        case .velocity: [.header, .preview, .secondary, .inspector, .timeline, .commands]
        }
    }
}

public enum VisionRegion: String, Hashable, Sendable {
    case header, preview, secondary, inspector, timeline, commands
}

public struct VisionRegionRect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func intersects(_ other: Self) -> Bool {
        x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY
    }
}

/// Pure safe-area geometry shared by Vision's shell and portable tests.
/// Compact/AX layouts keep the same slots in a vertical scrolling flow
/// instead of shrinking touch controls below 44 points.
public struct VisionWorkspaceLayout: Equatable, Sendable {
    public static let minimumTouchHeight = 44.0
    public static let gap = 6.0
    public enum Flow: Equatable, Sendable { case wide, stacked }
    public let surface: VisionSurface
    public let flow: Flow
    public let regions: [VisionRegion: VisionRegionRect]
    public var order: [VisionRegion] { surface.order }

    public static func make(surface: VisionSurface, width: Double, height: Double,
                            accessibility: Bool) -> Self {
        func stacked() -> Self {
            .init(surface: surface, flow: .stacked, regions: [:])
        }
        guard width.isFinite, height.isFinite, width >= 700, height >= 350,
              width > height, !accessibility, surface != .library, surface != .captions else {
            return stacked()
        }
        let g = gap, bar = minimumTouchHeight
        let full = width - 2*g
        let inside = height - 2*g
        let bodyY = g + bar + g
        let bodyHeight = inside - 2*bar - 2*g
        guard bodyHeight >= 230 else { return stacked() }
        var frames: [VisionRegion: VisionRegionRect] = [:]
        func put(_ role: VisionRegion, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            frames[role] = .init(x: x, y: y, width: w, height: h)
        }
        put(.header, g, g, full, bar)
        put(.commands, g, height-g-bar, full, bar)
        switch surface {
        case .edit, .velocity:
            let timelineHeight = max(94, floor(bodyHeight * 0.39))
            let upper = bodyHeight - timelineHeight - g
            let preview = floor((full-g) * (surface == .edit ? 0.60 : 0.43))
            put(.preview, g, bodyY, preview, upper)
            let remainder = full-preview-g
            if surface == .edit {
                put(.inspector, g+preview+g, bodyY, remainder, upper)
            } else {
                let chart = floor((remainder-g)*0.70)
                put(.secondary, g+preview+g, bodyY, chart, upper)
                put(.inspector, g+preview+g+chart+g, bodyY, remainder-chart-g, upper)
            }
            put(.timeline, g, bodyY+upper+g, full, timelineHeight)
        case .director:
            let left = floor((full-g)*0.70), right = full-left-g
            let strip = max(72, floor(bodyHeight*0.25)), upper = bodyHeight-strip-g
            let original = floor((left-g)*0.65)
            put(.preview, g, bodyY, original, upper)
            put(.secondary, g+original+g, bodyY, left-original-g, upper)
            put(.inspector, g+left+g, bodyY, right, bodyHeight)
            put(.timeline, g, bodyY+upper+g, left, strip)
        case .color:
            let left = floor((full-g)*0.61), right = full-left-g
            let looks = max(56, floor(bodyHeight*0.20))
            let curves = max(58, floor(bodyHeight*0.24))
            let preview = bodyHeight-looks-curves-2*g
            put(.preview, g, bodyY, left, preview)
            put(.secondary, g, bodyY+preview+g, left, looks)
            put(.timeline, g, bodyY+preview+g+looks+g, left, curves)
            put(.inspector, g+left+g, bodyY, right, bodyHeight)
        case .library, .captions:
            return stacked()
        }
        // The Velocity inspector carries two adjacent 44pt controls,
        // spacing and padding; generic 44pt pane admission is insufficient.
        if surface == .velocity,(frames[.inspector]?.width ?? 0)<112 { return stacked() }
        // Never allow a tiny/fractional pane or overflow into the safe area.
        guard Set(frames.keys) == Set(surface.order),
              frames.values.allSatisfy({ $0.width >= minimumTouchHeight &&
                  $0.height >= minimumTouchHeight && $0.x >= 0 && $0.y >= 0 &&
                  $0.maxX <= width && $0.maxY <= height }) else { return stacked() }
        return .init(surface: surface, flow: .wide, regions: frames)
    }
}
