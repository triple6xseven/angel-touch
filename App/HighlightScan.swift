// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import EditingCore

private enum HighlightScanIssue: LocalizedError {
    case wrongAsset, invalidRange, tooLong, gameEventsTooLong, missingVideo, missingFile, reverse
    case sourceChanged, unverifiedSource, invalidEvidence
    var errorDescription: String? {
        switch self {
        case .wrongAsset: return "Select a recorded video to scan for highlights."
        case .invalidRange: return "The selected source range is invalid or no longer exists."
        case .tooLong: return "Highlight scanning is limited to 15 minutes at a time. Split the recording and select a shorter clip."
        case .gameEventsTooLong: return "Game-event text scanning is limited to 5 minutes at a time. Split the recording and select a shorter clip."
        case .missingVideo: return "The selected file has no video track."
        case .missingFile: return "The original recording is no longer available."
        case .reverse: return "Select a forward-playing clip to scan for highlights."
        case .sourceChanged: return "The recording changed during analysis. Try scanning it again."
        case .unverifiedSource: return "The staged recording could not be verified. Import it again before scanning."
        case .invalidEvidence: return "The recording's analysis data could not be validated."
        }
    }
}

/// Local, opt-in analysis of a selected source interval. One reusable tape
/// of native sound and motion observations feeds separate editing policies.
/// Game Events adds a fresh, separate on-device text scan only on request.
/// This is evidence of new onscreen event text, not a confirmed kill/score;
/// menus and unrelated simultaneous changes can also rank highly.
@MainActor
enum HighlightScan {
    struct ScanResult: Sendable {
        let suggestions: [HighlightSuggestion]
        /// True only when a validated sound/motion tape was loaded for this
        /// exact source key. Game Events text observations are always fresh.
        let cacheHit: Bool
        /// True when a full cache miss reused actual same-range motion-only
        /// measurements, while audio was freshly inspected.
        let reusedMotion: Bool
        /// Number of validated scalar observations passed to the policy,
        /// including the separate text observations for Game Events.
        let observationCount: Int
        let audioCount: Int
        let motionCount: Int
        let textCount: Int
        let sensitiveFallback: Bool
    }

    /// Retain the original highlight-only API for callers and diagnostics.
    static func scan(asset: MediaAsset, clip: Clip) async throws -> [HighlightSuggestion] {
        let result = try await suggest(asset: asset, clip: clip, profile: .highlights)
        return result.suggestions
    }

    /// Windows are in seconds RELATIVE TO clip.sourceStartTicks, not the
    /// underlying file start and not the clip's timeline position. All
    /// profiles produce proposed KEEP windows. For removeSilence, an empty
    /// result means no qualifying edit; the original clip stays intact.
    static func suggest(asset: MediaAsset, clip: Clip, profile: EditingProfile,
                        progress: MediaScanProgressSink? = nil) async throws -> ScanResult {
        guard asset.id == clip.assetID, asset.kind == .video else { throw HighlightScanIssue.wrongAsset }
        guard !clip.reversed else { throw HighlightScanIssue.reverse }
        let start = clip.sourceStartTicks
        let duration = clip.sourceDurationTicks
        guard start >= 0, duration > 0 else { throw HighlightScanIssue.invalidRange }
        let (end, overflow) = start.addingReportingOverflow(duration)
        guard !overflow, end <= asset.durationTicks else { throw HighlightScanIssue.invalidRange }
        if profile == .gameEvents, duration > Int64(Project.timescale) * 300 {
            throw HighlightScanIssue.gameEventsTooLong
        }
        guard duration <= Int64(Project.timescale) * 900 else { throw HighlightScanIssue.tooLong }

        let url = try MediaPipeline.mediaURL(for: asset)
        guard url.isFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true
        else { throw HighlightScanIssue.missingFile }

        try Task.checkCancellation()
        return try await collect(url: url, assetID: asset.id, start: start, duration: duration,
                                 end: end, profile: profile, progress: progress)
    }

    // Full media inspection and ranking stay off the UI actor. Sequential
    // collection avoids simultaneous decoder pressure on phones. Both
    // channels are collected even if one is unavailable: nil is not silence,
    // inactivity, or fabricated evidence.
    private nonisolated static func collect(url: URL, assetID: UUID, start: Int64, duration: Int64,
                                            end: Int64, profile: EditingProfile, progress: MediaScanProgressSink?) async throws -> ScanResult {
        try Task.checkCancellation()
        let requestedStart = CMTime(value: start, timescale: Project.timescale)
        let requestedEnd = CMTime(value: end, timescale: Project.timescale)
        let offset = requestedStart.seconds
        let seconds = CMTime(value: duration, timescale: Project.timescale).seconds
        // Native evidence adapters use seconds at a higher-resolution clock.
        // Confirm the conversion still denotes these exact project ticks
        // rather than silently rounding a pathological timestamp.
        let scanStart = CMTime(seconds: offset, preferredTimescale: 600_000)
        let scanEnd = CMTime(seconds: offset + seconds, preferredTimescale: 600_000)
        guard scanStart.isNumeric, scanEnd.isNumeric,
              CMTimeCompare(scanStart, requestedStart) == 0,
              CMTimeCompare(scanEnd, requestedEnd) == 0
        else { throw HighlightScanIssue.invalidRange }
        func currentKey() -> EvidenceCache.Key? {
            EvidenceCache.key(for: url, assetID: assetID, startTicks: start, durationTicks: duration)
        }
        guard let key = currentKey() else { throw HighlightScanIssue.unverifiedSource }
        func verifyUnchanged() throws {
            try Task.checkCancellation()
            guard currentKey() == key else { throw HighlightScanIssue.sourceChanged }
        }

        let admitted=await EvidenceCache.shared.scanAdmission()
        progress?(MediaScanProgress(title: "Checking source and local evidence"))
        try await validateSource(url: url, requestedEnd: requestedEnd)
        try verifyUnchanged()
        let cached = await EvidenceCache.shared.load(key,admitted:admitted)
        try verifyUnchanged()
        if profile == .motionPicks {
            // Use an already observed motion channel if it belongs to this
            // exact source and trim; otherwise decode only video, never audio/OCR.
            if let tape = cached, tape.duration == seconds, let rows = reusableSamples(tape),
               rows.contains(where: { $0.sceneActivity != nil }) {
                let motion = rows.filter { $0.sceneActivity != nil }
                try verifyUnchanged()
                return makeResult(from: tape, observations: motion, profile: profile, cacheHit: true)
            }
            if let tape = await EvidenceCache.shared.loadMotion(key,admitted:admitted), tape.duration == seconds {
                try verifyUnchanged()
                return makeResult(from: tape, observations: tape.samples, profile: profile, cacheHit: true)
            }
            let rows = try await VideoEvidence.samples(url: url, start: offset, duration: seconds, progress: progress)
            try verifyUnchanged()
            let motion = rows.map { HighlightSample(time: $0.time, sceneActivity: $0.sceneActivity) }
            guard let tape = EvidenceTape(duration: seconds, samples: motion) else {
                throw HighlightScanIssue.invalidEvidence
            }
            await EvidenceCache.shared.storeMotion(tape,for:key,admitted:admitted)
            do { try verifyUnchanged() }
            catch {
                if currentKey() != key { await EvidenceCache.shared.removeMotion(key,admitted:admitted) }
                throw error
            }
            return makeResult(from: tape, observations: motion, profile: profile, cacheHit: false)
        }
        let baseTape: EvidenceTape
        let baseObservations: [HighlightSample]
        let cacheHit: Bool
        var reusedMotion = false
        if let tape = cached, tape.duration == seconds,
           let observations = reusableSamples(tape) {
            baseTape = tape
            baseObservations = observations
            cacheHit = true
        } else {
            progress?(MediaScanProgress(title: "Analyzing source audio"))
            let audio = try await AudioEvidence.samples(url: url, start: offset, duration: seconds, progress: progress)
            try verifyUnchanged()
            let video: [HighlightSample]
            if let motion = await EvidenceCache.shared.loadMotion(key, admitted: admitted),
               let rows = motion.reusableMotionRows(exactDuration: seconds) {
                try verifyUnchanged()
                video = rows
                reusedMotion = true
                progress?(MediaScanProgress(title: "Reusing measured source motion"))
            } else {
                video = try await VideoEvidence.samples(url: url, start: offset, duration: seconds, progress: progress)
            }
            try verifyUnchanged()
            // Accept only the declared evidence channel from each native
            // adapter. Retain zero and unknown observations separately.
            let observations = audio.map { HighlightSample(time: $0.time, audioRMS: $0.audioRMS) } +
                               video.map { HighlightSample(time: $0.time, sceneActivity: $0.sceneActivity) }
            guard let tape = EvidenceTape(duration: seconds, samples: observations) else {
                throw HighlightScanIssue.invalidEvidence
            }
            baseTape = tape
            baseObservations = observations
            cacheHit = false
        }

        var observations = baseObservations
        if profile == .gameEvents {
            // Do not change the durable tape or its identity/version. The
            // optional OCR pass has no side effects on the other profiles and
            // always runs on exactly the same selected source interval.
            try verifyUnchanged()
            let text = try await GameEventOCR.samples(url: url, start: offset, duration: seconds, progress: progress)
            try verifyUnchanged()
            // The native adapter evaluates at most 300 bins in this profile.
            // Its temporal reducer must not produce more than one observation
            // per bin or inject an audio/motion channel.
            guard text.count <= 300, text.allSatisfy({ row in
                row.time.isFinite && row.time >= 0 && row.time < seconds &&
                row.audioRMS == nil && row.sceneActivity == nil &&
                (row.textEvidence.map { $0.isFinite && (0...1).contains($0) } ?? true)
            }) else { throw HighlightScanIssue.invalidEvidence }
            observations += text
        }
        try verifyUnchanged()
        progress?(MediaScanProgress(title: "Ranking and verifying results"))
        let result = makeResult(from: baseTape, observations: observations, profile: profile, cacheHit: cacheHit, reusedMotion: reusedMotion)
        // Never publish OCR rows, a partial sound/motion tape, or a result
        // from changed source identity. The cache's own cancellation guard
        // also runs immediately before its atomic publication.
        try verifyUnchanged()
        if !cacheHit {
            await EvidenceCache.shared.store(baseTape,for:key,admitted:admitted)
            do { try verifyUnchanged() }
            catch {
                // A source replacement racing the atomic cache write must
                // never leave a newly published stale entry intentionally.
                if currentKey() != key { await EvidenceCache.shared.remove(key,admitted:admitted) }
                throw error
            }
        }
        return result
    }

    private nonisolated static func reusableSamples(_ tape: EvidenceTape) -> [HighlightSample]? {
        let observations = tape.samples
        // Keep the existing sound/motion sampling version exact. An older
        // cached tape remains reusable, but structurally valid incompatible
        // rows (including OCR) cannot become base observations.
        guard !observations.isEmpty, observations.allSatisfy({
            $0.textEvidence == nil && !($0.audioRMS != nil && $0.sceneActivity != nil)
        }) else { return nil }
        return observations
    }

    private nonisolated static func makeResult(from tape: EvidenceTape, observations: [HighlightSample],
                                                profile: EditingProfile, cacheHit: Bool, reusedMotion: Bool = false) -> ScanResult {
        let suggestions: [HighlightSuggestion]
        var sensitiveFallback = false
        switch profile {
        case .highlights:
            let strict = HighlightRanker.suggestions(from: observations, duration: tape.duration, limit: 16)
            if strict.isEmpty {
                suggestions = HighlightRanker.suggestions(from: observations, duration: tape.duration, limit: 16, sensitive: true)
                sensitiveFallback = !suggestions.isEmpty
            } else { suggestions = strict }
        case .motionPicks:
            suggestions = MotionRanker.suggestions(from: observations, duration: tape.duration, limit: 16)
        case .removeSilence:
            suggestions = PacingPlanner.suggestions(from: tape)
        case .gameEvents:
            // Eligibility is evaluated before rank suppression. An unrelated
            // high-ranked sound/motion peak cannot hide a valid text event.
            suggestions = HighlightRanker.suggestions(from: observations, duration: tape.duration, limit: 16,
                                                       requiredEvidence: .eventText)
        }
        return ScanResult(suggestions: suggestions, cacheHit: cacheHit, reusedMotion: reusedMotion,
                          observationCount: observations.count,
                          audioCount: observations.filter { $0.audioRMS != nil }.count,
                          motionCount: observations.filter { $0.sceneActivity != nil }.count,
                          textCount: observations.filter { $0.textEvidence != nil }.count,
                          sensitiveFallback: sensitiveFallback)
    }

    private nonisolated static func validateSource(url: URL, requestedEnd: CMTime) async throws {
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let actualDuration = try await source.load(.duration)
            guard actualDuration.isNumeric, actualDuration > .zero, requestedEnd <= actualDuration
            else { throw HighlightScanIssue.invalidRange }
            try Task.checkCancellation()
            guard !(try await source.loadTracks(withMediaType: .video)).isEmpty else {
                throw HighlightScanIssue.missingVideo
            }
            try Task.checkCancellation()
        }, onCancel: { source.cancelLoading() })
    }
}
