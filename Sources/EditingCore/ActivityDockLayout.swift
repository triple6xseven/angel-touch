// SPDX-License-Identifier: MIT
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A window-local dock. Store the anchor and mode across resizes and derive
/// the frame from the current safe content size, whose origin is (0, 0).
public struct ActivityDockLayout: Equatable, Sendable {
    public enum Anchor: String, CaseIterable, Sendable {
        case topLeft, topRight, middleLeft, middleRight, bottomLeft, bottomRight

        fileprivate var column: Int {
            switch self {
            case .topLeft, .middleLeft, .bottomLeft: 0
            case .topRight, .middleRight, .bottomRight: 1
            }
        }

        fileprivate var row: Int {
            switch self {
            case .topLeft, .topRight: 0
            case .middleLeft, .middleRight: 1
            case .bottomLeft, .bottomRight: 2
            }
        }
    }

    public enum Mode: String, Sendable { case tab, mini, panel }

    public let frame: CGRect
    public let anchor: Anchor
    public let mode: Mode

    /// The range of valid origins for this presentation.
    private let travel: CGRect

    /// A mini dock has room for text at 220 pt or wider. Accessibility sizes
    /// use its icon variant and reserve the full text for the expanded panel.
    public init(container: CGSize, anchor: Anchor, mode: Mode, accessibility: Bool) {
        let width = container.width.isFinite ? max(0, container.width) : 0
        let height = container.height.isFinite ? max(0, container.height) : 0
        let preferred: CGSize
        let minimum: CGSize
        switch mode {
        case .tab:
            preferred = CGSize(width: 46, height: 46)
            minimum = preferred
        case .mini:
            let textFits = !accessibility && width >= 236
            preferred = CGSize(width: textFits ? 274 : 50, height: 50)
            minimum = CGSize(width: textFits ? 220 : 50, height: 50)
        case .panel:
            preferred = CGSize(width: 370, height: accessibility ? 520 : 420)
            minimum = CGSize(width: 220, height: 88)
        }
        // Give up the gutter before shrinking touch targets in a short window.
        let x = min(8, max(0, (width - minimum.width) / 2))
        let y = min(8, max(0, (height - minimum.height) / 2))
        let w = min(preferred.width, width - 2 * x)
        let h = min(preferred.height, height - 2 * y)
        let dx = width - 2 * x - w
        let dy = height - 2 * y - h
        self.anchor = anchor
        self.mode = mode
        travel = CGRect(x: x, y: y, width: dx, height: dy)
        frame = CGRect(x: x + CGFloat(anchor.column) * dx,
                       y: y + CGFloat(anchor.row) / 2 * dy, width: w, height: h)
    }

    /// Pass the total translation since the drag began in container coordinates.
    public func dragged(by translation: CGSize) -> CGRect {
        guard translation.width.isFinite, translation.height.isFinite else { return frame }
        let x = min(travel.maxX, max(travel.minX, frame.minX + translation.width))
        let y = min(travel.maxY, max(travel.minY, frame.minY + translation.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
    }

    /// Snap the translated center to the nearest edge and row. With little or
    /// no travel, a deliberate gesture can still choose the next compact anchor.
    public func snapped(after translation: CGSize) -> Anchor {
        guard translation.width.isFinite, translation.height.isFinite else { return anchor }
        func slot(_ start: Int, by delta: CGFloat, spacing: CGFloat, last: Int) -> Int {
            let position = CGFloat(start) + delta / max(64, spacing)
            return Int(min(CGFloat(last), max(0, position)).rounded())
        }
        let column = slot(anchor.column, by: translation.width, spacing: travel.width, last: 1)
        let row = slot(anchor.row, by: translation.height, spacing: travel.height / 2, last: 2)
        switch row {
        case 0: return column == 0 ? .topLeft : .topRight
        case 1: return column == 0 ? .middleLeft : .middleRight
        default: return column == 0 ? .bottomLeft : .bottomRight
        }
    }
}
