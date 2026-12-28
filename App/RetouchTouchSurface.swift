// SPDX-License-Identifier: MIT
import SwiftUI
import UIKit

/// Native single-finger transport with explicit cancellation. SwiftUI's
/// gesture-state reset does not distinguish ending from cancellation; no
/// recipe mutation may depend on that reset. A second finger cancels a stroke.
struct RetouchTouchSurface: UIViewRepresentable {
    enum Event {
        case began(CGPoint), moved(CGPoint), ended(CGPoint), cancelled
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

    final class Surface: UIView {
        var receive: ((Event) -> Void)?
        private var tracked: UITouch?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            isMultipleTouchEnabled = true
            isAccessibilityElement = false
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
            guard tracked == nil, touches.count == 1, activeCount == 1, let touch = touches.first else {
                cancel()
                return
            }
            tracked = touch
            receive?(.began(touch.location(in: self)))
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let tracked, touches.contains(where: { $0 === tracked }) else { return }
            receive?(.moved(tracked.location(in: self)))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let tracked, touches.contains(where: { $0 === tracked }) else { return }
            let point = tracked.location(in: self)
            self.tracked = nil
            receive?(.ended(point))
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            cancel()
        }
    }
}
