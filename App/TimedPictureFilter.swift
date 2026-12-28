import Foundation
import CoreImage
import CoreGraphics
import EditingCore

/// Same CI graph in native playback and all existing MP4 export paths.
/// Crop before effect, bound output to the chosen source: hidden margins and
/// black letterbox cannot bleed into a glow. No separate texture or frame cache.
enum TimedPictureFilter {
    static func apply(_ image: CIImage, effect: TimedPictureEffect, amount: Double) throws -> CIImage {
        guard amount.isFinite, (0...1).contains(amount), !image.extent.isEmpty,
              !image.extent.isNull, !image.extent.isInfinite else { throw Issue.invalidEffect }
        guard amount > 0 else { return image }
        switch effect.style {
        case .cinematicGlow:
            guard let bloom = CIFilter(name: "CIBloom") else { throw Issue.invalidEffect }
            let radius = min(64.0, max(2.0, Double(min(image.extent.width, image.extent.height)) * 0.035))
            bloom.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
            bloom.setValue(radius, forKey: kCIInputRadiusKey)
            bloom.setValue(amount * 0.8, forKey: kCIInputIntensityKey)
            guard let result = bloom.outputImage?.cropped(to: image.extent), result.extent == image.extent
            else { throw Issue.invalidEffect }
            return result
        }
    }
    enum Issue: LocalizedError {
        case invalidEffect
        var errorDescription: String? { "The native picture effect could not render." }
    }
}
