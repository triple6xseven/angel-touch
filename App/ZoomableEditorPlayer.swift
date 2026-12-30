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

/// Pure presentation viewport. Store focus as a normalized coordinate of the
/// fitted image so a rotation or resizing preserves the same viewed subject.
struct PlayerViewportZoom: Equatable {
    var scale: CGFloat = 1
    var focusX: CGFloat = 0.5
    var focusY: CGFloat = 0.5

    static func fitted(_ media: CGSize, in size: CGSize) -> CGSize {
        guard media.width > 0, media.height > 0, size.width > 0, size.height > 0 else { return size }
        let fit = min(size.width / media.width, size.height / media.height)
        return CGSize(width: media.width * fit, height: media.height * fit)
    }

    mutating func clamp(media: CGSize, viewport: CGSize) {
        scale = min(8, max(1, scale))
        let fit = Self.fitted(media, in: viewport)
        let halfX = fit.width > 0 ? min(0.5, viewport.width / (2 * fit.width * scale)) : 0.5
        let halfY = fit.height > 0 ? min(0.5, viewport.height / (2 * fit.height * scale)) : 0.5
        focusX = min(1-halfX, max(halfX, focusX))
        focusY = min(1-halfY, max(halfY, focusY))
    }

    func offset(media: CGSize, viewport: CGSize) -> CGSize {
        let fit = Self.fitted(media, in: viewport)
        return CGSize(width: (0.5-focusX) * fit.width * scale,
                      height: (0.5-focusY) * fit.height * scale)
    }

    mutating func magnify(from original: Self, by magnification: CGFloat, anchor: UnitPoint,
                         media: CGSize, viewport: CGSize) {
        guard magnification.isFinite, magnification > 0 else { return }
        let fit = Self.fitted(media, in: viewport)
        scale = min(8, max(1, original.scale * magnification))
        // Preserve the pixel underneath the pinch centroid, not always the center.
        if fit.width > 0, fit.height > 0 {
            let ax = (anchor.x - 0.5) * viewport.width / fit.width
            let ay = (anchor.y - 0.5) * viewport.height / fit.height
            focusX = original.focusX + ax / original.scale - ax / scale
            focusY = original.focusY + ay / original.scale - ay / scale
        }
        clamp(media: media, viewport: viewport)
    }

    mutating func pan(from original: Self, translation: CGSize, media: CGSize, viewport: CGSize) {
        let fit = Self.fitted(media, in: viewport)
        if fit.width > 0, fit.height > 0 {
            focusX = original.focusX - translation.width / (fit.width * scale)
            focusY = original.focusY - translation.height / (fit.height * scale)
        }
        clamp(media: media, viewport: viewport)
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

    private var accessibleZoom: String {
#if DEBUG
        // The UI test inspects the actual mounted viewport after pinch/pan.
        if ProcessInfo.processInfo.arguments.contains("--angel-gesture-ui-test") {
            return String(format: "%.4f;%.4f;%.4f", viewport.scale, viewport.focusX, viewport.focusY)
        }
#endif
        return String(format: "%.1f×", viewport.scale)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let fit = PlayerViewportZoom.fitted(aspect, in: size)
            ZStack {
                Color.black
                ZStack {
                    EditorPlayerSurface(player: player)
                    if let captions, !captions.isEmpty {
                        CaptionOverlay(player: player, timeline: captions, style: style)
                    }
                }
                .frame(width: fit.width, height: fit.height)
                .scaleEffect(viewport.scale)
                .offset(viewport.offset(media: aspect, viewport: size))
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(MagnifyGesture()
                .updating($pinching) { _, flag, _ in flag = true }
                .onChanged { value in
                    if pinchOrigin == nil { pinchOrigin = viewport; panOrigin = nil }
                    if let original = pinchOrigin {
                        viewport.magnify(from: original, by: value.magnification, anchor: value.startAnchor,
                                         media: aspect, viewport: size)
                    }
                }
                .onEnded { _ in pinchOrigin = nil })
            .simultaneousGesture(DragGesture(minimumDistance: 7)
                .onChanged { value in
                    guard !pinching, pinchOrigin == nil, viewport.scale > 1 else { panOrigin = nil; return }
                    if panOrigin == nil { panOrigin = viewport }
                    if let original = panOrigin {
                        viewport.pan(from: original, translation: value.translation, media: aspect, viewport: size)
                    }
                }.onEnded { _ in panOrigin = nil },
                including: viewport.scale > 1 ? .all : .none)
            .onTapGesture(count: 2) { viewport = .init() }
            .onChange(of: pinching) { _, active in if !active { pinchOrigin = nil } }
            .onChange(of: size) { _, value in
                pinchOrigin = nil; panOrigin = nil
                viewport.clamp(media: aspect, viewport: value)
            }
            .onChange(of: aspect) { _, _ in viewport.clamp(media: aspect, viewport: size) }
            .onAppear { viewport.clamp(media: aspect, viewport: size) }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("preview.zoom.surface")
            .accessibilityLabel("Video preview")
            .accessibilityValue(Text(accessibleZoom))
            .accessibilityHint("Pinch to zoom, drag to move, double tap to reset")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: viewport.scale *= 1.25
                case .decrement: viewport.scale /= 1.25
                @unknown default: return
                }
                viewport.clamp(media: aspect, viewport: size)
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
                                compact: true, seek: seek)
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
        zoom.magnify(from: zoom, by: 4, anchor: UnitPoint(x: 0.65, y: 0.5), media: media, viewport: portrait)
        let original = zoom
        zoom.pan(from: original, translation: CGSize(width: -25, height: 0), media: media, viewport: portrait)
        let focused = zoom.focusX
        zoom.clamp(media: media, viewport: landscape)
        let offset = zoom.offset(media: media, viewport: landscape)
        return zoom.scale == 4 && focused > original.focusX &&
            abs(focused - zoom.focusX) < 0.0001 && offset.width.isFinite &&
            abs(Self.fitted(media, in: landscape).height - 390) < 0.0001
    }
}
#endif
