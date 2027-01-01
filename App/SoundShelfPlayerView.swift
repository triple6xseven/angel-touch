// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// A single transport in the library's bottom safe-area inset. The width
/// comes from this pane, including in Split View and a resized iPad window.
@MainActor
struct SoundShelfPlayerView: View {
    @ObservedObject var player: SoundShelfPlayer
    let previous: (() -> Void)?
    let next: (() -> Void)?
    let onStop: (() -> Void)?

    @Environment(\.editorPalette) private var palette
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var minimized = false
    @State private var width: LayoutWidth = .regular

    private enum LayoutWidth: Equatable, Sendable { case narrow, regular, wide }

    init(player: SoundShelfPlayer, previous: (() -> Void)?, next: (() -> Void)?, onStop: (() -> Void)? = nil) {
        self.player = player
        self.previous = previous
        self.next = next
        self.onStop = onStop
    }

    var body: some View {
        let owner = player.id
        VStack(spacing: 0) {
            if minimized {
                HStack(spacing: 2) {
                    playButton
                    VStack(alignment: .leading, spacing: 1) {
                        title
                        position(compact: true)
                    }
                    resizeButton
                    closeButton
                }
            } else if width == .wide && !textSize.isAccessibilitySize {
                HStack(spacing: 3) {
                    heading
                    transport
                    Divider().frame(height: 22).padding(.horizontal, 4)
                    marks
                    resizeButton
                    closeButton
                }
                position(compact: false)
            } else {
                if width == .narrow || textSize.isAccessibilitySize {
                    heading
                    HStack(spacing: 1) {
                        marks
                        Spacer(minLength: 0)
                        resizeButton
                        closeButton
                    }
                } else {
                    HStack(spacing: 1) {
                        heading
                        marks
                        resizeButton
                        closeButton
                    }
                }
                position(compact: false)
                if width == .narrow {
                    // Keep the most-used controls in view in the smallest pane.
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) { jumps; loopButton; previousButton; nextButton }
                    }
                } else {
                    transport
                }
            }
            if let issue = player.issue {
                Text(issue).font(.footnote).foregroundStyle(palette.lavender)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sound.player.error")
            }
        }
        .padding(.horizontal, width == .narrow ? 4 : 8).padding(.vertical, 5)
        .frame(maxWidth: 1_040)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(palette.hairline).allowsHitTesting(false)
        }
        .onGeometryChange(for: LayoutWidth.self) { proxy in
            if proxy.size.width < 300 { return .narrow }
            return proxy.size.width >= 700 ? .wide : .regular
        } action: { width = $0 }
        .padding(4)
        .onChange(of: scene) { _, value in if value != .active { player.pause() } }
        .onDisappear { if owner == player.id { player.pause() } }
    }

    private var title: some View {
        Text(verbatim: player.title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("sound.player.title")
            .help(player.title)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            title
            if let a = player.audition?.pointA {
                let b = player.audition?.region.map { soundTime($0.upperBound) } ?? "…"
                Text(verbatim: "A \(soundTime(a))  ·  B \(b)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.lavender)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sound.player.region")
            }
        }
        .padding(.leading, 6)
    }

    @ViewBuilder private func position(compact: Bool) -> some View {
        if let id = player.id, player.duration > 0 {
            SoundShelfScrubber(player: player, source: id, compact: compact).id(id)
        }
    }

    private var transport: some View {
        HStack(spacing: 1) {
            previousButton
            Spacer(minLength: 0)
            jumps
            Spacer(minLength: 0)
            nextButton
            loopButton
        }
        .frame(maxWidth: width == .wide ? 316 : .infinity)
    }

    @ViewBuilder private var jumps: some View {
        icon("gobackward.5", "Back 5 seconds", "back") { player.seek(to: player.position - 5) }
        playButton
        icon("goforward.5", "Forward 5 seconds", "forward") { player.seek(to: player.position + 5) }
    }

    private var previousButton: some View {
        icon("backward.end.fill", "Previous sound", "previous") { previous?() }
            .disabled(previous == nil)
    }

    private var nextButton: some View {
        icon("forward.end.fill", "Next sound", "next") { next?() }
            .disabled(next == nil)
    }

    private var playButton: some View {
        Button(action: player.togglePlayback) {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .font(.headline).foregroundStyle(palette.ground)
                .frame(width: 40, height: 40)
                .background(palette.mint, in: Circle())
                .frame(width: 46, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(soundText(player.isPlaying ? "Pause sound" : "Play sound"))
        .accessibilityValue(soundText(player.isPlaying ? "Playing" : "Paused"))
        .accessibilityIdentifier("sound.player.toggle")
        .help(soundText(player.isPlaying ? "Pause sound" : "Play sound"))
    }

    private var loopButton: some View {
        let active = player.audition?.isRepeating == true
        let label = active ? (player.audition?.region == nil ? "Repeat sound" : "Repeat A–B") : "Repeat off"
        return icon(active ? "repeat.circle.fill" : "repeat", "Toggle repeat", "loop", action: player.toggleRepeat)
            .foregroundStyle(active ? palette.mint : Color.secondary)
            .accessibilityValue(soundText(label))
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private var marks: some View {
        let needsB = player.audition?.pointA != nil && player.audition?.region == nil
        Button {
            if needsB { player.markB() } else { player.markA() }
        } label: {
            Text(verbatim: needsB ? "B" : "A")
                .font(.callout.monospaced().bold()).foregroundStyle(palette.lavender)
                .frame(width: 34, height: 32)
                .background(palette.lavender.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
                .frame(width: 46, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityIdentifier(needsB ? "sound.player.markB" : "sound.player.markA")
        .accessibilityLabel(soundText(needsB ? "Set point B" : "Set point A"))
        .help(soundText(needsB ? "Set point B" : "Set point A"))
        if player.audition?.pointA != nil {
            icon("xmark.circle", "Clear A–B", "clear", action: player.clearMarks)
                .foregroundStyle(palette.lavender)
        }
    }

    private var resizeButton: some View {
        icon(minimized ? "chevron.up" : "chevron.down",
             minimized ? "Expand player" : "Minimize player", minimized ? "expand" : "collapse") {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { minimized.toggle() }
        }
    }

    private var closeButton: some View {
        icon("xmark", "Close player", "close") { onStop?(); player.stop() }
    }

    private func icon(_ symbol: String, _ key: String, _ identifier: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.weight(.medium))
                .frame(width: 46, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help(soundText(key))
        .accessibilityLabel(soundText(key))
        .accessibilityIdentifier("sound.player." + identifier)
    }
}

/// Keep time-driven rendering and the transient drag position in this leaf.
@MainActor
private struct SoundShelfScrubber: View {
    @ObservedObject var player: SoundShelfPlayer
    let source: UUID
    let compact: Bool
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var drag: Double?
    @State private var scrubbing = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.125, paused: !player.isPlaying || scrubbing)) { _ in
            let time = drag ?? player.position
            let total = player.duration
            if compact {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(soundTime(time)) / \(soundTime(total))")
                        .lineLimit(1).accessibilityIdentifier("sound.player.time")
                    ProgressView(value: time, total: max(0.001, total))
                        .tint(palette.mint).accessibilityHidden(true)
                }
            } else if textSize.isAccessibilitySize {
                VStack(spacing: 0) {
                    HStack {
                        elapsed(time)
                        Spacer(minLength: 0)
                        Text(verbatim: soundTime(total))
                    }
                    slider(time: time, total: total)
                }
            } else {
                HStack(spacing: 8) {
                    elapsed(time)
                    slider(time: time, total: total)
                    Text(verbatim: soundTime(total))
                }
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, compact ? 0 : 6)
    }

    private func elapsed(_ time: Double) -> some View {
        Text(verbatim: soundTime(time)).foregroundStyle(palette.mint)
            .accessibilityIdentifier("sound.player.time")
    }

    private func slider(time: Double, total: Double) -> some View {
        Slider(value: Binding(get: { time }, set: { value in
            guard player.id == source else { return }
            if scrubbing { drag = value } else { player.seek(to: value) }
        }), in: 0...max(0.001, total), onEditingChanged: { editing in
            scrubbing = editing
            if !editing {
                let value = drag
                drag = nil
                if let value, player.id == source { player.seek(to: value) }
            }
        })
        .tint(palette.mint)
        .frame(minHeight: 44)
        .accessibilityLabel(soundText("Playback position"))
        .accessibilityValue(Text(verbatim: soundTime(time)))
        .accessibilityIdentifier("sound.player.seek")
    }
}

private func soundTime(_ seconds: Double) -> String {
    let ticks = seconds.isFinite ? Int(min(1e14, max(0, seconds) * 10)) : 0
    let whole = ticks / 10
    let minutes = whole / 60
    let second = String(format: "%02d", whole % 60)
    if minutes < 60 { return "\(minutes):\(second).\(ticks % 10)" }
    let minute = String(format: "%02d", minutes % 60)
    return "\(minutes / 60):\(minute):\(second).\(ticks % 10)"
}
