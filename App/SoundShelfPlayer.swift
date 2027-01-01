// SPDX-License-Identifier: MIT
import Combine
import UIKit
@preconcurrency import AVFoundation
import EditingCore

/// Foreground audition of one staged library file. Owns no project, playback
/// session, background entitlement or remote commands.
@MainActor
final class SoundShelfPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    private struct Unavailable: LocalizedError {
        var errorDescription: String? { soundText("Could not play this local sound.") }
    }

    @Published private(set) var id: UUID?
    @Published private(set) var isPlaying = false
    @Published private(set) var title = ""
    @Published private(set) var audition: SoundAudition?
    @Published private(set) var issue: String?
    @Published private var parked = 0.0
    @Published private(set) var finishedTicket: SoundPlaylistPlayback.Ticket?
    @Published private(set) var interruptionEpoch = UUID()
    private var queueTicket: SoundPlaylistPlayback.Ticket?

    // A second library window can take over only on a user-initiated play.
    private static weak var active: SoundShelfPlayer?
    private var audio: AVAudioPlayer?
    private var boundary: Task<Void, Never>?
    private var events = Set<AnyCancellable>()

    override init() {
        super.init()
        let center = NotificationCenter.default
        let interrupted = center.publisher(for: AVAudioSession.interruptionNotification)
            .filter { note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber
                return type?.uintValue != AVAudioSession.InterruptionType.ended.rawValue
            }
        let disconnected = center.publisher(for: AVAudioSession.routeChangeNotification)
            .filter { note in
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber
                return reason?.uintValue == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            }
        Publishers.MergeMany([
            center.publisher(for: UIApplication.willResignActiveNotification).eraseToAnyPublisher(),
            center.publisher(for: UIApplication.didEnterBackgroundNotification).eraseToAnyPublisher(),
            interrupted.eraseToAnyPublisher(),
            center.publisher(for: AVAudioSession.mediaServicesWereResetNotification).eraseToAnyPublisher(),
            disconnected.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.interrupt() }
        .store(in: &events)
    }

    deinit { boundary?.cancel() }

    var duration: Double { audition?.duration ?? 0 }

    /// The small transport reads this on demand. No published playback clock
    /// invalidates the search results or the rest of the sound library.
    var position: Double {
        let value = isPlaying ? audio?.currentTime ?? parked : parked
        return value.isFinite ? min(duration, max(0, value)) : 0
    }

    func play(_ url: URL, id: UUID, title: String, matching previous: SoundAudition? = nil,
              at offset: Double = 0, autoplay: Bool = true,
              ticket: SoundPlaylistPlayback.Ticket? = nil, continuationOnly: Bool = false) throws {
        // Automatic continuation never takes playback away from a different
        // user-initiated player, even if the previous track just completed.
        if continuationOnly, let active = Self.active, active !== self { throw Unavailable() }
        stop()
        guard ticket == nil || ticket?.soundID == id else { throw Unavailable() }
        guard UIApplication.shared.applicationState == .active, url.isFileURL,
              url.host?.isEmpty != false || url.host == "localhost", !url.path.utf8.contains(0),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.isUbiquitousItem != true,
              let decoder = try? AVAudioPlayer(contentsOf: url),
              var plan = SoundAudition(duration: decoder.duration) else { throw Unavailable() }

        if let active = Self.active, active !== self { active.interrupt() }
        decoder.delegate = self
        if let previous {
            if let a = previous.pointA, plan.markA(at: a), let range = previous.region {
                _ = plan.markB(at: min(plan.duration, range.upperBound))
            }
            if plan.isRepeating != previous.isRepeating, previous.region == nil || plan.region != nil {
                plan.toggleRepeat()
            }
        }
        let start = plan.startPosition(from: offset)
        decoder.currentTime = start
        decoder.numberOfLoops = plan.repeatsWholeSound ? -1 : 0
        guard decoder.prepareToPlay(), !autoplay || decoder.play() else {
            decoder.delegate = nil
            decoder.stop()
            throw Unavailable()
        }
        audio = decoder
        audition = plan
        self.title = title
        self.id = id
        queueTicket = ticket
        parked = start
        isPlaying = autoplay
        if autoplay { Self.active = self; scheduleBoundary() }
    }

    func stop() {
        queueTicket = nil
        finishedTicket = nil
        boundary?.cancel()
        boundary = nil
        audio?.delegate = nil
        audio?.stop()
        audio = nil
        if Self.active === self { Self.active = nil }
        if id != nil { id = nil }
        if isPlaying { isPlaying = false }
        if parked != 0 { parked = 0 }
        if audition != nil { audition = nil }
        if !title.isEmpty { title = "" }
        if issue != nil { issue = nil }
    }

    func pause() {
        guard isPlaying else { return }
        boundary?.cancel()
        boundary = nil
        audio?.pause()
        parked = position
        isPlaying = false
        if Self.active === self { Self.active = nil }
    }

    private func interrupt() {
        queueTicket = nil
        interruptionEpoch = UUID()
        pause()
    }

    /// Detach an explicit listening run without stopping the current sound.
    func endPlaylist() { queueTicket = nil }

    func updateTitle(_ title: String, id: UUID) {
        if self.id == id, self.title != title { self.title = title }
    }

    func togglePlayback() {
        if isPlaying {
            pause()
            return
        }
        guard let audio, let plan = audition, UIApplication.shared.applicationState == .active else { return }
        if let active = Self.active, active !== self { active.interrupt() }
        audio.currentTime = plan.startPosition(from: parked)
        audio.numberOfLoops = plan.repeatsWholeSound ? -1 : 0
        guard audio.play() else { issue = soundText("Could not play this local sound."); return }
        issue = nil
        isPlaying = true
        Self.active = self
        scheduleBoundary()
    }

    func seek(to seconds: Double) {
        guard let audio, var plan = audition, let target = plan.seek(to: seconds) else { return }
        if issue != nil { issue = nil }
        if plan != audition { audition = plan }
        if target >= duration { pause() }
        if target < duration { audio.currentTime = target }
        if !isPlaying { parked = target }
        scheduleBoundary()
    }

    func toggleRepeat() {
        guard var plan = audition else { return }
        plan.toggleRepeat()
        audition = plan
        issue = nil
        if let region = plan.repeatedRegion, !region.contains(position) {
            seek(to: region.lowerBound)
        } else {
            scheduleBoundary()
        }
    }

    func markA() {
        guard var plan = audition else { return }
        guard plan.markA(at: position) else {
            issue = soundText("Choose A at least 0.1 seconds before the end.")
            return
        }
        issue = nil
        audition = plan
        scheduleBoundary()
    }

    func markB() {
        guard var plan = audition else { return }
        guard plan.markB(at: position), let start = plan.pointA else {
            issue = soundText("Choose B at least 0.1 seconds after A.")
            return
        }
        audition = plan
        seek(to: start)
    }

    func clearMarks() {
        issue = nil
        audition?.clear()
        scheduleBoundary()
    }

    /// Full-file repeat uses the decoder. A–B is a listening aid, not an
    /// export edit. Sleep until near B and consult the real decoder clock.
    private func scheduleBoundary() {
        boundary?.cancel()
        boundary = nil
        audio?.numberOfLoops = audition?.repeatsWholeSound == true ? -1 : 0
        guard isPlaying, audition?.repeatedRegion != nil else { return }
        boundary = Task { @MainActor [weak self] in
            while !Task.isCancelled, let delay = self?.checkBoundary() {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private func checkBoundary() -> Double? {
        guard isPlaying, let audio, let range = audition?.repeatedRegion else { return nil }
        guard UIApplication.shared.applicationState == .active else { pause(); return nil }
        let now = position
        if !range.contains(now) { audio.currentTime = range.lowerBound }
        return max(0.008, min(0.25, range.upperBound - position))
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self, weak player] in
            guard let self, let player, self.audio === player, self.isPlaying, !player.isPlaying else { return }
            self.pause()
            guard flag else { self.interrupt(); self.issue = soundText("Could not play this local sound."); return }
            self.parked = self.duration
            // B may be exactly the end. Single-sound repeat takes precedence.
            // A successful ordinary end is the only event a playlist may use.
            if self.audition?.isRepeating == true { self.togglePlayback() }
            else if let ticket = self.queueTicket {
                self.queueTicket = nil
                self.finishedTicket = ticket
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self, weak player] in
            guard let self, let player, self.audio === player else { return }
            self.interrupt()
            self.issue = soundText("Could not play this local sound.")
        }
    }
}
