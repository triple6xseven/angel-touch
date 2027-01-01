// SPDX-License-Identifier: MIT
import SwiftUI
@preconcurrency import AVFoundation
@preconcurrency import CoreImage
import EditingCore

/// Convert the player time once; the scene owns the frame-grid sampling.
enum DynamicCaptionPreviewClock {
    static func projectTick(_ time: CMTime) -> Int64 {
        guard time.isNumeric, time.value >= 0 else { return -1 }
        let clock = CMTimeConvertScale(time, timescale: Project.timescale, method: .roundTowardZero)
        return clock.isNumeric && clock.value >= 0 ? clock.value : -1
    }
}

private struct DynamicCaptionPreviewFrame: @unchecked Sendable {
    let image: CGImage
    let extent: CGRect
    let key: DynamicCaptionScene.VisualKey
}

/// One render worker per preview. Canceled requests that have not entered
/// this actor never rasterize; active Core Image work drains before the next
/// frame. A stale raster is not painted over a newer player timestamp.
private actor DynamicCaptionPreviewRasterizer {
    private let context = CIContext(options: [.cacheIntermediates: false])
    func frame(_ scene: DynamicCaptionScene, tick: Int64, reduced: Bool, scale: CGFloat) throws -> DynamicCaptionPreviewFrame? {
        try Task.checkCancellation()
        guard let overlay = try scene.overlay(atTick: tick, reduceMotion: reduced) else { return nil }
        let extent = overlay.extent.integral
        guard !extent.isEmpty, extent.width <= CGFloat(scene.width), extent.height <= CGFloat(scene.height),
              scale.isFinite, scale > 0 else { throw DynamicCaptionRenderIssue.layout }
        let scaled = overlay.transformed(by: .init(scaleX:scale,y:scale))
        guard let image = context.createCGImage(scaled,from:scaled.extent.integral) else { throw DynamicCaptionRenderIssue.texture }
        try Task.checkCancellation()
        return .init(image:image,extent:extent,key:scene.visualKey(atTick:tick,reduceMotion:reduced))
    }
}

/// Give this view the editor's existing player and canvas-space scene. It
/// renders the same cropped glyph layers as CaptionFrameOverlay; it does not
/// rebuild SwiftUI Text or start a second player. A physical phone can miss
/// a display refresh; the explicit seek uses the same deterministic sampler.
struct DynamicCaptionPreview: View {
    let player: AVPlayer
    let scene: DynamicCaptionScene
    /// Host must change this on prepared-scene replacement even if the
    /// selected playhead tick stays the same.
    let sceneRevision: UUID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var rasterizer = DynamicCaptionPreviewRasterizer()
    @State private var rendered: DynamicCaptionPreviewFrame?
    @State private var renderedRevision: UUID?
    @State private var failedSample: Sample?

    private struct Sample: Hashable {
        let key: DynamicCaptionScene.VisualKey
        let reduced: Bool
        let revision: UUID
        let scaleHundredths: Int
    }
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0/30.0)) { _ in
            let tick = DynamicCaptionPreviewClock.projectTick(player.currentTime())
            let key = scene.visualKey(atTick:tick,reduceMotion:reduceMotion)
            GeometryReader { proxy in
                let scale = min(proxy.size.width/CGFloat(scene.width),proxy.size.height/CGFloat(scene.height))
                let requested = scale.isFinite ? max(0,min(1,scale*displayScale)) : 0
                let pixels = max(0,min(100,Int((requested*100).rounded(.up))))
                let sample = Sample(key:key,reduced:reduceMotion,revision:sceneRevision,scaleHundredths:pixels)
                let video = CGRect(x:(proxy.size.width-CGFloat(scene.width)*scale)/2,
                                   y:(proxy.size.height-CGFloat(scene.height)*scale)/2,
                                   width:CGFloat(scene.width)*scale,height:CGFloat(scene.height)*scale)
                if let frame = rendered, renderedRevision == sample.revision, frame.key == sample.key, scale > 0 {
                    Image(decorative: frame.image,scale:1).resizable()
                        .frame(width:frame.extent.width*scale,height:frame.extent.height*scale)
                        .position(x:video.minX+frame.extent.midX*scale,
                                  y:video.maxY-frame.extent.midY*scale)
                } else if failedSample == sample && scale > 0 {
                    Text("Caption preview unavailable").font(.caption2).padding(4).background(.black.opacity(0.7))
                }
                Color.clear.frame(width:0,height:0).task(id: sample) {
                    guard sample.scaleHundredths > 0 else { return }
                    do {
                        let frame = try await rasterizer.frame(scene,tick:tick,reduced:sample.reduced,
                                                              scale:CGFloat(sample.scaleHundredths)/100)
                        guard !Task.isCancelled else { return }
                        rendered = frame; renderedRevision = sample.revision; failedSample = nil
                    } catch is CancellationError {} catch { if !Task.isCancelled { failedSample = sample; rendered = nil; renderedRevision = nil } }
                }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}
