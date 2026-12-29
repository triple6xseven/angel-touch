// SPDX-License-Identifier: MIT
import SwiftUI
@preconcurrency import AVFoundation
import UIKit
import UIKit.UIGestureRecognizerSubclass
import EditingCore

/// AVKit's full-screen player installs its own mute/play controls. The
/// editor already has exact timeline transport outside the picture; render
/// the same AVPlayer directly, without a second controller or decoder.
private final class InspectionPlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct InspectionPlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> InspectionPlayerView {
        let view=InspectionPlayerView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled=false
        view.videoLayer.videoGravity = .resizeAspect
        view.videoLayer.player=player
        return view
    }
    func updateUIView(_ view: InspectionPlayerView, context: Context) {
        if view.videoLayer.player !== player { view.videoLayer.player=player }
    }
    static func dismantleUIView(_ view: InspectionPlayerView, coordinator: ()) {
        view.videoLayer.player=nil
    }
}

/// One recognizer measures BOTH separation and midpoint, so separate pinch
/// and pan callbacks cannot apply the same movement twice. A single finger
/// remains available to the ancestor ScrollView.
private final class InspectionTwoFingerGesture: UIGestureRecognizer {
    private var activeTouches=Set<UITouch>()
    private var firstLocation: CGPoint?
    var measurement: (midpoint:CGPoint,distance:Double)? {
        guard activeTouches.count==2,let view else { return nil }
        let points=activeTouches.map{$0.location(in:view)}
        let a=points[0],b=points[1]
        let distance=hypot(Double(a.x-b.x),Double(a.y-b.y))
        guard distance.isFinite,distance>=2 else { return nil }
        return (CGPoint(x:(a.x+b.x)/2,y:(a.y+b.y)/2),distance)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.formUnion(touches)
        if activeTouches.count==1 { firstLocation=activeTouches.first?.location(in:view) }
        if activeTouches.count==2,measurement != nil,state == .possible { state = .began }
        else if activeTouches.count>2 { state = state == .possible ? .failed : .cancelled }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if activeTouches.count==1,state == .possible,let firstLocation,let point=activeTouches.first?.location(in:view),
           hypot(Double(point.x-firstLocation.x),Double(point.y-firstLocation.y))>8 { state = .failed }
        else if activeTouches.count==2,measurement != nil {
            if state == .possible { state = .began }
            else if state == .began || state == .changed { state = .changed }
        }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.subtract(touches)
        state = state == .possible ? .failed : .ended
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.subtract(touches)
        state = state == .possible ? .failed : .cancelled
    }
    override func reset() { activeTouches.removeAll();firstLocation=nil;super.reset() }
}

private struct InspectionGestureSurface: UIViewRepresentable {
    @Binding var viewport: InspectionViewport
    let canvas: CGSize

    func makeCoordinator() -> Coordinator { Coordinator(viewport:$viewport,canvas:canvas) }
    func makeUIView(context: Context) -> UIView {
        let surface=UIView()
        surface.backgroundColor = .clear
        surface.isMultipleTouchEnabled=true
        surface.isAccessibilityElement=false
        let gesture=InspectionTwoFingerGesture(target:context.coordinator,action:#selector(Coordinator.handle(_:)))
        gesture.delaysTouchesBegan=false
        gesture.cancelsTouchesInView=true
        surface.addGestureRecognizer(gesture)
        return surface
    }

    func updateUIView(_ view: UIView,context: Context) {
        context.coordinator.viewport=$viewport
        context.coordinator.canvas=canvas
    }

    @MainActor
    final class Coordinator: NSObject {
        var viewport: Binding<InspectionViewport>
        var canvas: CGSize
        private struct Baseline {
            let value: InspectionViewport
            let view: CGSize
            let canvas: CGSize
            let midpoint: CGPoint
            let separation: Double
        }
        private var baseline: Baseline?
        init(viewport:Binding<InspectionViewport>,canvas:CGSize) {self.viewport=viewport;self.canvas=canvas}
        @objc fileprivate func handle(_ gesture: InspectionTwoFingerGesture) {
            switch gesture.state {
            case .began,.changed:
                guard let size=gesture.view?.bounds.size,let sample=gesture.measurement,
                      InspectionViewport.fittedSize(view:size,canvas:canvas) != nil else {baseline=nil;return}
                guard gesture.state == .changed,let start=baseline,start.view==size,start.canvas==canvas else {
                    baseline=Baseline(value:viewport.wrappedValue,view:size,canvas:canvas,midpoint:sample.midpoint,separation:sample.distance)
                    return
                }
                let next=start.value.gesturing(view:size,canvas:canvas,from:start.midpoint,to:sample.midpoint,
                                                magnification:sample.distance/start.separation)
                if viewport.wrappedValue != next { viewport.wrappedValue=next }
            default: baseline=nil
            }
        }
    }
}

/// The fitted canvas, captions and pixels move together; the surrounding
/// controls and project clock never participate in the view transform.
struct InspectionPreview: View {
    let player: AVPlayer
    let canvas: CGSize
    let showCaptions: Bool
    let captions: CaptionPreviewIndex
    let style: CaptionBurnStyle
    @Binding var viewport: InspectionViewport

    var body: some View {
        GeometryReader { proxy in
            if let fitted=InspectionViewport.fittedSize(view:proxy.size,canvas:canvas) {
                let center=viewport.visibleCenter(view:proxy.size,canvas:canvas)
                ZStack {
                    Color.black
                    ZStack {
                        InspectionPlayerSurface(player:player).accessibilityHidden(true)
                        if showCaptions,!captions.isEmpty {
                            CaptionOverlay(player:player,timeline:captions,style:style)
                        }
                    }
                    .frame(width:fitted.width,height:fitted.height)
                    .scaleEffect(CGFloat(viewport.zoom))
                    .position(x:proxy.size.width/2+(0.5-center.x)*fitted.width*CGFloat(viewport.zoom),
                              y:proxy.size.height/2+(0.5-center.y)*fitted.height*CGFloat(viewport.zoom))
                    .allowsHitTesting(false)
                    InspectionGestureSurface(viewport:$viewport,canvas:canvas)
                        .accessibilityHidden(true)
                }
                .clipped()
                .accessibilityIdentifier("preview.inspection")
            } else { Color.black }
        }
    }
}

/// Only the disposable debug fixture asks SwiftUI for actual global rects.
/// No geometry observers or preference churn are installed in normal use.
enum PreviewLayoutRole: Hashable { case picture, restore, workspace }

#if DEBUG
struct PreviewLayoutPreferenceKey: PreferenceKey {
    static var defaultValue: [PreviewLayoutRole:CGRect] = [:]
    static func reduce(value: inout [PreviewLayoutRole:CGRect], nextValue: () -> [PreviewLayoutRole:CGRect]) {
        value.merge(nextValue(),uniquingKeysWith:{$1})
    }
}
#endif

struct PreviewLayoutMeasurement: ViewModifier {
    let role: PreviewLayoutRole
    func body(content: Content) -> some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--angel-preview-inspection-demo") {
            content.background {
                GeometryReader { proxy in
                    Color.clear.preference(key:PreviewLayoutPreferenceKey.self,value:[role:proxy.frame(in:.global)])
                }.allowsHitTesting(false)
            }
        } else { content }
        #else
        content
        #endif
    }
}

#if DEBUG
@MainActor
enum DebugInspectionSurface {
    static func readyPlayerCount(_ player:AVPlayer,scene:UIWindowScene) -> Int {
        func count(_ view:UIView) -> Int {
            guard !view.isHidden,view.alpha>0,view.window != nil else {return 0}
            let current:Int
            if let surface=view as? InspectionPlayerView, surface.videoLayer.player===player,
               surface.videoLayer.isReadyForDisplay, surface.bounds.width>0,surface.bounds.height>0 {
                current=1
            } else {current=0}
            return view.subviews.reduce(current){$0+count($1)}
        }
        return scene.windows.reduce(0){$0+count($1)}
    }
}
#endif
