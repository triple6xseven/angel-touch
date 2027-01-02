// SPDX-License-Identifier: MIT
import SwiftUI
import Foundation
@preconcurrency import AVFoundation
import Combine
import EditingCore

/// Tick arithmetic stays independent of the player's decode/seek machinery.
/// Endpoints remain exact even when a duration exceeds Double's integer range.
enum TransportTicks {
    static func clamp(_ tick: Int64, duration: Int64) -> Int64 {
        max(0, min(max(0, duration), tick))
    }

    static func fraction(_ tick: Int64, duration: Int64) -> Double {
        guard duration > 0 else { return 0 }
        return Double(clamp(tick, duration: duration)) / Double(duration)
    }

    static func tick(_ fraction: Double, duration: Int64) -> Int64? {
        guard duration > 0, fraction.isFinite else { return nil }
        if fraction <= 0 { return 0 }
        if fraction >= 1 { return duration }
        let proposed = (Double(duration) * fraction).rounded(.toNearestOrAwayFromZero)
        // Double(Int64.max) rounds to 2^63, which cannot be cast to Int64.
        guard proposed < Double(Int64.max), let value = Int64(exactly: proposed) else {
            return duration
        }
        return clamp(value, duration: duration)
    }

    static func offset(_ tick: Int64, by delta: Int64, duration: Int64) -> Int64 {
        let base = clamp(tick, duration: duration)
        let (next, overflow) = base.addingReportingOverflow(delta)
        return overflow ? (delta > 0 ? max(0, duration) : 0) : clamp(next, duration: duration)
    }

    static func fromPlayerTime(_ time: CMTime) -> Int64? {
        guard time.isNumeric else { return nil }
        let value = CMTimeConvertScale(time, timescale: Project.timescale, method: .roundTowardZero)
        return value.isNumeric ? max(0, value.value) : nil
    }

    static func label(_ tick: Int64) -> String {
        guard tick >= 0 else { return "–:––" }
        let scale = Int64(Project.timescale)
        let seconds = tick / scale
        let hundredth = (tick % scale) * 100 / scale
        if seconds >= 3600 {
            return String(format: "%lld:%02lld:%02lld.%02lld", seconds / 3600,
                          (seconds / 60) % 60, seconds % 60, hundredth)
        }
        return String(format: "%lld:%02lld.%02lld", seconds / 60, seconds % 60, hundredth)
    }
}

/// A playback failure is independent of AVPlayerItem.status. A ready item
/// can fail during compositor preroll or playback. Filter by the actual
/// current item after hopping to the main actor, never by stale URL or ID.
@MainActor
final class PreviewPlaybackFailureObserver {
    private weak var player: AVPlayer?
    private let onFailure: @MainActor @Sendable (AVPlayerItem) -> Void
    private var subscription: AnyCancellable?
    private var generation = UUID()

    init(player: AVPlayer, onFailure: @escaping @MainActor @Sendable (AVPlayerItem) -> Void) {
        self.player = player
        self.onFailure = onFailure
        bind(player.currentItem)
    }

    /// Register on the incoming exact item before installing it on the player.
    /// A notification posted for an unrelated future item must not become
    /// valid just because the main-actor callback happens after replacement.
    func bind(_ item: AVPlayerItem?) {
        subscription = nil
        let token = UUID()
        generation = token
        guard let item else { return }
        subscription = NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .sink { @Sendable [weak self, weak item] _ in
                Task { @MainActor [weak self, weak item] in
                    guard let self, let item, self.generation == token,
                          self.player?.currentItem === item else { return }
                    self.onFailure(item)
                }
            }
    }
}

/// One registration owns one AVPlayer observer token. Destroying it removes
/// the periodic observer and KVO registrations exactly once. Callbacks do not
/// own the view or its clock, so disappearing/replacing the transport cannot
/// leave a player → callback → owner reference cycle.
private final class TransportObservation {
    private let player: AVPlayer
    private let token: Any
    private let timeControl: NSKeyValueObservation
    private let item: NSKeyValueObservation

    init(player: AVPlayer, tick: @escaping @Sendable () -> Void,
         changed: @escaping @Sendable () -> Void) {
        self.player = player
        token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10),
                                               queue: .main) { _ in tick() }
        timeControl = player.observe(\.timeControlStatus, options: [.new]) { _, _ in changed() }
        item = player.observe(\.currentItem, options: [.new]) { _, _ in changed() }
    }

    deinit {
        timeControl.invalidate()
        item.invalidate()
        player.removeTimeObserver(token)
    }
}

@MainActor
private final class TransportClock: ObservableObject {
    struct Snapshot: Equatable {
        let tick: Int64?
        let itemID: ObjectIdentifier?
        let playing: Bool
        let canPlay: Bool
        let failed: Bool
    }

    @Published private(set) var snapshot = Snapshot(tick: nil, itemID: nil, playing: false, canPlay: false, failed:false)
    private weak var player: AVPlayer?
    private var observation: TransportObservation?
    private var itemStatus: NSKeyValueObservation?
    private var observedItemID: ObjectIdentifier?
    private var generation = UUID()
    private var lastPeriodicUpdate: TimeInterval = -.infinity
    private var trailingRefreshPending = false

    func attach(_ player: AVPlayer) {
        if self.player === player, observation != nil { refresh(); return }
        detach()
        self.player = player
        let generation = UUID()
        self.generation = generation
        refresh()
        let update: @Sendable (Bool) -> Void = { [weak self, weak player] periodic in
            Task { @MainActor in
                guard let self, let player, self.player === player, self.generation == generation else { return }
                if periodic { self.periodicRefresh(generation: generation) }
                else { self.refresh() }
            }
        }
        observation = TransportObservation(player: player, tick: { update(true) }, changed: { update(false) })
    }

    private func periodicRefresh(generation id: UUID) {
        guard generation == id, player != nil else { return }
        // Observer intervals are in MEDIA time; cap fast playback by wall
        // time as well. If the last event was a native-player seek while
        // paused, keep one trailing refresh so the new actual time cannot
        // stay stale merely because no further periodic event arrives.
        let now = ProcessInfo.processInfo.systemUptime
        let remaining = 0.1 - (now - lastPeriodicUpdate)
        if remaining <= 0 {
            lastPeriodicUpdate = now
            refresh()
            return
        }
        guard !trailingRefreshPending else { return }
        trailingRefreshPending = true
        let delay = UInt64((remaining * 1_000_000_000).rounded(.up))
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, self.generation == id else { return }
            self.trailingRefreshPending = false
            self.periodicRefresh(generation: id)
        }
    }

    func refresh() {
        if let player, let current = player.currentItem {
            let identity=ObjectIdentifier(current)
            if identity != observedItemID {
                itemStatus?.invalidate()
                observedItemID=identity
                let token=generation
                itemStatus=current.observe(\.status,options:[.new]) { [weak self] item,_ in
                    Task { @MainActor in
                        guard let self,self.generation==token,self.player?.currentItem === item else {return}
                        self.refresh()
                    }
                }
            }
            let next = Snapshot(tick: TransportTicks.fromPlayerTime(player.currentTime()),
                                itemID: identity,
                                playing: player.timeControlStatus != .paused,
                                canPlay: current.status != .failed,failed:current.status == .failed)
            if next != snapshot { snapshot = next }
        } else {
            itemStatus?.invalidate();itemStatus=nil;observedItemID=nil
            setEmpty()
        }
    }

    func detach() {
        generation = UUID()
        lastPeriodicUpdate = -.infinity
        trailingRefreshPending = false
        observation = nil
        itemStatus?.invalidate();itemStatus=nil;observedItemID=nil
        player = nil
        setEmpty()
    }

    private func setEmpty() {
        let empty = Snapshot(tick: nil, itemID: nil, playing: false, canPlay: false, failed:false)
        if empty != snapshot { snapshot = empty }
    }
}

/// Dedicated, localized editor transport. The player owns the actual playhead;
/// the slider holds a tentative position only while interacting and invokes the
/// project's exact-tick seek callback once. It never resumes playback for the
/// user after a seek or mutates project/history data.
@MainActor
struct EditorTransport: View {
    @Environment(\.editorPalette) private var palette
    let player: AVPlayer
    let durationTicks: Int64
    let seekPending: Bool
    let compact: Bool
    let playbackFailed: Bool
    let recoveringPreview: Bool
    let seek: (Int64) -> Void
    let retryPreview: (() -> Void)?
    let cancelRecovery: (() -> Void)?
    let play: (() -> Void)?
    let pause: (() -> Void)?
    let pendingPlay: Bool

    init(player: AVPlayer, durationTicks: Int64, seekPending: Bool,
         compact: Bool = false, playbackFailed: Bool = false, recoveringPreview: Bool = false,
         seek: @escaping (Int64) -> Void,
         retryPreview:(() -> Void)?=nil, cancelRecovery:(() -> Void)?=nil, play:(() -> Void)?=nil, pause:(() -> Void)?=nil, pendingPlay:Bool=false) {
        self.player = player
        self.durationTicks = durationTicks
        self.seekPending = seekPending
        self.compact = compact
        self.playbackFailed = playbackFailed
        self.recoveringPreview = recoveringPreview
        self.seek = seek
        self.retryPreview=retryPreview; self.cancelRecovery=cancelRecovery
        self.play=play;self.pause=pause;self.pendingPlay=pendingPlay
    }

    @StateObject private var clock = TransportClock()
    @State private var draftTick: Int64?
    @State private var draftItem: ObjectIdentifier?
    @State private var draftDuration: Int64?
    @State private var dragging = false
    @State private var discreteToken = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var actual: Int64? {
        clock.snapshot.tick.map { TransportTicks.clamp($0, duration: durationTicks) }
    }
    private var shown: Int64? { draftTick ?? actual }
    private var available: Bool { durationTicks > 0 && !playbackFailed && clock.snapshot.canPlay && clock.snapshot.itemID != nil }
    private var canSeek: Bool { available && !seekPending }
    private var interacting: Bool { dragging || draftTick != nil }
    private var controlsDisabled: Bool { !canSeek || interacting }
    private var atEnd: Bool { actual.map { $0 >= durationTicks && durationTicks > 0 } ?? false }

    var body: some View {
        Group {
            if clock.snapshot.failed || playbackFailed {
                VStack(alignment:.leading,spacing:4) {
                    Label("Video preview unavailable. Your project is saved.",systemImage:"exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                    if recoveringPreview {
                        ProgressView("Preparing preview")
                            .accessibilityIdentifier("preview.recovering")
                        if let cancelRecovery {
                            Button("Cancel preview repair",systemImage:"xmark",action:cancelRecovery)
                                .frame(minHeight:44).accessibilityIdentifier("preview.cancelRecovery")
                        }
                        if pendingPlay, let pause {
                            Button("Keep preview paused",systemImage:"pause.fill",action:pause)
                                .frame(minHeight:44).accessibilityIdentifier("preview.keepPaused")
                        }
                    } else if let retryPreview {
                        Button("Retry preview",systemImage:"arrow.clockwise",action:retryPreview)
                            .buttonStyle(.bordered).frame(minHeight:44)
                            .accessibilityIdentifier("preview.retry")
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            } else if compact && !typeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        playControl.frame(width: 48)
                        VStack(spacing: 0) {
                            timeReadout(compact: true)
                            scrubSlider
                        }.frame(minWidth: 110)
                        jumpMenu
                    }
                    VStack(spacing: 2) {
                        timeReadout(compact: true)
                        HStack(spacing: 5) {
                            playControl.frame(width: 48)
                            scrubSlider
                            jumpMenu
                        }
                    }
                }
            } else {
                VStack(spacing: 5) {
                    timeReadout(compact: false)
                    scrubSlider
                    ViewThatFits(in: .horizontal) {
                        buttonRow(includeEndpoints: true)
                        buttonRow(includeEndpoints: false)
                    }
                }
            }
        }.padding(.horizontal, 12).padding(.vertical, 7)
            .background(palette.panel)
            .transaction { if reduceMotion { $0.animation = nil } }
            .onAppear { if scenePhase == .active { clock.attach(player) } }
            .onDisappear { abandonDraft(); clock.detach() }
            .onChange(of: ObjectIdentifier(player)) { _, _ in
                abandonDraft()
                if scenePhase == .active { clock.attach(player) } else { clock.detach() }
            }
            .onChange(of: clock.snapshot.itemID) { _, _ in abandonDraft() }
            .onChange(of: durationTicks) { _, _ in abandonDraft(); clock.refresh() }
            .onChange(of: seekPending) { _, pending in
                if pending { abandonDraft() }
                clock.refresh()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { clock.attach(player) }
                else { abandonDraft(); clock.detach() }
            }
    }

    private func timeReadout(compact: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(shown.map(TransportTicks.label) ?? "–:––")
                .foregroundStyle(draftTick == nil ? Color.primary : palette.mint)
                .accessibilityLabel((draftTick == nil ? "Current time " : "Scrub target ") + (shown.map(TransportTicks.label) ?? "unavailable"))
            Spacer(minLength: 2)
            if seekPending {
                if compact {
                    Image(systemName: "clock").accessibilityLabel("Seeking")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text("Seeking…").font(.caption2).foregroundStyle(.secondary)
                }
            } else if draftTick != nil {
                if compact {
                    Image(systemName: "scope").accessibilityLabel("Scrub target")
                        .font(.caption2).foregroundStyle(palette.mint)
                } else {
                    Text("Scrub target").font(.caption2).foregroundStyle(palette.mint)
                }
            }
            Spacer(minLength: 2)
            Text(durationTicks > 0 ? TransportTicks.label(durationTicks) : "–:––")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Timeline duration " + (durationTicks > 0 ? TransportTicks.label(durationTicks) : "unavailable"))
        }.font(.caption.monospacedDigit().weight(.medium))
            .lineLimit(1).minimumScaleFactor(0.65)
    }

    private var scrubSlider: some View {
        Slider(value: scrubValue, in: 0...1, onEditingChanged: editingChanged)
            .tint(palette.mint)
            .frame(minHeight: 44)
            .disabled(!canSeek || actual == nil)
            .accessibilityLabel("Timeline playhead")
            .accessibilityValue(shown.map(TransportTicks.label) ?? "Unavailable")
            .accessibilityHint("Adjust by one second, or drag to choose an exact timeline position.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: jump(by: Int64(Project.timescale))
                case .decrement: jump(by: -Int64(Project.timescale))
                @unknown default: break
                }
            }
    }

    private var jumpMenu: some View {
        Menu {
            Button { move(to: 0) } label: { Label("Timeline start", systemImage: "backward.end") }
            Button { jump(by: -5 * Int64(Project.timescale)) } label: { Label("Back five seconds", systemImage: "gobackward.5") }
                .disabled(actual == nil)
            Button { jump(by: 5 * Int64(Project.timescale)) } label: { Label("Forward five seconds", systemImage: "goforward.5") }
                .disabled(actual == nil)
            Button { move(to: durationTicks) } label: { Label("Timeline end", systemImage: "forward.end") }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
        }.disabled(controlsDisabled).accessibilityLabel("Transport jump commands")
    }

    private var scrubValue: Binding<Double> {
        Binding(get: {
            TransportTicks.fraction(shown ?? 0, duration: durationTicks)
        }, set: { value in
            guard canSeek, actual != nil, let tick = TransportTicks.tick(value, duration: durationTicks) else { return }
            beginDraftIfNeeded()
            draftTick = tick
            if !dragging {
                // A discrete Slider adjustment (accessibility/keyboard/tap)
                // may not send an editing callback. Coalesce it briefly; if
                // a drag begins first its release is the sole commit instead.
                let token = UUID()
                discreteToken = token
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard discreteToken == token, !dragging else { return }
                    commitDraft()
                }
            }
        })
    }

    private func beginDraftIfNeeded() {
        guard draftTick == nil else { return }
        if let pause { pause() } else { player.pause() }
        clock.refresh()
        draftItem = clock.snapshot.itemID
        draftDuration = durationTicks
        draftTick = actual
    }

    private func editingChanged(_ editing: Bool) {
        if editing {
            guard canSeek, actual != nil else { return }
            discreteToken = UUID()
            dragging = true
            beginDraftIfNeeded()
        } else if interacting {
            commitDraft()
        }
    }

    private func abandonDraft() {
        discreteToken = UUID()
        dragging = false
        draftTick = nil
        draftItem = nil
        draftDuration = nil
    }

    private func commitDraft() {
        let proposed = draftTick
        let item = draftItem
        let duration = draftDuration
        abandonDraft()
        // A clip replacement, pending external seek or cancelled interaction
        // must never seek the new player's item with the old slider's value.
        guard canSeek, let proposed, let item, item == clock.snapshot.itemID,
              item == player.currentItem.map({ ObjectIdentifier($0) }), duration == durationTicks else { return }
        move(to: proposed)
    }

    private func move(to tick: Int64) {
        guard canSeek, let item = player.currentItem, item.status != .failed else { return }
        if let pause { pause() } else { player.pause() }
        clock.refresh()
        let target = TransportTicks.clamp(tick, duration: durationTicks)
        if actual != target { seek(target) }
    }

    private func jump(by step: Int64) {
        guard !controlsDisabled,
              let tick = TransportTicks.fromPlayerTime(player.currentTime()) else { return }
        move(to: TransportTicks.offset(tick, by: step, duration: durationTicks))
    }

    private func togglePlay() {
        guard !controlsDisabled, let item = player.currentItem, item.status != .failed else { return }
        if player.timeControlStatus != .paused {
            if let pause { pause() } else { player.pause() }
        } else if let tick = TransportTicks.fromPlayerTime(player.currentTime()), tick >= durationTicks {
            // Return to the start as an explicit action; do not queue an
            // automatic play behind an asynchronous project-controlled seek.
            move(to: 0)
        } else {
            if let play { play() } else { player.play() }
        }
        clock.refresh()
    }

    private func buttonRow(includeEndpoints: Bool) -> some View {
        HStack(spacing: 5) {
            if includeEndpoints {
                control("Go to timeline start", symbol: "backward.end") { move(to: 0) }
                    .disabled(controlsDisabled)
            }
            control("Back five seconds", symbol: "gobackward.5") { jump(by: -5 * Int64(Project.timescale)) }
                .disabled(controlsDisabled || actual == nil)
            playControl
            control("Forward five seconds", symbol: "goforward.5") { jump(by: 5 * Int64(Project.timescale)) }
                .disabled(controlsDisabled || actual == nil)
            if includeEndpoints {
                control("Go to timeline end", symbol: "forward.end") { move(to: durationTicks) }
                    .disabled(controlsDisabled)
            }
        }
    }

    private var playControl: some View {
        Button(action: togglePlay) {
            Image(systemName: clock.snapshot.playing ? "pause.fill" : atEnd ? "arrow.counterclockwise" : "play.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.black)
                .frame(minWidth: 48, maxWidth: .infinity, minHeight: 44)
                .background(palette.mint, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).disabled(controlsDisabled)
            .opacity(controlsDisabled ? 0.45 : 1)
            .accessibilityLabel(clock.snapshot.playing ? "Pause" : atEnd ? "Return to timeline start" : "Play")
            .accessibilityIdentifier("transport.playPause")
    }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).accessibilityLabel(title)
    }
}


#if DEBUG
@MainActor
enum TransportFailureQualification {
    static func run(validURL:URL) async throws -> String {
        let clock=TransportClock(),player=AVPlayer()
        let missing=FileManager.default.temporaryDirectory.appendingPathComponent("invalid-preview-"+UUID().uuidString+".mov")
        player.replaceCurrentItem(with:AVPlayerItem(url:missing))
        clock.attach(player)
        defer {clock.detach();player.pause();player.replaceCurrentItem(with:nil)}
        for _ in 0..<375 where !clock.snapshot.failed {try await Task.sleep(for:.milliseconds(40))}
        guard clock.snapshot.failed,!clock.snapshot.canPlay else {
            throw NSError(domain:"Angel.TransportFailure",code:1,userInfo:[NSLocalizedDescriptionKey:"Failed item status not observed"])
        }
        let failedID=clock.snapshot.itemID
        player.replaceCurrentItem(with:AVPlayerItem(url:validURL))
        for _ in 0..<375 where player.currentItem?.status != .readyToPlay || clock.snapshot.itemID == failedID || clock.snapshot.failed {
            try await Task.sleep(for:.milliseconds(40))
        }
        guard player.currentItem?.status == .readyToPlay,clock.snapshot.itemID != failedID,!clock.snapshot.failed,clock.snapshot.canPlay else {
            throw NSError(domain:"Angel.TransportFailure",code:2,userInfo:[NSLocalizedDescriptionKey:"New item did not clear failed status"])
        }
        // The actual Release failure notification was delivered while the
        // current item's status still allowed Play. Drive the documented
        // notification separately here, including a queued stale item and
        // an unrelated item. This is a deterministic notification test,
        // not an injected native compositor failure.
        guard let current = player.currentItem else { throw NSError(domain:"Angel.TransportFailure",code:3) }
        var received = 0
        let observer = PreviewPlaybackFailureObserver(player: player) { _ in received += 1 }
        let unrelated = AVPlayerItem(url: validURL)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: unrelated)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: current)
        observer.bind(unrelated)
        player.replaceCurrentItem(with: unrelated)
        try await Task.sleep(for:.milliseconds(150))
        guard received == 0 else { throw NSError(domain:"Angel.TransportFailure",code:4,userInfo:[NSLocalizedDescriptionKey:"A stale playback notice owned the current item."]) }
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: unrelated)
        for _ in 0..<50 where received == 0 { try await Task.sleep(for:.milliseconds(20)) }
        guard received == 1 else { throw NSError(domain:"Angel.TransportFailure",code:5,userInfo:[NSLocalizedDescriptionKey:"Current playback-to-end notification was not delivered exactly once."]) }
        withExtendedLifetime(observer) {}
        return "PREVIEW_ITEM_STATUS_V1: actual failed AVPlayerItem arrives asynchronously; new ready item clears failure and stale callbacks cannot own it. | PREVIEW_END_FAILURE_NOTICE_V1: deterministic current/stale/unrelated AVPlayerItem failed-to-play-to-end notification delivery; ready status alone is not a recovery verdict."
    }
}
#endif
