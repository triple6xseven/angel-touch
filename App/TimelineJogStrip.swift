// SPDX-License-Identifier: MIT
import SwiftUI
import UIKit
import EditingCore

/// Mount with .id(the project revision) so replacing a project with an
/// equally long edit also tears down any queued gesture and dispatch task.
@MainActor
struct TimelineJogStrip: View {
    let playhead: () -> Int64
    let duration: Int64
    let seekPending: Bool
    let seek: (Int64) -> Void
    let zoom: (Bool) -> Void

    @Environment(\.editorPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var isEnabled
    @State private var jog = TimelineJog()
    @State private var hovering = false
    @State private var cycle: UInt = 0

    private struct Delivery: Equatable {
        let cycle: UInt
        let ready: Bool
        let duration: Int64
    }

    var body: some View {
        HStack(spacing: 0) {
            arrow(forward: false)
            dial
            arrow(forward: true)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 10))
        .disabled(duration <= 0)
        .onChange(of: duration) { _, _ in jog.reset() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { jog.reset() } }
        .onChange(of: isEnabled) { _, enabled in if !enabled { jog.reset() } }
        .onDisappear { jog.reset() }
        .task(id: Delivery(cycle: cycle, ready: isEnabled && jog.hasInput && !seekPending && scenePhase == .active,
                           duration: duration)) {
            guard isEnabled, jog.hasInput, !seekPending, scenePhase == .active else { return }
            // Sample once per short coalescing interval. Further input updates
            // the buffer without restarting the task and starving the player.
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard !Task.isCancelled, isEnabled, scenePhase == .active,
                  let tick = jog.drain(from: playhead(), duration: duration, pending: seekPending) else { return }
            cycle &+= 1
            seek(tick)
        }
    }

    private func arrow(forward: Bool) -> some View {
        Button { jog.enqueue(forward ? 1 : -1) } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
                .font(.callout.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(proText(forward ? "Jog forward one composition step" : "Jog back one composition step"))
        .accessibilityIdentifier(forward ? "timeline.jog.next" : "timeline.jog.previous")
    }

    private var dial: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7).fill(hovering ? palette.mint.opacity(0.13) : palette.ground)
                .padding(.vertical, 3)
            Canvas { context, size in
                var path = Path()
                for index in -10...10 where index != 0 {
                    let x = size.width / 2 + CGFloat(index) * 8
                    let y = index.isMultiple(of: 5) ? 10.0 : 7.0
                    path.move(to: CGPoint(x: x, y: 3))
                    path.addLine(to: CGPoint(x: x, y: y))
                    path.move(to: CGPoint(x: x, y: size.height - 3))
                    path.addLine(to: CGPoint(x: x, y: size.height - y))
                }
                context.stroke(path, with: .color(palette.mint.opacity(0.55)), lineWidth: 1)
            }
            .clipped()
            ViewThatFits(in: .horizontal) {
                if hovering { Text(proText("Scroll · ⇧ ×5 · ⌘ zoom")).fixedSize() }
                Text(proText("Drag to jog · 1/30 s")).fixedSize()
                Text(proText("Jog")).fixedSize()
                Image(systemName: "arrow.left.and.right")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.mint)
            .padding(.vertical, 12)
            .padding(.horizontal, 4)
            JogSurface { action in
                guard isEnabled, scenePhase == .active else { return }
                switch action {
                case .step(let count): jog.enqueue(count)
                case .zoom(let forward): zoom(forward)
                }
            }
        }
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(proText("Drag or scroll to jog. Hold Shift to step by five, Command to zoom. Right-click for more."))
        .contextMenu {
            Button(proText("Back five steps"), systemImage: "backward.fill") { jog.enqueue(-5) }
            Button(proText("Forward five steps"), systemImage: "forward.fill") { jog.enqueue(5) }
            Divider()
            Button(proText("Zoom in"), systemImage: "plus.magnifyingglass") { zoom(true) }
            Button(proText("Zoom out"), systemImage: "minus.magnifyingglass") { zoom(false) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("timeline.jog")
        .modifier(TimelinePositionValue(playhead: playhead, pending: seekPending))
        .accessibilityLabel(proText("Jog timeline"))
        .accessibilityHint(proText("Adjust by one composition step of 1/30 second."))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: jog.enqueue(1)
            case .decrement: jog.enqueue(-1)
            @unknown default: break
            }
        }
    }
}

/// Constrain the pointer recognizers to this small dedicated control.
/// A vertical finger drag remains available to the enclosing editor.
private struct JogSurface: UIViewRepresentable {
    let onAction: (TimelineJog.Action) -> Void

    func makeUIView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.onAction = onAction
        return view
    }

    func updateUIView(_ uiView: Surface, context: Context) {
        uiView.onAction = onAction
    }

    static func dismantleUIView(_ uiView: Surface, coordinator: ()) {
        uiView.onAction = nil
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        var onAction: ((TimelineJog.Action) -> Void)?
        private let drag = UIPanGestureRecognizer()
        private let wheel = UIPanGestureRecognizer()
        private let trackpad = UIPanGestureRecognizer()
        private var motion = TimelineJog.Motion()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            drag.maximumNumberOfTouches = 1
            drag.allowedScrollTypesMask = []
            wheel.allowedTouchTypes = []
            wheel.allowedScrollTypesMask = .discrete
            trackpad.allowedTouchTypes = []
            trackpad.allowedScrollTypesMask = .continuous
            wheel.delegate = self
            trackpad.delegate = self
            for recognizer in [drag, wheel, trackpad] {
                recognizer.addTarget(self, action: #selector(pan(_:)))
                addGestureRecognizer(recognizer)
            }
        }

        required init?(coder: NSCoder) { return nil }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === drag else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
            let speed = drag.velocity(in: self)
            let velocity = speed == .zero ? drag.translation(in: self) : speed
            return abs(velocity.x) > abs(velocity.y) && !drag.buttonMask.contains(.secondary)
        }

        // Only the two pointer recognizers have this delegate. Let them
        // consume wheel movement inside the dial before the ancestor scroller.
        // Ordinary vertical finger drags still belong to the editor.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === wheel || gestureRecognizer === trackpad,
                  let scroll = otherGestureRecognizer.view as? UIScrollView,
                  scroll.panGestureRecognizer === otherGestureRecognizer else { return false }
            return isDescendant(of: scroll)
        }

        @objc private func pan(_ sender: UIPanGestureRecognizer) {
            switch sender.state {
            case .began: motion.reset()
            case .changed, .ended: break
            default: motion.reset(); return
            }
            let delta = sender.translation(in: self)
            sender.setTranslation(.zero, in: self)
            let source: TimelineJog.Motion.Source = sender === drag ? .drag : (sender === wheel ? .discrete : .continuous)
            let mode: TimelineJog.Motion.Mode = sender.modifierFlags.contains(.command) ? .zoom :
                (sender.modifierFlags.contains(.shift) ? .fast : .normal)
            if let action = motion.consume(dx: delta.x, dy: delta.y, source: source, mode: mode) {
                onAction?(action)
            }
            if sender.state == .ended { motion.reset() }
        }
    }
}
