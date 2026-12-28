import Foundation
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import EditingCore

enum PrivacyFilter {
    enum Issue: LocalizedError {
        case render
        var errorDescription: String? { "The privacy mask could not be rendered. No unmasked output was produced." }
    }

    /// The region is top-left raw-source normalized pixels; Core Image's
    /// source coordinate origin is bottom-left. Round outward to cover every
    /// selected source pixel. An invalid effect is an error, never a bypass.
    static func apply(_ image: CIImage, region: UnitRegion, style: PrivacyMask.Style) throws -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { throw Issue.render }
        let selected = CGRect(x: extent.minX + CGFloat(region.x) * extent.width,
                              y: extent.minY + CGFloat(1 - region.y - region.height) * extent.height,
                              width: CGFloat(region.width) * extent.width,
                              height: CGFloat(region.height) * extent.height).integral.intersection(extent)
        guard !selected.isEmpty, !selected.isNull else { throw Issue.render }
        let effect: CIImage
        switch style {
        case .cover:
            effect = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        case .blur:
            guard let filter = CIFilter(name: "CIGaussianBlur") else { throw Issue.render }
            // Blur the selected region only; don't borrow a face's
            // surrounding pixels from outside the chosen rectangle.
            filter.setValue(image.cropped(to: selected).clampedToExtent(), forKey: kCIInputImageKey)
            filter.setValue(max(8, min(160, min(selected.width, selected.height) * 0.3)), forKey: kCIInputRadiusKey)
            guard let value = filter.outputImage else { throw Issue.render }
            effect = value.cropped(to: extent)
        case .pixelate:
            guard let filter = CIFilter(name: "CIPixellate") else { throw Issue.render }
            filter.setValue(image.cropped(to: selected).clampedToExtent(), forKey: kCIInputImageKey)
            filter.setValue(max(6, min(selected.width, selected.height) / 5), forKey: kCIInputScaleKey)
            filter.setValue(CIVector(x: selected.midX, y: selected.midY), forKey: kCIInputCenterKey)
            guard let value = filter.outputImage else { throw Issue.render }
            effect = value.cropped(to: extent)
        }
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: selected)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: extent)
        let mask = white.composited(over: black)
        guard let blend = CIFilter(name: "CIBlendWithMask") else { throw Issue.render }
        blend.setValue(effect, forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)
        guard let result = blend.outputImage else { throw Issue.render }
        return result.cropped(to: extent)
    }
}
