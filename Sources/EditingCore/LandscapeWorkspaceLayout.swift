/// Width-only workspace geometry; no dependency on UIKit, SwiftUI, media or
/// project state. The divider has its own hit target and both panels stay legal.
public struct LandscapeWorkspaceLayout: Equatable, Sendable {
    public static let dividerWidth: Double = 44
    public static let minimumPanelWidth: Double = 228

    public let usableWidth: Double
    public let previewWidth: Double
    public let inspectorWidth: Double

    public init?(containerWidth: Double, previewFraction: Double) {
        guard containerWidth.isFinite, containerWidth >= Self.dividerWidth + 2 * Self.minimumPanelWidth else {
            return nil
        }
        let usable = containerWidth - Self.dividerWidth
        let fraction = previewFraction.isFinite ? previewFraction : 0.5
        let preview = min(usable - Self.minimumPanelWidth, max(Self.minimumPanelWidth, usable * fraction))
        self.usableWidth = usable
        self.previewWidth = preview
        self.inspectorWidth = usable - preview
    }

    public var previewFraction: Double { previewWidth / usableWidth }

    public func resized(translation: Double) -> Self {
        guard translation.isFinite else { return self }
        let next = min(usableWidth - Self.minimumPanelWidth,
                       max(Self.minimumPanelWidth, previewWidth + translation))
        return Self(containerWidth: usableWidth + Self.dividerWidth,
                    previewFraction: next / usableWidth) ?? self
    }
}
