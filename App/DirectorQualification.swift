// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import EditingCore

/// The existing native smoke owns this synthetic local video/PCM fixture.
/// Exercise the public proposal session (not mocked decoder output).
@MainActor
enum DirectorQualification {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Director qualification: " + detail }
    }
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(detail: message) }
    }
    private static func ms(_ elapsed: Duration) -> Int {
        let c = elapsed.components
        return Int((Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15).rounded())
    }

    /// A real AVFoundation edit list: picture [0,2) and [4,6),
    /// audio [0,8). The former total-duration + nonempty-track check
    /// admitted all requested ranges inside eight seconds. No additional
    /// image decode, export, Photos access or user media is needed here.
    private static func qualifyPictureCoverage(_ url: URL) async throws {
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        defer { withExtendedLifetime(source) {} }
        guard let picture = try await source.loadTracks(withMediaType: .video).first,
              let sound = try await source.loadTracks(withMediaType: .audio).first else {
            throw Failure(detail: "picture coverage fixture tracks missing")
        }
        let pictureRange = try await picture.load(.timeRange)
        let soundRange = try await sound.load(.timeRange)
        let composition = AVMutableComposition()
        guard let videoLane = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audioLane = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure(detail: "picture coverage fixture lanes missing")
        }
        func tick(_ seconds: Int64) -> CMTime { CMTime(value: seconds * 600, timescale: 600) }
        let two = tick(2), four = tick(4), eight = tick(8)
        let picturePiece = CMTimeRange(start: pictureRange.start, duration: two)
        try videoLane.insertTimeRange(picturePiece, of: picture, at: .zero)
        videoLane.insertEmptyTimeRange(CMTimeRange(start: two, duration: two))
        try videoLane.insertTimeRange(picturePiece, of: picture, at: four)
        try audioLane.insertTimeRange(CMTimeRange(start: soundRange.start, duration: eight), of: sound, at: .zero)
        let duration = try await composition.load(.duration)
        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        try require(duration == eight && videoTracks.count == 1, "old admission would not accept the counterexample")
        for (start, end) in [(0,2), (4,6), (1,2), (4,5)] as [(Int64,Int64)] {
            try await DirectorEvidenceScan.validatePictureRange(in: composition, start: tick(start), end: tick(end))
        }
        for (start, end) in [(0,8), (1,5), (2,4), (6,8), (0,3)] as [(Int64,Int64)] {
            do {
                try await DirectorEvidenceScan.validatePictureRange(in: composition, start: tick(start), end: tick(end))
                throw Failure(detail: "picture admission accepted missing range \(start)–\(end)s")
            } catch DirectorScanIssue.incompleteVideo {}
        }
    }

    static func run(asset: MediaAsset, clip: Clip, originalURL: URL, originalBytes: Data) async throws -> String {
        try await qualifyPictureCoverage(originalURL)
        try await DirectorDiscontinuityQualification.run()
        let project = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        let session = DirectorDraftSession()
        let clock = ContinuousClock()
        let scanStart = clock.now
        session.start(asset: asset, clip: clip, options: .init(beats: true, gameEvents: false))
        await session.awaitCurrentWork()
        let firstMS = ms(scanStart.duration(to: clock.now))
        guard let scan = session.snapshot, let first = session.draft, session.issue == nil else {
            throw Failure(detail: "native scan failed: " + (session.issue ?? "no draft"))
        }
        try require(session.scanCount == 1 && scan.audioPasses == 1 && scan.videoPasses == 1 &&
                    scan.ocrPasses == 0 && !scan.evidence.quality.isEmpty,
                    "expected one native visual pass, one beat/energy audio pass, no OCR")
        let start = scan.evidence.scope.range.start
        guard let genuine = DirectorRange(start: start + 6000, end: start + 7920) else {
            throw Failure(detail: "fixture event range")
        }
        let measured = scan.evidence.tape.samples
        let loud = measured.contains { (10.5...12.5).contains($0.time) && ($0.audioRMS ?? 0) > 0.3 }
        let quiet = measured.contains { (2...4).contains($0.time) && $0.audioRMS.map { $0 < 0.1 } == true }
        let motion = measured.contains { (10.5...12.5).contains($0.time) && ($0.sceneActivity ?? 0) > 0.05 }
        try require(loud && quiet && motion,
                    "fine PCM projection or visual baseline unavailable; notes=\(scan.notes.joined(separator: ", "))")
        let dual = first.alternatives.filter { $0.reasons.contains(.corroboratedActivity) }
        try require(!dual.isEmpty && dual.allSatisfy { genuine.contains($0.representativeTick) } &&
                    first.shots.contains { $0.reasons.contains(.corroboratedActivity) && genuine.contains($0.representativeTick) } &&
                    first.alternatives.allSatisfy { !$0.reasons.contains(.observedEventText) },
                    "known dual cue lost, single-cue false positive, or OCR event fabricated")
        let replanStart = clock.now
        session.choose(mode: .talkingVideo, budget: .seconds15)
        await session.awaitCurrentWork()
        try require(session.issue == nil && session.draft?.shots.isEmpty == true,
                    "audio-only evidence was invented as speech")
        session.choose(mode: .cinematicMusic, budget: .seconds30)
        await session.awaitCurrentWork()
        try require(session.issue == nil && session.draft?.shots.isEmpty == false,
                    "native visual observations did not produce cinematic proposals")
        session.choose(mode: .gamingHighlights, budget: .seconds30)
        await session.awaitCurrentWork()
        try require(session.draft == first && session.scanCount == 1 && session.planCount == 4,
                    "replan changed unchanged evidence or triggered another scan")
        guard let firstShot = first.shots.first else { throw Failure(detail: "no shot") }
        session.pin(firstShot.range, revision: session.revision)
        await session.awaitCurrentWork()
        try require(session.issue == nil && session.draft?.selection.pinned.contains(firstShot.range) == true &&
                    session.draft?.shots.contains(where: { $0.range == firstShot.range }) == true &&
                    session.scanCount == 1 && session.planCount == 5,
                    "pin did not survive replan from shared observations")
        let replanMS = ms(replanStart.duration(to: clock.now))
        let montage = try session.montage(project: project, revision: session.revision)
        try montage.validate()
        guard let draft = session.draft else { throw Failure(detail: "missing current plan") }
        var cursor: Int64 = 0
        try require(montage.clips.count == draft.shots.count, "editable montage lost an episode")
        for (generated, shot) in zip(montage.clips, draft.shots) {
            var expected = clip
            expected.id = generated.id
            expected.sourceStartTicks = shot.range.start
            expected.sourceDurationTicks = shot.range.duration
            expected.timelineStartTicks = cursor
            try require(generated == expected, "editable montage changed exact timing or clip attributes")
            cursor += shot.range.duration
        }
        try require(cursor == draft.durationTicks && montage.assets == [asset] &&
                    project.clips == [clip] && project.assets == [asset] &&
                    (try Data(contentsOf: originalURL)) == originalBytes,
                    "editable montage changed source bytes, timing or original project")
        // Caption metadata can arrive after an audio/visual scan. This
        // is a synthetic timed cue, not speech-recognition evidence.
        session.pin(firstShot.range, revision: session.revision)
        await session.awaitCurrentWork()
        session.choose(mode: .talkingVideo, budget: .seconds15)
        await session.awaitCurrentWork()
        var captioned = asset
        captioned.captionCues = [CaptionCue(startTicks: start+1200, durationTicks: 1200,
                                           text: "Synthetic timed caption")]
        let obsoleteRevision = session.revision
        session.rebuild()
        session.reconcileSource(asset: captioned, clip: clip)
        try require(session.draft == nil, "old caption draft remained present during canceled replan")
        await session.awaitCurrentWork()
        do {
            _ = try session.montage(project: Project(assets: [captioned], clips: [clip]),
                                    revision: obsoleteRevision)
            throw Failure(detail: "old caption plan revision was accepted")
        } catch DirectorError.staleSource {}

        guard let captionSnapshot = session.snapshot, let talking = session.draft,
              let captionRange = DirectorRange(start: start+1200, end: start+2400) else {
            throw Failure(detail: "caption edit did not produce current proposal")
        }
        try require(session.issue == nil && session.scanCount == 1 &&
                    captionSnapshot.sourceKey == scan.sourceKey && captionSnapshot.evidence.tape == scan.evidence.tape &&
                    captionSnapshot.audioPasses == scan.audioPasses &&
                    captionSnapshot.videoPasses == scan.videoPasses &&
                    talking.shots.contains { $0.reasons.contains(.captionedSpeech) && $0.range.contains(captionRange) },
                    "caption-only metadata change repeated media analysis or lost speech interval")
        var changed = clip
        changed.sourceStartTicks += 1
        session.reconcileSource(asset: captioned, clip: changed)
        try require(session.snapshot == nil && session.draft == nil,
                    "different trim retained obsolete evidence")
        let cancelled = DirectorDraftSession()
        cancelled.start(asset: asset, clip: clip, options: .init(beats: false, gameEvents: false))
        cancelled.cancel()
        await cancelled.awaitCurrentWork()
        try require(cancelled.snapshot == nil && cancelled.draft == nil,
                    "pre-start cancellation published obsolete evidence")
        let rows = scan.evidence.tape.samples.count
        let serialized = try JSONEncoder().encode(scan.evidence.tape).count
        return "DIRECTOR_V1: actual local video/PCM one visual + one audio pass, no OCR; \(rows) tape rows / \(serialized) encoded bytes; dual cue retained, no invented speech, three modes + pin + caption-only reprojection from one scan, changed trim invalidated, actual AVFoundation picture coverage 4 admitted / 5 refused, measured-neighbor scene-bracket positive/edge and continuing-motion controls, exact repeated plan/editable montage, original bytes unchanged, pre-start cancellation. source+first plan \(firstMS)ms; four replans \(replanMS)ms; not physical-device performance."
    }
}
#endif
