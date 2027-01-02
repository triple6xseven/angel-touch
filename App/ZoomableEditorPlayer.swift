import SwiftUI
import AVFoundation
import UIKit
import EditingCore

/// Native AVPlayerLayer, using the existing composition/player. No second
/// decoder, export, or new copy of the media. External transport owns seek.
private final class EditorPlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var mediaLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct EditorPlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> EditorPlayerLayerView {
        let view = EditorPlayerLayerView()
        view.backgroundColor = .black
        view.mediaLayer.videoGravity = .resizeAspect
        view.mediaLayer.player = player
        return view
    }
    func updateUIView(_ uiView: EditorPlayerLayerView, context: Context) {
        if uiView.mediaLayer.player !== player { uiView.mediaLayer.player = player }
    }
    static func dismantleUIView(_ uiView: EditorPlayerLayerView, coordinator: ()) {
        uiView.mediaLayer.player = nil
    }
}

struct ZoomableEditorPlayer: View {
    let player: AVPlayer
    let aspect: CGSize
    let captions: CaptionPreviewIndex?
    let style: CaptionBurnStyle
    @Binding var viewport: PlayerViewportZoom
    @State private var pinchOrigin: PlayerViewportZoom?
    @State private var panOrigin: PlayerViewportZoom?
    @GestureState private var pinching = false

    private func accessibleZoom(_ displayed: PlayerViewportZoom) -> String {
#if DEBUG
        // The UI test inspects the actual mounted viewport after pinch/pan.
        if ProcessInfo.processInfo.arguments.contains("--angel-gesture-ui-test") {
            return String(format: "%.4f;%.4f;%.4f", displayed.scale, displayed.focusX, displayed.focusY)
        }
#endif
        return String(format: "%.1f×", displayed.scale)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let fit = PlayerViewportZoom.fitted(aspect, in: size)
            let displayed = viewport.displayed(media: aspect, viewport: size)
            ZStack {
                Color.black
                ZStack {
                    EditorPlayerSurface(player: player)
                    if let captions, !captions.isEmpty {
                        CaptionOverlay(player: player, timeline: captions, style: style)
                    }
                }
                .frame(width: fit.width, height: fit.height)
                .scaleEffect(displayed.scale)
                .offset(displayed.offset(media: aspect, viewport: size))
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(MagnifyGesture()
                .updating($pinching) { _, flag, _ in flag = true }
                .onChanged { value in
                    if pinchOrigin == nil { pinchOrigin = displayed; panOrigin = nil }
                    if let original = pinchOrigin {
                        viewport.magnify(from: original, by: value.magnification, anchor: CGPoint(x: value.startAnchor.x, y: value.startAnchor.y),
                                         media: aspect, viewport: size)
                    }
                }
                .onEnded { _ in pinchOrigin = nil })
            .simultaneousGesture(DragGesture(minimumDistance: 7)
                .onChanged { value in
                    guard !pinching, pinchOrigin == nil, viewport.scale > 1 else { panOrigin = nil; return }
                    if panOrigin == nil { panOrigin = displayed }
                    if let original = panOrigin {
                        viewport.pan(from: original, translation: value.translation, media: aspect, viewport: size)
                    }
                }.onEnded { _ in panOrigin = nil },
                including: viewport.scale > 1 ? .all : .none)
            .onTapGesture(count: 2) { viewport = .init() }
            .onChange(of: pinching) { _, active in if !active { pinchOrigin = nil } }
            .onChange(of: size) { _, _ in
                // Cancel old gesture geometry, but never commit a passive clamp.
                pinchOrigin = nil; panOrigin = nil
            }
            .onChange(of: aspect) { _, _ in
                pinchOrigin = nil; panOrigin = nil
                viewport.clamp(media: aspect, viewport: size)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("preview.zoom.surface")
            .accessibilityLabel("Video preview")
            .accessibilityValue(Text(accessibleZoom(displayed)))
            .accessibilityHint("Pinch to zoom, drag to move, double tap to reset")
            .accessibilityAdjustableAction { direction in
                var next = displayed
                switch direction {
                case .increment: next.scale *= 1.25
                case .decrement: next.scale /= 1.25
                @unknown default: return
                }
                next.clamp(media: aspect, viewport: size)
                viewport = next
            }
        }
    }
}

struct FullScreenEditorPlayer: View {
    let player: AVPlayer
    let aspect: CGSize
    let duration: Int64
    let seekPending: Bool
    let captions: CaptionPreviewIndex?
    let style: CaptionBurnStyle
    let seek: (Int64) -> Void
    let dismiss: () -> Void
    var retryPreview: (() -> Void)? = nil
    var cancelRecovery: (() -> Void)? = nil
    var playbackFailed = false
    var recoveringPreview = false
    var play: (() -> Void)? = nil
    var pause: (() -> Void)? = nil
    var pendingPlay = false
    @Binding var zoom: PlayerViewportZoom
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ZoomableEditorPlayer(player: player, aspect: aspect, captions: captions, style: style, viewport: $zoom)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Button(action: dismiss) {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }.accessibilityLabel("Close full-screen preview")
                        .accessibilityIdentifier("preview.fullscreen.close")
                    Spacer()
                    Button { zoom = .init() } label: {
                        Label(String(format: "%.1f×", zoom.scale), systemImage: "viewfinder")
                            .frame(minWidth: 44, minHeight: 44)
                    }.accessibilityLabel("Reset preview zoom")
                        .accessibilityIdentifier("preview.fullscreen.reset")
                }.buttonStyle(.bordered).padding(10)
                Spacer(minLength: 4)
                EditorTransport(player: player, durationTicks: duration, seekPending: seekPending,
                                compact: true, playbackFailed: playbackFailed, recoveringPreview: recoveringPreview,
                                seek: seek,retryPreview:retryPreview,cancelRecovery:cancelRecovery,play:play,pause:pause,pendingPlay:pendingPlay)
                    .padding(8)
            }
        }.preferredColorScheme(.dark)
        // Do not identify the entire non-element ZStack. SwiftUI propagates
        // that identifier to the actual buttons and adjustable video surface,
        // erasing their distinct accessibility identities.
    }
}


#if DEBUG
extension PlayerViewportZoom {
    static func qualify() -> Bool {
        let media = CGSize(width: 1920, height: 1080)
        let portrait = CGSize(width: 390, height: 844)
        let landscape = CGSize(width: 844, height: 390)
        var zoom = Self()
        zoom.magnify(from: zoom, by: 4, anchor: CGPoint(x: 0.65, y: 0.5), media: media, viewport: portrait)
        let original = zoom
        zoom.pan(from: original, translation: CGSize(width: -25, height: 0), media: media, viewport: portrait)
        let focused = zoom.focusX
        zoom.clamp(media: media, viewport: landscape)
        let offset = zoom.offset(media: media, viewport: landscape)
        let landscapeFocus = Self(scale: 2, focusX: 0.5, focusY: 0.30)
        let portraitDisplay = landscapeFocus.displayed(media: media, viewport: portrait)
        let restored = landscapeFocus.displayed(media: media, viewport: landscape)
        return portraitDisplay.focusY == 0.5 && restored.focusY == landscapeFocus.focusY &&
            zoom.scale == 4 && focused > original.focusX &&
            abs(focused - zoom.focusX) < 0.0001 && offset.width.isFinite &&
            abs(Self.fitted(media, in: landscape).height - 390) < 0.0001
    }
}
#endif
