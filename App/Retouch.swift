// SPDX-License-Identifier: MIT
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// A non-destructive sampled spot in the upright source's normalized top-left
/// coordinate space. Radius is relative to the source short edge, not the view.
/// An explicit sample keeps the result deterministic; it is not generative healing.
struct RetouchSpot: Equatable, Sendable {
    static let limit = 48
    static let radiusRange = 0.003...0.065
    static let softnessRange = 0.05...1.0

    let id: UUID
    let donor: CGPoint
    let target: CGPoint
    let radius: Double
    let softness: Double
    let lightGain: Double // stored exposure multiplier, never recomputed at export
    let automatic: Bool
    let matchesLighting: Bool

    init?(donor: CGPoint, target: CGPoint, radius: Double, softness: Double, lightGain: Double = 1,
          id: UUID = UUID(), automatic: Bool = false, matchesLighting: Bool = false) {
        func valid(_ p: CGPoint) -> Bool {
            p.x.isFinite && p.y.isFinite && (0...1).contains(p.x) && (0...1).contains(p.y)
        }
        guard valid(donor), valid(target), donor != target,
              Self.radiusRange.contains(radius), Self.softnessRange.contains(softness),
              RetouchLightMatch.gainRange.contains(lightGain) else { return nil }
        self.id = id
        self.donor = donor
        self.target = target
        self.radius = radius
        self.softness = softness
        self.lightGain = lightGain
        self.automatic = automatic
        self.matchesLighting = matchesLighting
    }

    func adjusting(radius: Double, softness: Double) -> RetouchSpot? {
        RetouchSpot(donor: donor, target: target, radius: radius, softness: softness,
                    lightGain: lightGain, id: id, automatic: automatic, matchesLighting: matchesLighting)
    }

    func replacingSample(_ proposal: RetouchSpot) -> RetouchSpot? {
        guard proposal.target == target else { return nil }
        return RetouchSpot(donor: proposal.donor, target: target, radius: proposal.radius,
                           softness: proposal.softness, lightGain: proposal.lightGain, id: id,
                           automatic: proposal.automatic, matchesLighting: proposal.matchesLighting)
    }

    /// The last boundary coordinate is assigned to the last actual pixel.
    static func snap(_ point: CGPoint, to pixels: CGSize) -> CGPoint? {
        guard pixels.width.isFinite, pixels.height.isFinite, pixels.width >= 1, pixels.height >= 1,
              point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        func center(_ value: CGFloat, _ length: CGFloat) -> CGFloat {
            (min(length - 1, floor(value * length)) + 0.5) / length
        }
        return CGPoint(x: center(point.x, pixels.width), y: center(point.y, pixels.height))
    }
}

/// Source-space defect locations already declared by the editor. Auto must
/// not sample the pristine (still blemished) pixels behind an earlier spot.
struct RetouchTarget: Sendable {
    let point: CGPoint
    let radius: Double

    init(_ spot: RetouchSpot) {
        point = spot.target
        radius = spot.radius
    }

    init?(point: CGPoint, radius: Double) {
        guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y),
              RetouchSpot.radiusRange.contains(radius) else { return nil }
        self.point = point
        self.radius = radius
    }
}

enum RetouchFailure: LocalizedError {
    case limit, render, noSample
    var errorDescription: String? {
        switch self {
        case .limit: return "This photo has 48 retouch spots. Undo or clear spots to continue."
        case .render: return "Couldn’t render the sampled retouch."
        case .noSample: return "No matching nearby texture. Choose Sample to select a clean patch manually."
        }
    }
}

enum RetouchRenderer {
    /// Each spot samples pristine source pixels; overlapping spots apply in
    /// order without recursive sampling. Source-in feathers the donor and
    /// source-atop preserves destination alpha even on transparent PNGs.
    /// The graph is linear in spots and created only on committed edits.
    static func apply(_ spots: [RetouchSpot], to source: CIImage) throws -> CIImage {
        guard spots.count <= RetouchSpot.limit else { throw RetouchFailure.limit }
        let bounds = source.extent
        guard !bounds.isEmpty, !bounds.isInfinite, !bounds.isNull,
              bounds.width.isFinite, bounds.height.isFinite else { throw RetouchFailure.render }
        var result = source
        func pixel(_ p: CGPoint) -> CGPoint? {
            guard let snapped = RetouchSpot.snap(p, to: bounds.size) else { return nil }
            return CGPoint(x: bounds.minX + snapped.x * bounds.width,
                           y: bounds.maxY - snapped.y * bounds.height)
        }
        for spot in spots {
            try Task.checkCancellation()
            guard let donor = pixel(spot.donor), let target = pixel(spot.target) else { throw RetouchFailure.render }
            let radius = max(1, CGFloat(spot.radius) * min(bounds.width, bounds.height))
            let roi = CGRect(x: target.x - radius, y: target.y - radius,
                             width: radius * 2, height: radius * 2).integral.intersection(bounds)
            guard !roi.isEmpty else { continue }
            let delta = CGAffineTransform(translationX: (target.x - donor.x).rounded(),
                                          y: (target.y - donor.y).rounded())
            // The unclamped source outside the donor frame is transparent;
            // it cannot invent edge texture or paint into transparent targets.
            var sampled = source.transformed(by: delta).cropped(to: roi)
            if spot.lightGain != 1 {
                // CIExposureAdjust multiplies linear RGB by 2^EV; it leaves
                // alpha and the texture pattern intact, before feathering.
                sampled = sampled.applyingFilter("CIExposureAdjust", parameters: [
                    kCIInputEVKey: log2(spot.lightGain)
                ]).cropped(to: roi)
            }
            let radial = CIFilter.radialGradient()
            radial.center = target
            radial.radius0 = Float(max(0, radius - max(0.5, radius * CGFloat(spot.softness))))
            radial.radius1 = Float(radius)
            radial.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            radial.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 0)
            guard let feather = radial.outputImage?.cropped(to: roi) else { throw RetouchFailure.render }
            let stamp = sampled.applyingFilter("CISourceInCompositing", parameters: [
                kCIInputBackgroundImageKey: feather
            ]).cropped(to: roi)
            result = stamp.applyingFilter("CISourceAtopCompositing", parameters: [
                kCIInputBackgroundImageKey: result
            ]).cropped(to: bounds)
        }
        return result
    }
}
