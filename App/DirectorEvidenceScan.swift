// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import EditingCore

struct DirectorScanOptions: Equatable, Sendable {
    var beats = true
    var gameEvents = false // explicit opt-in; separate higher-resolution OCR pass
}

struct DirectorScanSnapshot: Sendable {
    let sourceClip: Clip
    let asset: MediaAsset
    let sourceKey: EvidenceCache.Key
    let options: DirectorScanOptions
    let evidence: DirectorEvidence
    let audioPasses: Int
    let videoPasses: Int
    let ocrPasses: Int
    let speechPasses: Int // explicitly completed local recognition jobs
    let reusedLegacyAudio: Bool
    let notes: [String]
}

enum DirectorScanIssue: LocalizedError {
    case unsupported, changed, invalid, incompleteVideo
    var errorDescription: String? {
        switch self {
        case .unsupported: return "Director needs a forward normal-speed video range of at most 15 minutes."
        case .changed: return "The selected source changed. Scan it again."
        case .invalid: return "The media evidence could not be validated."
        case .incompleteVideo: return "The selected range includes time without a video track. Trim to a continuous picture range and try again."
        }
    }
}

/// One explicit analysis job; all modes consume its immutable snapshot.
/// Existing native PCM, motion and OCR adapters are reused. Beat mode derives
/// coarse RMS from the same complete 20ms PCM bins; no second audio pass.
/// The optional high-resolution OCR adapter is a separate, disclosed pass.
@MainActor
enum DirectorEvidenceScan {
    static func scan(asset: MediaAsset, clip: Clip, options: DirectorScanOptions,
                     progress: MediaScanProgressSink? = nil) async throws -> DirectorScanSnapshot {
        guard let scope = DirectorScope(asset: asset, clip: clip),
              let url = try? MediaPipeline.mediaURL(for: asset),
              let key = EvidenceCache.key(for: url, assetID: asset.id, startTicks: scope.range.start,
                                          durationTicks: scope.range.duration) else { throw DirectorScanIssue.unsupported }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await collect(asset: asset, clip: clip, scope: scope, url: url, key: key,
                              options: options, progress: progress)
        }
        let result = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard current(asset: asset, clip: clip, key: key) else { throw DirectorScanIssue.changed }
        return result
    }

    /// Captions are editable metadata; changing them does not change the
    /// immutable video or the audio/visual observations already collected.
    /// Reproject just the caption channel if the exact file/range remains.
    static func replacingCaptions(in snapshot: DirectorScanSnapshot, asset: MediaAsset,
                                  clip: Clip, confirmedBinding: DirectorSpeechCaptionBinding? = nil) -> DirectorScanSnapshot? {
        let raw = asset.captionCues == nil && snapshot.asset.captionCues == nil ? snapshot.evidence.rawSpeech : nil
        return reproject(snapshot, asset: asset, clip: clip, raw: raw,
                         speechPasses: snapshot.speechPasses,
                         confirmedBinding: confirmedBinding ?? snapshot.evidence.confirmedSpeechBinding)
    }

    /// The caller explicitly requests a separate local speech extraction and
    /// recognition job. It reuses the already collected visual/PCM evidence,
    /// never mutates the selected asset or uploads the audio. Stored captions
    /// (even an explicitly empty list) are not eligible for replacement.
    static func recognizingSpeech(in snapshot: DirectorScanSnapshot, asset: MediaAsset,
                                  clip: Clip, localeIdentifier: String) async throws -> DirectorScanSnapshot {
        try Task.checkCancellation()
        guard asset == snapshot.asset, clip == snapshot.sourceClip,
              asset.captionCues == nil,
              current(asset: asset, clip: clip, key: snapshot.sourceKey) else { throw DirectorScanIssue.changed }
        let raw = try await SpeechTranscriber.transcribeDirector(asset: asset, clip: clip,
                                                                localeIdentifier: localeIdentifier)
        try Task.checkCancellation()
        guard let result = reproject(snapshot, asset: asset, clip: clip, raw: raw,
                                     speechPasses: snapshot.speechPasses + 1) else { throw DirectorScanIssue.changed }
        return result
    }

    private static let noSpeechNote = "No stored speech captions; speech remains unknown."
    private static let localSpeechNote = "Local final recognition segments protect their reported boundaries; gaps and precise word timing remain uncertain."
    private static let emptySpeechNote = "Local recognition returned no usable segments; speech remains unknown."
    private static let boundSpeechNote = "Stored captions kept; matching local segment timing still protects phrase continuity."

    private static func reproject(_ snapshot: DirectorScanSnapshot, asset: MediaAsset,
                                  clip: Clip, raw: DirectorSpeechEvidence?, speechPasses: Int,
                                  confirmedBinding: DirectorSpeechCaptionBinding? = nil) -> DirectorScanSnapshot? {
        guard clip == snapshot.sourceClip, asset.id == snapshot.asset.id,
              asset.filename == snapshot.asset.filename, asset.kind == snapshot.asset.kind,
              asset.durationTicks == snapshot.asset.durationTicks,
              current(asset: asset, clip: clip, key: snapshot.sourceKey),
              let scope = DirectorScope(asset: asset, clip: clip), scope == snapshot.evidence.scope,
              let evidence = DirectorEvidence(scope: scope, tape: snapshot.evidence.tape,
                                               captions: asset.captionCues, rawSpeech: raw,
                                               confirmedSpeechBinding: confirmedBinding,
                                               beats: snapshot.evidence.beats,
                                               discontinuities: snapshot.evidence.discontinuities,
                                               quality: snapshot.evidence.quality) else { return nil }
        var notes = snapshot.notes.filter { ![noSpeechNote, localSpeechNote, emptySpeechNote, boundSpeechNote].contains($0) }
        if evidence.confirmedSpeechBinding != nil {
            notes.append(boundSpeechNote)
        } else if let result = evidence.rawSpeech {
            notes.append(result.segments.isEmpty ? emptySpeechNote : localSpeechNote)
        } else if asset.captionCues?.isEmpty != false { notes.append(noSpeechNote) }
        return DirectorScanSnapshot(sourceClip: clip, asset: asset, sourceKey: snapshot.sourceKey,
                                    options: snapshot.options, evidence: evidence,
                                    audioPasses: snapshot.audioPasses, videoPasses: snapshot.videoPasses,
                                    ocrPasses: snapshot.ocrPasses, speechPasses: speechPasses,
                                    reusedLegacyAudio: snapshot.reusedLegacyAudio, notes: notes)
    }

    static func isCurrent(_ snapshot: DirectorScanSnapshot, project: Project) -> Bool {
        guard let clip = project.clips.first(where: { $0.id == snapshot.sourceClip.id }),
              let asset = project.assets.first(where: { $0.id == snapshot.asset.id }),
              clip == snapshot.sourceClip, asset == snapshot.asset else { return false }
        return current(asset: asset, clip: clip, key: snapshot.sourceKey)
    }

    private static func current(asset: MediaAsset, clip: Clip, key: EvidenceCache.Key) -> Bool {
        guard let url = try? MediaPipeline.mediaURL(for: asset) else { return false }
        return EvidenceCache.key(for: url, assetID: asset.id, startTicks: clip.sourceStartTicks,
                                 durationTicks: clip.sourceDurationTicks) == key
    }

    /// Admission uses the same first video track as VideoEvidence and
    /// MediaPipeline. Asset duration can instead be determined by a longer
    /// audio track; merely intersecting the video track would let Director
    /// propose or pin a source interval which exports without picture.
    /// A reported edit-list gap also cannot be treated as playable picture.
    nonisolated static func validatePictureRange(in source: AVAsset, start: CMTime, end: CMTime) async throws {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let actualDuration = try await source.load(.duration)
            guard start.isNumeric, end.isNumeric, start >= .zero, end > start,
                  actualDuration.isNumeric, actualDuration > .zero, end <= actualDuration,
                  let track = try await source.loadTracks(withMediaType: .video).first else {
                throw DirectorScanIssue.unsupported
            }
            let available = try await track.load(.timeRange)
            let availableEnd = CMTimeRangeGetEnd(available)
            guard available.isValid, available.start.isNumeric, availableEnd.isNumeric,
                  start >= available.start, end <= availableEnd else {
                throw DirectorScanIssue.incompleteVideo
            }
            try Task.checkCancellation()
            let segments = try await track.load(.segments)
            guard segments.count <= 30_000 else { throw DirectorScanIssue.incompleteVideo }
            if !segments.isEmpty {
                let requested = CMTimeRange(start: start, end: end)
                var intervals: [CMTimeRange] = []
                for segment in segments {
                    try Task.checkCancellation()
                    let portion = CMTimeRangeGetIntersection(requested, otherRange: segment.timeMapping.target)
                    guard portion.isValid, portion.start.isNumeric, portion.duration.isNumeric,
                          portion.duration > .zero else { continue }
                    guard !segment.isEmpty else { throw DirectorScanIssue.incompleteVideo }
                    intervals.append(portion)
                }
                var cursor = start
                for interval in intervals.sorted(by: { $0.start < $1.start }) {
                    guard interval.start <= cursor else { throw DirectorScanIssue.incompleteVideo }
                    cursor = max(cursor, CMTimeRangeGetEnd(interval))
                }
                guard cursor >= end else { throw DirectorScanIssue.incompleteVideo }
            }
            try Task.checkCancellation()
        }, onCancel: { source.cancelLoading() })
    }

    private nonisolated static func collect(asset: MediaAsset, clip: Clip, scope: DirectorScope,
                                            url: URL, key: EvidenceCache.Key, options: DirectorScanOptions,
                                            progress: MediaScanProgressSink?) async throws -> DirectorScanSnapshot {
        func verify() throws {
            try Task.checkCancellation()
            guard EvidenceCache.key(for: url, assetID: asset.id, startTicks: scope.range.start,
                                    durationTicks: scope.range.duration) == key else { throw DirectorScanIssue.changed }
        }
        try verify()
        let offset = Double(scope.range.start) / Double(Project.timescale)
        let duration = Double(scope.range.duration) / Double(Project.timescale)
        let start = CMTime(value: scope.range.start, timescale: Project.timescale)
        let end = CMTime(value: scope.range.end, timescale: Project.timescale)
        guard CMTimeCompare(CMTime(seconds: offset, preferredTimescale: 600_000), start) == 0,
              CMTimeCompare(CMTime(seconds: offset+duration, preferredTimescale: 600_000), end) == 0
        else { throw DirectorScanIssue.unsupported }
        // Refuse missing picture before spending time on the audio/visual
        // passes. Do not silently shorten the selected source or move it.
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try await validatePictureRange(in: source, start: start, end: end)
        try verify()
        var notes: [String] = []
        var audio: [HighlightSample] = [], beatTicks: [Int64] = []
        var audioPasses = 0, ocrPasses = 0, reusedAudio = false
        let useBeats = options.beats && duration <= 300
        if useBeats {
            audioPasses += 1
            do {
                let fine = try await AudioEvidence.beatSamples(url: url, start: offset, duration: duration, progress: progress)
                try verify()
                audio = DirectorAudioProjection.coarse(from: fine, durationTicks: scope.range.duration)
                let rhythm = BeatAnalyzer.analyze(samples: fine, duration: duration)
                beatTicks = rhythm.markers.compactMap { scope.tick($0.time) }
                if beatTicks.isEmpty { notes.append("No supported beat markers; rhythm remains unknown.") }
            } catch {
                try verify()
                notes.append("Audio/beat measurements unavailable.")
            }
        } else {
            if options.beats { notes.append("Beat analysis is unavailable above five minutes.") }
            // The old durable tape is exact for coarse audio but has no
            // scene/quality sidecar. Reuse its audio, not its missing cues.
            if let cached = await EvidenceCache.shared.load(key), cached.duration == duration,
               !cached.samples.isEmpty, cached.samples.allSatisfy({
                   $0.textEvidence == nil && !($0.audioRMS != nil && $0.sceneActivity != nil)
               }) {
                try verify()
                audio = cached.samples.compactMap { row in row.audioRMS.map { HighlightSample(time: row.time, audioRMS: $0) } }
                reusedAudio = true
            } else {
                audioPasses += 1
                do { audio = try await AudioEvidence.samples(url: url, start: offset, duration: duration, progress: progress) }
                catch { try verify(); notes.append("Audio measurements unavailable.") }
            }
        }
        try verify()
        let visual = try await VideoEvidence.directorTrace(url: url, start: offset, duration: duration, progress: progress)
        try verify()
        var text: [HighlightSample] = []
        if options.gameEvents {
            if duration <= 300 {
                ocrPasses += 1
                do { text = try await GameEventOCR.samples(url: url, start: offset, duration: duration, progress: progress) }
                catch { try verify(); notes.append("Game-event OCR unavailable.") }
            } else { notes.append("Game-event OCR is unavailable above five minutes.") }
        }
        if asset.captionCues?.isEmpty != false { notes.append("No stored speech captions; speech remains unknown.") }
        try verify()
        guard audio.allSatisfy({ $0.sceneActivity == nil && $0.textEvidence == nil }),
              visual.samples.allSatisfy({ $0.audioRMS == nil && $0.textEvidence == nil }),
              text.count <= 300, text.allSatisfy({ $0.audioRMS == nil && $0.sceneActivity == nil }),
              let tape = EvidenceTape(duration: duration, samples: audio + visual.samples + text)
        else { throw DirectorScanIssue.invalid }
        let quality = visual.frames.compactMap { frame in
            scope.tick(frame.time).flatMap { DirectorVisualSample(tick: $0, clippedLumaFraction: frame.clippedLumaFraction, lumaSpread: frame.lumaSpread) }
        }
        let boundaries = visual.discontinuities.compactMap { marker -> DirectorRange? in
            guard let before = scope.tick(marker.before), let after = scope.tick(marker.after) else { return nil }
            return DirectorRange(start: before, end: after)
        }
        guard let evidence = DirectorEvidence(scope: scope, tape: tape, captions: asset.captionCues,
                                               beats: beatTicks, discontinuities: boundaries, quality: quality)
        else { throw DirectorScanIssue.invalid }
        try verify()
        return DirectorScanSnapshot(sourceClip: clip, asset: asset, sourceKey: key, options: options,
                                    evidence: evidence, audioPasses: audioPasses, videoPasses: 1,
                                    ocrPasses: ocrPasses, speechPasses: 0, reusedLegacyAudio: reusedAudio, notes: notes)
    }
}
