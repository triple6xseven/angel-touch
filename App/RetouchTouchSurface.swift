// SPDX-License-Identifier: MIT
import SwiftUI
import UIKit

/// Shared native photo touch surface. Single-finger edits remain tentative
/// until a real end; simultaneous two-finger navigation cancels the tentative
/// edit and never turns a trailing pinch finger into a new stroke.
struct RetouchTouchSurface: UIViewRepresentable {
    enum Event {
        case began(CGPoint), moved(CGPoint), ended(CGPoint), cancelled
        case pan(CGPoint), magnify(Double,CGPoint)
    }

    let receive: (Event) -> Void

    func makeUIView(context: Context) -> Surface {
        let surface = Surface(frame: .zero)
        surface.receive = receive
        return surface
    }

    func updateUIView(_ uiView: Surface, context: Context) {
        uiView.receive = receive
    }

    static func dismantleUIView(_ uiView: Surface, coordinator: ()) {
        uiView.receive = nil
        uiView.cancel()
    }

    final class Surface: UIView,UIGestureRecognizerDelegate {
        var receive: ((Event) -> Void)?
        private var tracked: UITouch?
        private var navigation:[UIGestureRecognizer]=[]
        private var navigating:Bool {navigation.contains {$0.state == .began || $0.state == .changed}}

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            isMultipleTouchEnabled = true
            isAccessibilityElement = false
            let pinch = UIPinchGestureRecognizer(target:self,action:#selector(pinched(_:)))
            let pan = UIPanGestureRecognizer(target:self,action:#selector(panned(_:)))
            pan.minimumNumberOfTouches=2;pan.maximumNumberOfTouches=2
            navigation=[pinch,pan]
            for gesture in navigation {
                gesture.delegate=self;gesture.cancelsTouchesInView=true
                addGestureRecognizer(gesture)
            }
        }

        func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer:UIGestureRecognizer)->Bool {true}

        @objc private func pinched(_ g:UIPinchGestureRecognizer) {
            cancel()
            guard g.state == .began || g.state == .changed else {return}
            let factor = Double(g.scale), location=g.location(in:self)
            g.scale=1
            if factor.isFinite && factor>0 { receive?(.magnify(factor,location)) }
        }

        @objc private func panned(_ g:UIPanGestureRecognizer) {
            cancel()
            guard g.state == .began || g.state == .changed else {return}
            let delta=g.translation(in:self);g.setTranslation(.zero,in:self)
            receive?(.pan(delta))
        }

        required init?(coder: NSCoder) { return nil }

        func cancel() {
            guard tracked != nil else { return }
            tracked = nil
            receive?(.cancelled)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { cancel() }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            let activeCount = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
            guard !navigating, tracked == nil, touches.count == 1, activeCount == 1, let touch = touches.first else {
                cancel()
                return
            }
            tracked = touch
            receive?(.began(touch.location(in: self)))
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard !navigating,
                  (event?.allTouches?.filter {$0.phase != .ended && $0.phase != .cancelled}.count ?? touches.count)==1,
                  let tracked, touches.contains(where: { $0 === tracked }) else { cancel(); return }
            receive?(.moved(tracked.location(in: self)))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard !navigating,let tracked, touches.contains(where: { $0 === tracked }) else { cancel(); return }
            let point = tracked.location(in: self)
            self.tracked = nil
            receive?(.ended(point))
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            cancel()
        }
    }
}
