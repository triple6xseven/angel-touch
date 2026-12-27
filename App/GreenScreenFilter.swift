// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import CoreImage
import EditingCore

/// One color kernel computes opacity from the ungraded, linear-SDR input
/// and applies it to the (possibly graded) picture. This avoids keying a
/// green object based on a later grade and keeps alpha premultiplied.
/// The original image extent and geometry are never changed.
enum GreenScreenFilter {
    private static let kernel = CIColorKernel(source: """
        kernel vec4 greenScreen(__sample source, __sample colored, float low, float high, float floorValue) {
            vec4 original = unpremultiply(source);
            vec4 result = unpremultiply(colored);
            vec3 linear = clamp(original.rgb, 0.0, 1.0);
            vec3 displayRGB = mix(12.92 * linear, 1.055 * pow(linear, vec3(0.4166666667)) - 0.055,
                                  step(vec3(0.0031308), linear));
            float dominance = displayRGB.g - max(displayRGB.r, displayRGB.b);
            float chroma = smoothstep(low, high, dominance);
            float light = smoothstep(floorValue, min(1.0, floorValue + 0.10), displayRGB.g);
            float alpha = original.a * (1.0 - chroma * light);
            return premultiply(vec4(result.rgb, alpha));
        }
        """)

    static func apply(original: CIImage, colored: CIImage, settings: ChromaKeySettings?) throws -> CIImage {
        guard let settings else { return colored }
        guard original.extent == colored.extent, !original.extent.isEmpty,
              !original.extent.isInfinite, let kernel,
              let result = kernel.apply(extent: original.extent, arguments: [
                original, colored, NSNumber(value: settings.lowDominance),
                NSNumber(value: settings.highDominance), NSNumber(value: settings.shadowFloor)
              ]), result.extent == original.extent else { throw GreenScreenIssue.renderFailed }
        return result
    }
}

enum GreenScreenIssue: LocalizedError {
    case renderFailed
    var errorDescription: String? { "The native green-screen matte could not be rendered." }
}
