// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Draw only the visible slice. Clipping also bounds the IN/OUT tint at 64x.
struct TimelineSelectionGuides: View {
    let viewport: TimelineViewport
    let lower: Double
    let upper: Double
    let session: TimelineEditSession

    var body: some View {
        Canvas { context, size in
            func x(_ tick: Int64) -> CGFloat { viewport.x(forTick: tick) - lower }
            if let range = session.range {
                let left = max(0, x(range.startTick))
                let right = min(size.width, x(range.endTick))
                if right > left {
                    let bounds = CGRect(x: left, y: 0, width: right - left, height: size.height)
                    context.fill(Path(bounds), with: .color(.mint.opacity(0.08)))
                }
            }

            for marker in session.markers {
                let point = x(marker.tick)
                guard point >= -9, point <= size.width + 9 else { continue }
                let line = CGRect(x: point - 0.75, y: 18, width: 1.5, height: size.height - 18)
                context.fill(Path(line), with: .color(marker.color.tint.opacity(0.65)))
                var pin = Path()
                pin.move(to: CGPoint(x: point - 5, y: 14))
                pin.addLine(to: CGPoint(x: point + 5, y: 14))
                pin.addLine(to: CGPoint(x: point, y: 21))
                pin.closeSubpath()
                context.fill(pin, with: .color(marker.color.tint))
            }
            for (label, tick) in [("IN", session.inTick), ("OUT", session.outTick)] {
                guard let tick else { continue }
                let position = x(tick)
                guard position >= 0, position <= size.width else { continue }
                let line = CGRect(x: max(0, min(position - 1, size.width - 2)), y: 0,
                                  width: 2, height: size.height)
                context.fill(Path(line), with: .color(.mint))
                let left = max(0, min(label == "IN" ? position : position - 28, size.width - 28))
                let tag = CGRect(x: left, y: 0, width: 28, height: 15)
                context.fill(Path(roundedRect: tag, cornerRadius: 3), with: .color(.mint))
                let text = Text(label).font(.system(size: 10, weight: .bold)).foregroundColor(.black)
                context.draw(text, at: CGPoint(x: tag.midX, y: tag.midY))
            }
        }
        .clipped()
    }
}
