// SPDX-License-Identifier: MIT
import Foundation

/// Scale-invariant lens geometry shared with the renderer; one bounded blur
/// and zero retained source buffers. Width/height are the actual source crop.
public struct LensEffectGeometry: Equatable, Sendable {
    public let vignetteInnerRadius = 0.43
    public let vignetteOuterRadius = 1.15
    public let focusInner = 0.18
    public let focusOuter = 0.41
    public let vignetteOpacity: Double
    public let blurRadius: Double

    public init?(width: Double, height: Double, amount: Double) {
        guard width.isFinite,height.isFinite,width > 0,height > 0,
              amount.isFinite,(0...1).contains(amount) else { return nil }
        vignetteOpacity = 0.82 * amount
        blurRadius = min(32,max(1,min(width,height)*0.065))*amount
    }
}
