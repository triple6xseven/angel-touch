// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Other controls in this scene can offer the same open/close action.
/// There is no global window, notification bus or second task controller.
struct ActivityDockControls {
    let count: Int
    let expanded: Bool
    let hidden: Bool
    let toggle: @MainActor () -> Void
    let hide: @MainActor () -> Void
}

private struct ActivityDockControlKey: EnvironmentKey {
    static let defaultValue: ActivityDockControls? = nil
}

extension EnvironmentValues {
    var activityDockControls: ActivityDockControls? {
        get { self[ActivityDockControlKey.self] }
        set { self[ActivityDockControlKey.self] = newValue }
    }
}

extension View {
    /// Mount after the root's safe-area background and before any blocking
    /// operation. Without work the content keeps its exact original geometry.
    @MainActor
    func activityDock(items: [ActivityDockItem], scope: UUID, blocked: Bool,
                      shortcut: KeyboardShortcut? = KeyboardShortcut("u", modifiers: [.command, .shift])) -> some View {
        modifier(ActivityDockHost(items: items, scope: scope, blocked: blocked, shortcut: shortcut))
    }
}

@MainActor
private struct ActivityDockHost: ViewModifier {
    let items: [ActivityDockItem]
    let scope: UUID
    let blocked: Bool
    let shortcut: KeyboardShortcut?
    @SceneStorage("angel.activity.hidden.v1") private var hidden = false
    @SceneStorage("angel.activity.anchor.v1") private var anchorName = ActivityDockLayout.Anchor.middleRight.rawValue
    @State private var expanded = false
    @State private var pinned: ActivityDockFeed.ID?
    @Environment(\.scenePhase) private var scene

    func body(content: Content) -> some View {
        let feed = ActivityDockFeed(scope: scope, items: items.map(\.signal), pinned: pinned)
        let visible = !blocked && !feed.items.isEmpty
        let control = ActivityDockControls(count: feed.items.count, expanded: expanded, hidden: hidden,
                                          toggle: toggle, hide: tuckAway)
        content
            .environment(\.activityDockControls, visible ? control : nil)
            .overlay {
                if visible, let id = feed.focus, let focus = items.last(where: { $0.id == id }) {
                    ActivityDock(feed: feed, entries: items, focus: focus, expanded: expanded, hidden: hidden,
                                 shortcut: shortcut, anchorName: $anchorName, pinned: $pinned,
                                 toggle: toggle, hide: tuckAway)
                        .id(scope)
                }
            }
            .onChange(of: scope) { _, _ in expanded = false; pinned = nil }
            .onChange(of: feed.items.map(\.id)) { _, active in
                if let pinned, !active.contains(pinned) { self.pinned = nil }
                if active.isEmpty { expanded = false }
            }
            .onChange(of: blocked) { _, value in if value { expanded = false } }
            .onChange(of: scene) { _, phase in if phase == .background { expanded = false } }
    }

    private func toggle() {
        guard !blocked, !items.isEmpty else { return }
        hidden = false
        expanded.toggle()
    }

    private func tuckAway() {
        expanded = false
        hidden = true
    }
}

@MainActor
private struct ActivityDock: View {
    typealias Anchor = ActivityDockLayout.Anchor
    typealias Mode = ActivityDockLayout.Mode
    let feed: ActivityDockFeed
    let entries: [ActivityDockItem]
    let focus: ActivityDockItem
    let expanded: Bool
    let hidden: Bool
    let shortcut: KeyboardShortcut?
    @Binding var anchorName: String
    @Binding var pinned: ActivityDockFeed.ID?
    let toggle: () -> Void
    let hide: () -> Void

    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.layoutDirection) private var direction
    @GestureState private var translation: CGSize = .zero
    @AccessibilityFocusState private var voiceFocus: Mode?

    private var mode: Mode { hidden ? .tab : expanded ? .panel : .mini }
    private var anchor: Anchor { Anchor(rawValue: anchorName) ?? .middleRight }
    private var accent: Color { focus.color(palette) }
    private var total: Int { feed.items.count }
    private var badge: String { actFormat("Tasks · %lld", Int64(total)) }
    private var attention: Color { feed.warnings > 0 ? .orange : accent }
    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.19) }

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let origin = direction == .rightToLeft ? insets.trailing : insets.leading
            let container = CGSize(width: proxy.size.width - insets.leading - insets.trailing,
                                   height: proxy.size.height - insets.top - insets.bottom)
            let dock = ActivityDockLayout(container: container, anchor: anchor, mode: mode,
                                          accessibility: typeSize.isAccessibilitySize)
            let frame = dock.dragged(by: translation)
            if frame.width > 0 && frame.height > 0 {
                surface(dock)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: origin + frame.midX, y: insets.top + frame.midY)
                    .animation(motion, value: anchor)
                    .animation(motion, value: mode)
                    .animation(motion, value: translation == .zero)
            }
        }
        .onChange(of: mode) { _, now in voiceFocus = now }
    }

    @ViewBuilder private func surface(_ dock: ActivityDockLayout) -> some View {
        switch mode {
        case .tab:
            restoreTab
                .simultaneousGesture(move(dock))
                .contextMenu { positionActions }
        case .mini:
            mini(text: dock.frame.width >= 220)
                .background { plate(radius: 25) }
                .simultaneousGesture(move(dock))
                .contextMenu {
                    Button(actText("Show all tasks"), systemImage: "square.stack.3d.up", action: toggle)
                    if total > 1 {
                        Button(actText("Next task"), systemImage: "arrow.triangle.2.circlepath", action: next)
                    }
                    Menu(actText("Move widget"), systemImage: "arrow.up.and.down.and.arrow.left.and.right") {
                        positionActions
                    }
                    Button(actText("Hide widget"), systemImage: "eye.slash", action: hide)
                }
        case .panel:
            panel(dock)
        }
    }

    /// The activity UI is gone. Keep a small, draggable edge affordance with
    /// a full-size invisible hit rectangle, even with no attached keyboard.
    private var restoreTab: some View {
        let left = anchor == .topLeft || anchor == .middleLeft || anchor == .bottomLeft
        return Button(action: toggle) {
            VStack(spacing: 4) {
                Circle().fill(attention).frame(width: 6, height: 6)
                Image(systemName: left ? "chevron.right" : "chevron.left")
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
            }
            .frame(width: 17, height: 37)
            .background { plate(radius: 9) }
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: left != (direction == .rightToLeft) ? .leading : .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .keyboardShortcut(shortcut)
        .accessibilityLabel(actText("Show widget"))
        .accessibilityValue(badge + " · " + focus.title)
        .accessibilityHint(actText("Open tasks without leaving your current screen."))
        .accessibilityIdentifier("activity.restore")
        .accessibilityFocused($voiceFocus, equals: .tab)
        .help(actText("Show widget"))
    }

    private func mini(text: Bool) -> some View {
        HStack(spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    ActivityGlyph(item: focus).frame(width: 46, height: 46)
                    if text {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(focus.title).font(.subheadline.weight(.semibold))
                            Text(summary).font(.caption.monospacedDigit()).foregroundStyle(accent)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                    }
                }
                .padding(.leading, text ? 2 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Capsule())
                .overlay(alignment: .topTrailing) {
                    if !text && total > 1 {
                        Text(verbatim: String(total)).font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                            .frame(width: 17, height: 17).background(attention, in: Circle())
                            .accessibilityHidden(true)
                    }
                }
            }
            .keyboardShortcut(shortcut)
            .accessibilityLabel(actText("Show all tasks"))
            .accessibilityValue([badge, focus.title, summary].joined(separator: " · "))
            .accessibilityIdentifier("activity.open")
            .accessibilityFocused($voiceFocus, equals: .mini)
            .help([focus.title, summary].joined(separator: " · "))
            .hoverEffect(.highlight)
            if text {
                if total > 1 {
                    Button(action: next) {
                        Text(verbatim: String(total)).font(.system(size: 13, weight: .bold).monospacedDigit())
                            .foregroundStyle(attention).frame(width: 26, height: 26)
                            .background(attention.opacity(0.14), in: Circle())
                            .frame(width: 44, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel(actText("Next task"))
                    .accessibilityValue(badge)
                    .accessibilityIdentifier("activity.next")
                    .help(actText("Next task"))
                    .hoverEffect(.highlight)
                }
                icon("eye.slash", "Hide widget", "hide", action: hide)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private var summary: String {
        if focus.signal.count != nil || focus.detail.isEmpty || focus.signal.phase == .working {
            return focus.label
        }
        return focus.detail
    }

    private func panel(_ dock: ActivityDockLayout) -> some View {
        let width = dock.frame.width
        let compact = width < 310 || typeSize.isAccessibilitySize
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Menu { positionActions } label: {
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        .font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                        .frame(width: 46, height: 46).contentShape(Rectangle())
                }
                .accessibilityLabel(actText("Move widget"))
                .accessibilityValue(name(anchor))
                .accessibilityIdentifier("activity.move")
                .help(actText("Drag the header or choose a position"))
                if width > 205 {
                    Text(compact ? String(total) : badge)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .lineLimit(1).foregroundStyle(.white)
                        .accessibilityLabel(badge)
                        .accessibilityIdentifier("activity.count")
                }
                Spacer(minLength: 0)
                icon("chevron.down", "Minimize widget", "minimize", action: toggle)
                    .keyboardShortcut(shortcut)
                    .accessibilityFocused($voiceFocus, equals: .panel)
                icon("eye.slash", "Hide widget", "hide", action: hide)
            }
            .padding(.horizontal, width >= 176 ? 6 : 0)
            .frame(height: 48)
            .contentShape(Rectangle())
            .simultaneousGesture(move(dock))
            .accessibilityAction(.escape, toggle)
            Rectangle().fill(palette.hairline).frame(height: 1)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(feed.items) { signal in
                            if let entry = entries.last(where: { $0.id == signal.id }) {
                                ActivityDockRow(item: entry, selected: focus.id == signal.id,
                                                compact: compact, canFocus: total > 1,
                                                bringForward: { pinned = signal.id; toggle() },
                                                run: { action in
                                    guard feed.accepts(signal.id, from: feed.scope) else { return }
                                    if !action.confirm { toggle() }
                                    action.perform()
                                })
                                .id(signal.id)
                            }
                        }
                    }
                    .padding(9)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear { if let pinned { reader.scrollTo(pinned, anchor: .top) } }
                .accessibilityIdentifier("activity.list")
            }
        }
        .frame(width: dock.frame.width, height: dock.frame.height)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .background { plate(radius: 22) }
        .buttonStyle(.plain)
        .accessibilityAction(.escape, toggle)
    }

    private func plate(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return shape.fill(palette.ground.opacity(opaque ? 1 : 0.95))
            .background { if !opaque { shape.fill(.ultraThinMaterial) } }
            .overlay {
                shape.fill(LinearGradient(colors: [accent.opacity(0.12), .clear, palette.lavender.opacity(0.04)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [accent.opacity(0.54), palette.hairline, palette.hairline],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .shadow(color: .black.opacity(0.36), radius: 11, x: 0, y: 4)
    }

    private func icon(_ symbol: String, _ key: String, _ id: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.84))
                .frame(width: 46, height: 46).contentShape(Rectangle())
        }
        .accessibilityLabel(actText(key))
        .accessibilityIdentifier("activity." + id)
        .help(actText(key))
        .hoverEffect(.highlight)
    }

    private func next() { pinned = feed.next(after: focus.id) }

    private func move(_ dock: ActivityDockLayout) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($translation) { value, state, transaction in
                transaction.animation = nil
                state = value.translation
            }
            .onEnded { value in anchorName = dock.snapped(after: value.translation).rawValue }
    }

    @ViewBuilder private var positionActions: some View {
        ForEach(Anchor.allCases, id: \.self) { position in
            Button { anchorName = position.rawValue } label: {
                if position == anchor { Label(name(position), systemImage: "checkmark") }
                else { Text(name(position)) }
            }
            .accessibilityIdentifier("activity.position." + position.rawValue)
        }
    }

    private func name(_ value: Anchor) -> String {
        switch value {
        case .topLeft: actText("Top left")
        case .topRight: actText("Top right")
        case .middleLeft: actText("Middle left")
        case .middleRight: actText("Middle right")
        case .bottomLeft: actText("Bottom left")
        case .bottomRight: actText("Bottom right")
        }
    }
}
