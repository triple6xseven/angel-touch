/// A single in-app floating panel. Stored values represent fractions of the
/// available travel and container size, not screen coordinates. A temporary
/// narrow window clamps display geometry without changing the saved layout.
public struct FloatingInspectorLayout: Equatable, Sendable {
    public static let minimumWidth = 240.0
    public static let minimumHeight = 156.0
    public static let margin = 6.0
    public static let snapDistance = 18.0
    public let containerWidth: Double
    public let containerHeight: Double
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init?(containerWidth: Double, containerHeight: Double,
                 horizontal: Double, vertical: Double,
                 widthFraction: Double, heightFraction: Double) {
        guard containerWidth.isFinite, containerHeight.isFinite,
              containerWidth >= Self.minimumWidth + 2 * Self.margin,
              containerHeight >= Self.minimumHeight + 2 * Self.margin else { return nil }
        // Keep at least a useful strip of timeline or preview outside the panel.
        let maxWidth = min(containerWidth - 2 * Self.margin,
                           max(Self.minimumWidth, containerWidth * 0.62))
        let maxHeight = min(containerHeight - 2 * Self.margin,
                            max(Self.minimumHeight, containerHeight * 0.86))
        let w = min(maxWidth, max(Self.minimumWidth, containerWidth * Self.unit(widthFraction, fallback: 0.46)))
        let h = min(maxHeight, max(Self.minimumHeight, containerHeight * Self.unit(heightFraction, fallback: 0.82)))
        self.init(containerWidth: containerWidth, containerHeight: containerHeight,
                  x: Self.margin + (containerWidth - 2 * Self.margin - w) * Self.unit(horizontal, fallback: 1),
                  y: Self.margin + (containerHeight - 2 * Self.margin - h) * Self.unit(vertical, fallback: 0),
                  width: w, height: h)
    }

    private init(containerWidth: Double, containerHeight: Double, x: Double, y: Double,
                 width: Double, height: Double) {
        self.containerWidth = containerWidth; self.containerHeight = containerHeight
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    private static func unit(_ value: Double, fallback: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : fallback
    }
    private var right: Double { containerWidth - Self.margin - width }
    private var bottom: Double { containerHeight - Self.margin - height }
    public var horizontal: Double {
        right > Self.margin ? Self.unit((x - Self.margin) / (right - Self.margin), fallback: 1) : 1
    }
    public var vertical: Double {
        bottom > Self.margin ? Self.unit((y - Self.margin) / (bottom - Self.margin), fallback: 0) : 0
    }
    public var widthFraction: Double { width / containerWidth }
    public var heightFraction: Double { height / containerHeight }

    public func moved(dx: Double, dy: Double, snap: Bool = false) -> Self {
        guard dx.isFinite, dy.isFinite else { return self }
        var nx = min(right, max(Self.margin, x + dx))
        var ny = min(bottom, max(Self.margin, y + dy))
        if snap {
            if nx - Self.margin <= Self.snapDistance { nx = Self.margin }
            else if right - nx <= Self.snapDistance { nx = right }
            if ny - Self.margin <= Self.snapDistance { ny = Self.margin }
            else if bottom - ny <= Self.snapDistance { ny = bottom }
        }
        return Self(containerWidth: containerWidth, containerHeight: containerHeight,
                    x: nx, y: ny, width: width, height: height)
    }

    /// Resize from the bottom-right handle, keeping the top-left fixed. Never
    /// let the drag push the window outside the safe workspace.
    public func resized(dx: Double, dy: Double) -> Self {
        guard dx.isFinite, dy.isFinite else { return self }
        let maxWidth = min(containerWidth - Self.margin - x,
                           max(Self.minimumWidth, containerWidth * 0.62))
        let maxHeight = min(containerHeight - Self.margin - y,
                            max(Self.minimumHeight, containerHeight * 0.86))
        return Self(containerWidth: containerWidth, containerHeight: containerHeight,
                    x: x, y: y,
                    width: min(maxWidth, max(Self.minimumWidth, width + dx)),
                    height: min(maxHeight, max(Self.minimumHeight, height + dy)))
    }
}

/// Persistence policy independent of SwiftUI gestures or media. A resize of a
/// temporarily clamped panel must not replace an untouched saved dimension.
public struct FloatingInspectorPlacement: Equatable, Sendable {
    public let horizontal: Double
    public let vertical: Double
    public let widthFraction: Double
    public let heightFraction: Double

    public init(horizontal: Double, vertical: Double, widthFraction: Double, heightFraction: Double) {
        self.horizontal = horizontal; self.vertical = vertical
        self.widthFraction = widthFraction; self.heightFraction = heightFraction
    }

    /// Reject mismatched coordinate spaces, e.g. a gesture ending after
    /// rotation or a status bar changing the available workspace.
    public func committing(from old: FloatingInspectorLayout, to new: FloatingInspectorLayout) -> Self {
        guard old.containerWidth == new.containerWidth, old.containerHeight == new.containerHeight else { return self }
        let widthChanged = abs(new.width - old.width) >= 0.5
        let heightChanged = abs(new.height - old.height) >= 0.5
        let xChanged = widthChanged || abs(new.x - old.x) >= 0.5
        let yChanged = heightChanged || abs(new.y - old.y) >= 0.5
        return Self(horizontal: xChanged ? new.horizontal : horizontal,
                    vertical: yChanged ? new.vertical : vertical,
                    widthFraction: widthChanged ? new.widthFraction : widthFraction,
                    heightFraction: heightChanged ? new.heightFraction : heightFraction)
    }
}

/// Temporary window presentation never overwrites the user's restored frame.
public enum FloatingWindowMode: Equatable, Sendable {
    case normal, minimized, maximized

    public var toggledMinimize: Self { self == .minimized ? .normal : .minimized }
    public var toggledMaximize: Self { self == .maximized ? .normal : .maximized }
}

/// A single drag resolution drives both the live docking outline and release.
/// Outer-edge snapping is applied only when the inspector divider did not win.
public struct FloatingInspectorMove: Equatable, Sendable {
    public let preview: FloatingInspectorLayout
    public let resting: FloatingInspectorLayout
    public let docks: Bool
}

public extension FloatingInspectorLayout {
    func resolveMove(dx: Double, dy: Double, magnet: Bool, mode: FloatingWindowMode,
                     divider: Double?, inspectorOnRight: Bool) -> FloatingInspectorMove {
        guard dx.isFinite, dy.isFinite, mode != .maximized else {
            return FloatingInspectorMove(preview:self,resting:self,docks:false)
        }
        let preview = moved(dx:dx,dy:dy)
        let docks = preview.shouldDock(magnet:magnet,mode:mode,horizontalDrag:dx,
                                       divider:divider,inspectorOnRight:inspectorOnRight)
        return FloatingInspectorMove(preview:preview,
            resting:docks ? preview : moved(dx:dx,dy:dy,snap:magnet),
            docks:docks)
    }

    /// A window joins its neighboring inspector only if its edge actually
    /// reaches the panel boundary. Free movement and other edges remain legal.
    func shouldDock(magnet: Bool, mode: FloatingWindowMode, horizontalDrag: Double,
                    divider: Double?, inspectorOnRight: Bool) -> Bool {
        guard magnet, mode == .normal, horizontalDrag.isFinite,
              abs(horizontalDrag) >= Self.snapDistance, let divider else { return false }
        return meetsInspectorDivider(divider, inspectorOnRight: inspectorOnRight)
    }

    func meetsInspectorDivider(_ divider: Double, inspectorOnRight: Bool) -> Bool {
        guard divider.isFinite, divider >= 0, divider <= containerWidth else { return false }
        let edge = inspectorOnRight ? x : x + width
        return abs(edge - divider) <= Self.snapDistance
    }
}
