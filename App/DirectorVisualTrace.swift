// SPDX-License-Identifier: MIT
import Foundation
import EditingCore

/// Optional scalar sidecar from the existing low-resolution video pass.
/// No retained CGImage, second frame decode, or invented cut timestamp.
struct DirectorVisualTrace: Sendable {
    struct Frame: Sendable {
        let time: Double
        let clippedLumaFraction: Double
        let lumaSpread: Double
    }
    struct Discontinuity: Sendable {
        let before: Double
        let after: Double
    }
    let samples: [HighlightSample]
    let frames: [Frame]
    let discontinuities: [Discontinuity]
}
