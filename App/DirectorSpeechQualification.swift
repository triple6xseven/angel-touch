// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import CryptoKit
@preconcurrency import Speech
import EditingCore

/// Optional real model witness. The normal CI run never requests Speech
/// authorization or attempts a model download. The exact diagnostic movie
/// is provided separately to a disposable authorized test container.
@MainActor
enum DirectorSpeechQualification {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Director local Speech witness: " + detail }
    }
    private static let digest = "0f8d8ab768c2b0d93d77922bb9b3a3a32980fab2563ebfd3db55c450cce71070"

    static func runIfRequested() async throws -> String {
        guard ProcessInfo.processInfo.arguments.contains("--angel-speech-actual") else {
            return "DIRECTOR_SPEECH_REAL_V1 SKIPPED: no explicit real-model test argument; no recognition/authorization attempted."
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            return "DIRECTOR_SPEECH_REAL_V1 SKIPPED: Speech permission not already authorized; no prompt."
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            return "DIRECTOR_SPEECH_REAL_V1 SKIPPED: en-US on-device model unavailable; no online fallback."
        }
        let fm = FileManager.default
        let documents = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let fixture = documents.appendingPathComponent("DirectorSpeechFixture.mov")
        guard fm.fileExists(atPath: fixture.path) else {
            return "DIRECTOR_SPEECH_REAL_V1 SKIPPED: exact diagnostic movie absent."
        }
        let attrs = try fixture.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, attrs.fileSize == 95221 else {
            throw Failure(detail: "unexpected diagnostic file identity")
        }
        let original = try Data(contentsOf: fixture)
        let actualDigest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        guard actualDigest == digest else { throw Failure(detail: "wrong diagnostic fixture SHA256") }
        let asset = try await MediaPipeline.importFile(fixture)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let staged = try MediaPipeline.mediaURL(for: asset)
        let stagedBytes = try Data(contentsOf: staged)
        // Authored prefix Banana at .25s, target Silver lantern. Blue river.
        // at 3.0s, suffix Pineapple at 8.5s. Select only 2...8s; no speech
        // from the two negative control phrases can enter the selected slice.
        guard asset.kind == .video, asset.durationTicks >= 6000 else { throw Failure(detail: "invalid movie duration") }
        let clip = Clip(assetID: asset.id, sourceStartTicks: 1200, sourceDurationTicks: 3600)
        let project = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        try project.validate()
        let session = DirectorDraftSession()
        session.choose(mode: .talkingVideo, budget: .seconds15)
        session.start(asset: asset, clip: clip, options: .init(beats: false, gameEvents: false))
        await session.awaitCurrentWork()
        guard let first = session.snapshot, session.issue == nil else { throw Failure(detail: "source scan failed") }
        let clock = ProcessInfo.processInfo
        let start = clock.systemUptime
        session.recognizeSpeech(asset: asset, clip: clip, localeIdentifier: "en-US")
        await session.awaitCurrentWork()
        let milliseconds = (clock.systemUptime - start) * 1000
        guard let result = session.snapshot, let raw = result.evidence.rawSpeech,
              !raw.segments.isEmpty, raw.localeIdentifier == Locale.canonicalIdentifier(from: "en-US"),
              result.speechPasses == 1, session.scanCount == 1,
              result.audioPasses == first.audioPasses, result.videoPasses == first.videoPasses,
              result.evidence.tape == first.evidence.tape,
              result.evidence.speechOrigin == .finalLocalSegments,
              session.issue == nil, session.speechNotice == nil else {
            throw Failure(detail: "actual recognition did not return usable evidence: " + (session.speechNotice ?? session.issue ?? "empty result"))
        }
        let text = raw.segments.map(\.text).joined(separator: " ").lowercased()
        let words = Set(text.split(whereSeparator: { !$0.isLetter }).map(String.init))
        // Broad actual phrase window, not precise per-word accuracy; the
        // independently decoded fixture has target activity ~3.19–4.99s.
        guard ["silver", "lantern", "blue", "river"].allSatisfy(words.contains),
              !words.contains("banana"), !words.contains("pineapple"),
              raw.segments.allSatisfy({ $0.range.start >= 1440 && $0.range.end <= 3720 }),
              session.speechCaptionDraft?.cues.isEmpty == false,
              asset.captionCues == nil, session.draft?.shots.isEmpty == false else {
            throw Failure(detail: "recognized target words or source-window negative controls did not match")
        }
        let candidate = try session.captionProject(project: project, revision: session.revision)
        guard let updated = candidate.assets.first, updated.captionCues?.isEmpty == false,
              candidate.clips == project.clips, project.assets.first?.captionCues == nil else {
            throw Failure(detail: "explicit caption transaction changed original project")
        }
        session.reconcileSource(asset: updated, clip: clip)
        await session.awaitCurrentWork()
        guard session.snapshot?.evidence.confirmedSpeechBinding != nil,
              session.snapshot?.speechPasses == 1, session.scanCount == 1,
              try Data(contentsOf: fixture) == original, try Data(contentsOf: staged) == stagedBytes else {
            throw Failure(detail: "caption application lost trusted speech timing or changed source bytes")
        }
        return "DIRECTOR_SPEECH_REAL_V1: actual local en-US target words observed, outside-trim controls absent; reported segment window bounded, one recognition and unchanged prior scan; explicit caption value transaction and source identity verified. \(raw.segments.count) reported segments; recognition+plan \(Int(milliseconds.rounded()))ms. This is one diagnostic phrase fixture, not WER or exact word accuracy."
    }
}
#endif
