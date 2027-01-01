import Foundation
import CoreImage
import CoreGraphics
import EditingCore

/// Same CI graph in native playback and all existing MP4 export paths.
/// Crop before effect, bound output to the chosen source: hidden margins and
/// black letterbox cannot bleed into a glow. No separate texture or frame cache.
enum TimedPictureFilter {
    static func apply(_ image: CIImage, effect: TimedPictureEffect, sample: TimedPictureEffect.Sample,
                      shutter: TimedPictureEffect.CameraShutter? = nil) throws -> CIImage {
        let amount = sample.amount
        guard amount.isFinite, (0...1).contains(amount), !image.extent.isEmpty,
              !image.extent.isNull, !image.extent.isInfinite else { throw Issue.invalidEffect }
        guard amount > 0 else { return image }
        switch effect.style {
        case .cinematicGlow:
            return try highlightBloom(image, amount: amount)
        case .rgbSplit:
            return try splitRGB(image, amount: amount)
        case .cameraShake:
            guard let pose = TimedPictureEffect.shakePose(seconds: sample.sourceSeconds, amount: amount), pose.coversCrop
            else { throw Issue.invalidEffect }
            return try transformCamera(image, pose: pose)
        case .filmGrain:
            return try filmGrain(image, amount: amount, seconds: sample.sourceSeconds)
        case .lensVignette:
            return try lensVignette(image, amount: amount)
        case .tiltShift:
            return try tiltShift(image, amount: amount)
        case .cameraMotionBlur:
            guard let shutter else { throw Issue.invalidEffect }
            let center = try transformCamera(image, pose: shutter.center)
            guard !shutter.isStatic else { return center }
            // Three samples of the *same* already-redacted cropped frame,
            // not an estimated scene motion vector. Two 50/50 dissolves
            // implement normalized 1/4 + 1/2 + 1/4 linear SDR weights.
            let left = try transformCamera(image, pose: shutter.left)
            let right = try transformCamera(image, pose: shutter.right)
            func half(_ a: CIImage, _ b: CIImage) throws -> CIImage {
                guard let filter = CIFilter(name: "CIDissolveTransition") else { throw Issue.invalidEffect }
                filter.setValue(a, forKey: kCIInputImageKey)
                filter.setValue(b, forKey: "inputTargetImage")
                filter.setValue(0.5, forKey: "inputTime")
                guard let output = filter.outputImage?.cropped(to: image.extent) else { throw Issue.invalidEffect }
                return output
            }
            return try half(center, half(left, right))
        }
    }

    /// Elliptical normalized lens falloff, not a full-screen overlay. The
    /// neutral center and crop-relative shape survive portrait/landscape.
    private static func lensVignette(_ image: CIImage, amount: Double) throws -> CIImage {
        let bounds = image.extent
        guard let setup = LensEffectGeometry(width: Double(bounds.width), height: Double(bounds.height), amount: amount),
              let radial = CIFilter(name: "CIRadialGradient") else { throw Issue.invalidEffect }
        radial.setValue(CIVector(x: 0,y: 0), forKey: "inputCenter")
        radial.setValue(setup.vignetteInnerRadius, forKey: "inputRadius0")
        radial.setValue(setup.vignetteOuterRadius, forKey: "inputRadius1")
        radial.setValue(CIColor(red:0,green:0,blue:0,alpha:0), forKey:"inputColor0")
        radial.setValue(CIColor(red:0,green:0,blue:0,alpha:CGFloat(setup.vignetteOpacity)), forKey:"inputColor1")
        guard let gradient = radial.outputImage else { throw Issue.invalidEffect }
        let transform = CGAffineTransform(a:bounds.width/2,b:0,c:0,d:bounds.height/2,tx:bounds.midX,ty:bounds.midY)
        let result = gradient.transformed(by:transform).cropped(to:bounds).composited(over:image).cropped(to:bounds)
        guard result.extent == bounds else { throw Issue.invalidEffect }
        return result
    }

    /// Artistic split-focus gradient, one bounded blur and a mask. No
    /// depth inference, no whole-frame smoothing, no read outside crop.
    private static func tiltShift(_ image: CIImage, amount: Double) throws -> CIImage {
        let bounds = image.extent
        guard let setup = LensEffectGeometry(width: Double(bounds.width), height: Double(bounds.height), amount: amount),
              let blur = CIFilter(name:"CIGaussianBlur"),
              let maximum = CIFilter(name:"CIMaximumCompositing"),
              let blend = CIFilter(name:"CIBlendWithMask") else { throw Issue.invalidEffect }
        func gradient(sign: CGFloat) throws -> CIImage {
            guard let filter = CIFilter(name:"CILinearGradient") else { throw Issue.invalidEffect }
            filter.setValue(CIVector(x:bounds.midX,y:bounds.midY+sign*CGFloat(setup.focusInner)*bounds.height),forKey:"inputPoint0")
            filter.setValue(CIVector(x:bounds.midX,y:bounds.midY+sign*CGFloat(setup.focusOuter)*bounds.height),forKey:"inputPoint1")
            filter.setValue(CIColor(red:0,green:0,blue:0,alpha:1),forKey:"inputColor0")
            filter.setValue(CIColor(red:1,green:1,blue:1,alpha:1),forKey:"inputColor1")
            guard let output = filter.outputImage?.cropped(to:bounds) else { throw Issue.invalidEffect }
            return output
        }
        maximum.setValue(try gradient(sign:1),forKey:kCIInputImageKey)
        maximum.setValue(try gradient(sign:-1),forKey:kCIInputBackgroundImageKey)
        blur.setValue(image.clampedToExtent(),forKey:kCIInputImageKey)
        blur.setValue(setup.blurRadius,forKey:kCIInputRadiusKey)
        guard let mask = maximum.outputImage?.cropped(to:bounds),
              let softened = blur.outputImage?.cropped(to:bounds) else { throw Issue.invalidEffect }
        blend.setValue(softened,forKey:kCIInputImageKey)
        blend.setValue(image,forKey:kCIInputBackgroundImageKey)
        blend.setValue(mask,forKey:kCIInputMaskImageKey)
        guard let result = blend.outputImage?.cropped(to:bounds), result.extent == bounds else { throw Issue.invalidEffect }
        return result
    }

    /// Tiny immutable linear-SDR texture, no media buffers retained between
    /// frames. Core Image lazily tiles/adjusts the noise inside the *already
    /// redacted* cropped source. Soft light is neutral at linear gray 0.5,
    /// leaves black/white endpoints fixed and avoids additive clipping.
    private static let grainTile: CIImage? = {
        guard let space = CGColorSpace(name: CGColorSpace.linearSRGB) else { return nil }
        let side = TimedPictureEffect.grainTileSide
        return CIImage(bitmapData: TimedPictureEffect.grainTileRGBA(), bytesPerRow: side * 4,
                       size: CGSize(width: CGFloat(side), height: CGFloat(side)), format: .RGBA8, colorSpace: space)
    }()

    private static func filmGrain(_ image: CIImage, amount: Double, seconds: Double) throws -> CIImage {
        let bounds = image.extent
        guard let texture = grainTile,
              let phase = TimedPictureEffect.grainPhase(seconds: seconds, shortEdge: Double(min(bounds.width, bounds.height))),
              let tile = CIFilter(name: "CIAffineTile"),
              let strength = CIFilter(name: "CIColorMatrix"),
              let blend = CIFilter(name: "CISoftLightBlendMode") else { throw Issue.invalidEffect }
        tile.setValue(texture, forKey: kCIInputImageKey)
        guard let tiled = tile.outputImage else { throw Issue.invalidEffect }
        let scale = CGFloat(phase.scale)
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: bounds.minX + CGFloat(phase.x) * scale, ty: bounds.minY + CGFloat(phase.y) * scale)
        strength.setValue(tiled.transformed(by: transform).cropped(to: bounds), forKey: kCIInputImageKey)
        let gain = CGFloat(amount * 0.8), mid = (1 - gain) * 0.5
        strength.setValue(CIVector(x: gain, y: 0, z: 0, w: 0), forKey: "inputRVector")
        strength.setValue(CIVector(x: 0, y: gain, z: 0, w: 0), forKey: "inputGVector")
        strength.setValue(CIVector(x: 0, y: 0, z: gain, w: 0), forKey: "inputBVector")
        strength.setValue(alpha, forKey: "inputAVector")
        strength.setValue(CIVector(x: mid, y: mid, z: mid, w: 0), forKey: "inputBiasVector")
        guard let noise = strength.outputImage else { throw Issue.invalidEffect }
        blend.setValue(noise, forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        guard let output = blend.outputImage?.cropped(to: bounds), output.extent == bounds
        else { throw Issue.invalidEffect }
        return output
    }

    private static func transformCamera(_ image: CIImage, pose: TimedPictureEffect.ShakePose) throws -> CIImage {
        guard pose.coversCrop else { throw Issue.invalidEffect }
        let bounds = image.extent
        let scale = CGFloat(pose.zoom)
        // Zoom and translate once inside the cropped source. The pose
        // proves full crop coverage; clamp safeguards floating-point edges.
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: bounds.midX * (1 - scale) + CGFloat(pose.x) * bounds.width,
            ty: bounds.midY * (1 - scale) + CGFloat(pose.y) * bounds.height)
        let result = image.clampedToExtent().transformed(by: transform).cropped(to: bounds)
        guard result.extent == bounds else { throw Issue.invalidEffect }
        return result
    }

    private static let zero = CIVector(x: 0, y: 0, z: 0, w: 0)
    private static let red = CIVector(x: 1, y: 0, z: 0, w: 0)
    private static let green = CIVector(x: 0, y: 1, z: 0, w: 0)
    private static let blue = CIVector(x: 0, y: 0, z: 1, w: 0)
    private static let alpha = CIVector(x: 0, y: 0, z: 0, w: 1)

    /// Highlight-selective Gaussian bloom in the existing linear SDR graph.
    /// Suppress dark and middle values before blurring. Screen blend is
    /// identity for a black halo, preserving far colors rather than lifting
    /// the entire footage. All intermediate images are lazy CI graphs.
    private static func highlightBloom(_ image: CIImage, amount: Double) throws -> CIImage {
        guard let threshold = CIFilter(name: "CIColorMatrix"),
              let clamp = CIFilter(name: "CIColorClamp"),
              let blur = CIFilter(name: "CIGaussianBlur"),
              let gain = CIFilter(name: "CIColorMatrix"),
              let screen = CIFilter(name: "CIScreenBlendMode") else { throw Issue.invalidEffect }
        let bounds = image.extent
        func matrix(_ filter: CIFilter, input: CIImage, scale: Double, bias: Double) {
            filter.setValue(input, forKey: kCIInputImageKey)
            filter.setValue(CIVector(x: CGFloat(scale), y: 0, z: 0, w: 0), forKey: "inputRVector")
            filter.setValue(CIVector(x: 0, y: CGFloat(scale), z: 0, w: 0), forKey: "inputGVector")
            filter.setValue(CIVector(x: 0, y: 0, z: CGFloat(scale), w: 0), forKey: "inputBVector")
            filter.setValue(alpha, forKey: "inputAVector")
            filter.setValue(CIVector(x: CGFloat(bias), y: CGFloat(bias), z: CGFloat(bias), w: 0),
                            forKey: "inputBiasVector")
        }
        // Values <= 0.6 in linear SDR contribute zero halo. A saturated
        // highlight can emit its own color, not an arbitrary white fringe.
        matrix(threshold, input: image, scale: 2.5, bias: -1.5)
        guard let selected = threshold.outputImage else { throw Issue.invalidEffect }
        clamp.setValue(selected, forKey: kCIInputImageKey)
        clamp.setValue(zero, forKey: "inputMinComponents")
        clamp.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
        guard let highlights = clamp.outputImage else { throw Issue.invalidEffect }
        let radius = min(64.0, max(2.0, Double(min(bounds.width, bounds.height)) * 0.035))
        blur.setValue(highlights.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(radius, forKey: kCIInputRadiusKey)
        guard let halo = blur.outputImage?.cropped(to: bounds) else { throw Issue.invalidEffect }
        matrix(gain, input: halo, scale: amount * 0.8, bias: 0)
        guard let light = gain.outputImage else { throw Issue.invalidEffect }
        screen.setValue(light, forKey: kCIInputImageKey)
        screen.setValue(image, forKey: kCIInputBackgroundImageKey)
        guard let output = screen.outputImage?.cropped(to: bounds), output.extent == bounds
        else { throw Issue.invalidEffect }
        return output
    }

    /// Three samples of the same already cropped picture. Red and blue move
    /// in opposite directions, green is stationary. Maximum-composite the
    /// disjoint nonnegative channel planes; alpha stays opaque on admitted
    /// sources. Clamping at the crop edges prevents black torn borders and
    /// pixels from outside the user's crop leaking into the effect.
    private static func splitRGB(_ image: CIImage, amount: Double) throws -> CIImage {
        let bounds = image.extent
        guard let offset = TimedPictureEffect.rgbOffset(shortEdge: Double(min(bounds.width, bounds.height)), amount: amount)
        else { throw Issue.invalidEffect }
        let clamped = image.clampedToExtent()
        func channel(_ shift: Double, _ r: CIVector, _ g: CIVector, _ b: CIVector) throws -> CIImage {
            guard let filter = CIFilter(name: "CIColorMatrix") else { throw Issue.invalidEffect }
            filter.setValue(clamped.transformed(by: CGAffineTransform(translationX: CGFloat(shift), y: 0)).cropped(to: bounds),
                            forKey: kCIInputImageKey)
            filter.setValue(r, forKey: "inputRVector")
            filter.setValue(g, forKey: "inputGVector")
            filter.setValue(b, forKey: "inputBVector")
            filter.setValue(alpha, forKey: "inputAVector")
            filter.setValue(zero, forKey: "inputBiasVector")
            guard let output = filter.outputImage else { throw Issue.invalidEffect }
            return output
        }
        let r = try channel(offset, red, zero, zero)
        let g = try channel(0, zero, green, zero)
        let b = try channel(-offset, zero, zero, blue)
        func maximum(_ lhs: CIImage, _ rhs: CIImage) throws -> CIImage {
            guard let filter = CIFilter(name: "CIMaximumCompositing") else { throw Issue.invalidEffect }
            filter.setValue(lhs, forKey: kCIInputImageKey)
            filter.setValue(rhs, forKey: kCIInputBackgroundImageKey)
            guard let output = filter.outputImage?.cropped(to: bounds) else { throw Issue.invalidEffect }
            return output
        }
        return try maximum(maximum(r, g), b)
    }

    enum Issue: LocalizedError {
        case invalidEffect
        var errorDescription: String? { "The native picture effect could not render." }
    }
}
