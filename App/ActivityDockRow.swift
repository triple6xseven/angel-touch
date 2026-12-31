// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

@MainActor
struct ActivityGlyph: View {
    let item: ActivityDockItem
    @Environment(\.editorPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color = item.color(palette)
        ZStack {
            Circle().fill(color.opacity(0.10)).frame(width: 34, height: 34)
            if let count = item.signal.count {
                Circle().strokeBorder(color.opacity(0.24), lineWidth: 2)
                    .frame(width: 35, height: 35)
                Circle().trim(from: 0, to: CGFloat(count.fraction))
                    .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90)).frame(width: 33, height: 33)
                    .animation(reduceMotion ? nil : .linear(duration: 0.18), value: count.fraction)
            }
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(color)
                .symbolRenderingMode(.hierarchical)
            if item.signal.phase == .working && item.signal.count == nil {
                if reduceMotion {
                    Circle().strokeBorder(color, style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                        .frame(width: 37, height: 37)
                } else {
                    ProgressView().controlSize(.mini).tint(color)
                        .padding(3).background(palette.ground, in: Circle()).offset(x: 13, y: 12)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var icon: String {
        switch item.signal.phase {
        case .warning: "exclamationmark.triangle.fill"
        case .paused: "pause.fill"
        default: item.symbol
        }
    }
}

@MainActor
struct ActivityDockRow: View {
    let item: ActivityDockItem
    let selected: Bool
    let compact: Bool
    let canFocus: Bool
    let bringForward: () -> Void
    let run: (ActivityDockItem.Action) -> Void
    @State private var confirming: Choice?
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    /// A confirmation is tied to this row's live identity. If the task
    /// disappears or is replaced, SwiftUI discards the entire row.
    private enum Choice: String, Identifiable {
        case primary, secondary
        var id: String { rawValue }
    }
    private var color: Color { item.color(palette) }
    private var route: String { item.id.slot.rawValue }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                if !compact { ActivityGlyph(item: item).frame(width: 38, height: 42) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(item.label).font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("activity.title." + route)
                if canFocus && !typeSize.isAccessibilitySize {
                    Button(action: bringForward) {
                        Image(systemName: selected ? "pin.fill" : "pin")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(selected ? color : Color.secondary)
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel(actText("Show in mini widget"))
                    .accessibilityValue(item.title)
                    .accessibilityIdentifier("activity.pin." + route)
                    .hoverEffect(.highlight)
                    .help(actText("Show in mini widget"))
                }
            }
            if !item.detail.isEmpty {
                Text(verbatim: item.detail).textSelection(.enabled)
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("activity.detail." + route)
            }
            if let count = item.signal.count {
                ProgressView(value: count.fraction).tint(color).accessibilityHidden(true)
            }
            if let primary = item.primary {
                let layout = compact ? AnyLayout(VStackLayout(spacing: 5)) : AnyLayout(HStackLayout(spacing: 6))
                layout {
                    action(primary, side: .primary)
                    if let second = item.secondary { action(second, side: .secondary) }
                }
            }
            if canFocus && typeSize.isAccessibilitySize {
                Button(action: bringForward) {
                    Label(actText("Show in mini widget"), systemImage: "pin").frame(minHeight: 44)
                }
                .accessibilityIdentifier("activity.pin." + route)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(selected ? palette.raised : palette.panel, in: RoundedRectangle(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15).strokeBorder(selected ? color.opacity(0.4) : palette.hairline)
                .allowsHitTesting(false)
        }
        .onChange(of: item.signal.phase) { _, _ in confirming = nil }
        .alert(item.title, isPresented: Binding(get: { confirming != nil },
                                                set: { if !$0 { confirming = nil } }),
               presenting: confirming) { side in
            if let choice = side == .primary ? item.primary : item.secondary, choice.confirm {
                Button(choice.title, role: .destructive) { run(choice) }
            }
            Button(actText("Keep task"), role: .cancel) {}
        } message: { _ in
            Text(actText("Hiding the widget keeps this task. Confirm only if you want to stop or discard it."))
        }
    }

    private func action(_ action: ActivityDockItem.Action, side: Choice) -> some View {
        let primary = side == .primary && !action.confirm
        return Button {
            if action.confirm { confirming = side }
            else { run(action) }
        } label: {
            Label(action.title, systemImage: action.symbol)
                .font(.footnote.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(primary ? palette.ground : action.confirm ? Color.orange : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, 5)
                .background(primary ? color : palette.ground.opacity(0.68), in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("activity." + side.rawValue + "." + route)
        .hoverEffect(.highlight)
    }
}
