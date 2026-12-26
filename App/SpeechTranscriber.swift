// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Speech
import EditingCore

private enum SpeechIssue: LocalizedError {
    case unsupportedSource, invalidRange, tooLong, missingSource, sourceChanged
    case missingAudio, incompleteAudio, badDestination, destinationExists, badExport
    case unsupportedLocale, unavailable, authorization, configuration, timeout

    var errorDescription: String? {
        switch self {
        case .unsupportedSource: return "Select a forward-playing video or audio clip."
        case .invalidRange: return "The selected source range is invalid or no longer exists."
        case .tooLong: return "On-device captions process up to 60 seconds at a time. Split this recording into shorter clips."
        case .missingSource: return "The original staged media is unavailable."
        case .sourceChanged: return "The original media changed during caption analysis. Try again."
        case .missingAudio: return "The selected source contains no audio track."
        case .incompleteAudio: return "The audio track does not cover the whole selected clip. Select a shorter range that contains audio."
        case .badDestination: return "Choose a local M4A audio destination."
        case .destinationExists: return "An audio export with this filename already exists."
        case .badExport: return "The selected audio could not be extracted with matching duration and timing."
        case .unsupportedLocale: return "On-device speech recognition is not supported for this language on this device."
        case .unavailable: return "On-device speech recognition is currently unavailable. No audio was sent to a cloud service."
        case .authorization: return "Speech recognition permission is required for captions. You can enable it in Settings."
        case .configuration: return "Speech recognition is not configured in this build."
        case .timeout: return "On-device speech recognition timed out. Try a shorter clip."
        }
    }
}

/// Serializes the callback, timeout, and cancellation races on MainActor.
/// A cancellation before the continuation is installed is retained and
/// delivered once installation occurs; late recognition callbacks are ignored.
@MainActor
private final class SpeechGate<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var earlyResult: Result<Value, Error>?
    private var completed = false
    private var stop: (() -> Void)?
    private var timer: Task<Void, Never>?

    func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        if let result = earlyResult {
            earlyResult = nil
            continuation.resume(with: result)
            return false
        }
        // Each gate has exactly one waiter.
        guard !completed, self.continuation == nil else {
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        return true
    }

    func attach(stop: @escaping () -> Void) {
        if completed { stop() }
        else { self.stop = stop }
    }

    func setTimeout(seconds: UInt64) {
        guard !completed else { return }
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
            catch { return }
            self?.finish(.failure(SpeechIssue.timeout), cancelWork: true)
        }
    }

    func finish(_ result: Result<Value, Error>, cancelWork: Bool = false) {
        guard !completed else { return }
        completed = true
        timer?.cancel()
        timer = nil
        let cleanup = stop
        stop = nil
        if cancelWork { cleanup?() }
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
        } else {
            earlyResult = result
        }
    }
}

/// Explicit, local file-to-caption transcription. This service never uses
/// the microphone, never sends an audio file to an API, and never retries a
/// failed on-device request using online speech recognition.
@MainActor
enum SpeechTranscriber {
    private struct Selection: Sendable {
        let url: URL
        let assetID: UUID
        let startTicks: Int64
        let durationTicks: Int64
        let key: EvidenceCache.Key

        var range: CMTimeRange {
            CMTimeRange(start: CMTime(value: startTicks, timescale: Project.timescale),
                        duration: CMTime(value: durationTicks, timescale: Project.timescale))
        }
    }

    static func transcribe(asset: MediaAsset, clip: Clip, localeIdentifier: String) async throws -> [CaptionCue] {
        let selection = try select(asset, clip: clip)
        try Task.checkCancellation()
        let locale = Locale(identifier: localeIdentifier)
        let canonical = Locale.canonicalIdentifier(from: locale.identifier)
        guard !localeIdentifier.isEmpty,
              SFSpeechRecognizer.supportedLocales().contains(where: {
                  Locale.canonicalIdentifier(from: $0.identifier) == canonical
              }),
              let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.supportsOnDeviceRecognition else { throw SpeechIssue.unsupportedLocale }

        // The system permission prompt is only reached in this explicit caller,
        // never in the extraction/testing API below.
        try await authorize()
        try Task.checkCancellation()
        guard recognizer.supportsOnDeviceRecognition, recognizer.isAvailable
        else { throw SpeechIssue.unavailable }

        let fm = FileManager.default
        let folder = fm.temporaryDirectory
            .appendingPathComponent("zxc-speech-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let scratch = folder.appendingPathComponent("selected.m4a")
        try await exportAudio(selection, to: scratch)
        try verifyUnchanged(selection)
        let words = try await recognize(recognizer, file: scratch)
        try verifyUnchanged(selection)
        return CaptionTimeline.cues(words: words, sourceStartTicks: selection.startTicks,
                                    sourceDurationTicks: selection.durationTicks)
    }

    /// Safe audio-only extraction for a selected source interval. Does not
    /// request speech permission or use a recognizer; useful independently
    /// for native verification. The destination must be unused.
    static func extractAudio(asset: MediaAsset, clip: Clip, to destination: URL) async throws {
        let selection = try select(asset, clip: clip)
        try await exportAudio(selection, to: destination)
    }

    private static func select(_ asset: MediaAsset, clip: Clip) throws -> Selection {
        guard asset.id == clip.assetID, asset.kind == .video || asset.kind == .audio,
              !clip.reversed else { throw SpeechIssue.unsupportedSource }
        let start = clip.sourceStartTicks, duration = clip.sourceDurationTicks
        let (end, overflow) = start.addingReportingOverflow(duration)
        guard start >= 0, duration > 0, !overflow, end <= asset.durationTicks
        else { throw SpeechIssue.invalidRange }
        guard duration <= Int64(Project.timescale) * 60 else { throw SpeechIssue.tooLong }
        let url = try MediaPipeline.mediaURL(for: asset)
        guard let key = EvidenceCache.key(for: url, assetID: asset.id, startTicks: start, durationTicks: duration)
        else { throw SpeechIssue.missingSource }
        return Selection(url: url, assetID: asset.id, startTicks: start, durationTicks: duration, key: key)
    }

    private nonisolated static func verifyUnchanged(_ selection: Selection) throws {
        try Task.checkCancellation()
        guard EvidenceCache.key(for: selection.url, assetID: selection.assetID,
            startTicks: selection.startTicks, durationTicks: selection.durationTicks) == selection.key
        else { throw SpeechIssue.sourceChanged }
    }

    private nonisolated static func exportAudio(_ selection: Selection, to destination: URL) async throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "m4a"
        else { throw SpeechIssue.badDestination }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw SpeechIssue.destinationExists }
        let folder = destination.deletingLastPathComponent()
            .appendingPathComponent("zxc-audio-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent("selected.m4a")
        try verifyUnchanged(selection)
        let source = AVURLAsset(url: selection.url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        // AVAssetTrack only weakly references its owning asset. Keep the
        // source alive through composition insertion and completed export.
        defer { withExtendedLifetime(source) {} }
        let requested = selection.range
        let audio: AVAssetTrack = try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let actualDuration = try await source.load(.duration)
            let requestedEnd = CMTimeRangeGetEnd(requested)
            guard actualDuration.isNumeric, actualDuration > .zero, requestedEnd <= actualDuration
            else { throw SpeechIssue.invalidRange }
            guard let audio = try await source.loadTracks(withMediaType: .audio).first
            else { throw SpeechIssue.missingAudio }
            let available = try await audio.load(.timeRange)
            let audioEnd = CMTimeRangeGetEnd(available)
            guard available.isValid, available.start.isNumeric, audioEnd.isNumeric,
                  requested.start >= available.start, requestedEnd <= audioEnd
            else { throw SpeechIssue.incompleteAudio }
            try Task.checkCancellation()
            // A partial overlap cannot be shifted to zero: that would silently
            // change every caption timestamp. Where edit mappings exist,
            // require the nonempty mappings to span the selected range
            // continuously, rather than inventing audio in an edit-list gap.
            let segments = try await audio.load(.segments)
            if !segments.isEmpty {
                var intervals: [CMTimeRange] = []
                for segment in segments {
                    let overlap = CMTimeRangeGetIntersection(requested, otherRange: segment.timeMapping.target)
                    guard overlap.isValid, overlap.start.isNumeric, overlap.duration.isNumeric,
                          overlap.duration > .zero else { continue }
                    guard !segment.isEmpty else { throw SpeechIssue.incompleteAudio }
                    intervals.append(overlap)
                }
                var covered = requested.start
                for interval in intervals.sorted(by: { $0.start < $1.start }) {
                    guard interval.start <= covered else { throw SpeechIssue.incompleteAudio }
                    covered = max(covered, CMTimeRangeGetEnd(interval))
                }
                guard covered >= requestedEnd else { throw SpeechIssue.incompleteAudio }
            }
            return audio
        }, onCancel: { source.cancelLoading() })
        try verifyUnchanged(selection)

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw SpeechIssue.badExport }
        try track.insertTimeRange(requested, of: audio, at: .zero)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A),
              session.supportedFileTypes.contains(.m4a) else { throw SpeechIssue.badExport }
        try Task.checkCancellation()
        try await session.export(to: temporary, as: .m4a)
        try verifyUnchanged(selection)

        let output = AVURLAsset(url: temporary,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let length = try await output.load(.duration)
        let tracks = try await output.loadTracks(withMediaType: .audio)
        guard length.isNumeric, length > .zero, tracks.count == 1,
              (try await output.loadTracks(withMediaType: .video)).isEmpty,
              abs(length.seconds - requested.duration.seconds) <= 0.05
        else { throw SpeechIssue.badExport }
        let outputRange = try await tracks[0].load(.timeRange)
        guard outputRange.isValid, outputRange.start.isNumeric,
              CMTimeCompare(outputRange.start, .zero) == 0, outputRange.duration > .zero,
              abs(outputRange.duration.seconds - requested.duration.seconds) <= 0.05
        else { throw SpeechIssue.badExport }
        try verifyUnchanged(selection)
        try fm.moveItem(at: temporary, to: destination)
        // If cancellation or source replacement raced the move, delete only
        // our newly created destination rather than expose an invalid output.
        do { try verifyUnchanged(selection) }
        catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    private static func authorize() async throws {
        guard let purpose = Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") as? String,
              !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SpeechIssue.configuration }
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return }
        guard status == .notDetermined else { throw SpeechIssue.authorization }

        let gate = SpeechGate<SFSpeechRecognizerAuthorizationStatus>()
        let answer: SFSpeechRecognizerAuthorizationStatus = try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else { return }
                gate.setTimeout(seconds: 180)
                SFSpeechRecognizer.requestAuthorization { [weak gate] answer in
                    // Apple's permission dialog cannot be programmatically
                    // cancelled. Its eventual callback owns no waiter if our
                    // editing operation has already completed or timed out.
                    Task { @MainActor [weak gate] in gate?.finish(.success(answer)) }
                }
            }
        }, onCancel: { Task { @MainActor in gate.finish(.failure(CancellationError()), cancelWork: true) } })
        try Task.checkCancellation()
        guard answer == .authorized else { throw SpeechIssue.authorization }
    }

    private static func recognize(_ recognizer: SFSpeechRecognizer, file: URL) async throws -> [CaptionWord] {
        guard recognizer.supportsOnDeviceRecognition, recognizer.isAvailable
        else { throw SpeechIssue.unavailable }
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        request.addsPunctuation = true

        let gate = SpeechGate<[CaptionWord]>()
        let words: [CaptionWord] = try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else { return }
                guard recognizer.supportsOnDeviceRecognition, recognizer.isAvailable,
                      request.requiresOnDeviceRecognition else {
                    gate.finish(.failure(SpeechIssue.unavailable))
                    return
                }
                gate.setTimeout(seconds: 90)
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        Task { @MainActor in gate.finish(.failure(error), cancelWork: true) }
                        return
                    }
                    guard let result, result.isFinal else { return }
                    // Copy only the final scalar/text values on the callback
                    // queue; do not retain Speech framework result objects.
                    let words = result.bestTranscription.segments.map {
                        CaptionWord(timestamp: $0.timestamp, duration: $0.duration, text: $0.substring)
                    }
                    Task { @MainActor in gate.finish(.success(words)) }
                }
                gate.attach(stop: {
                    // Hold the recognizer through task completion/cancel.
                    task.cancel()
                    _ = recognizer
                })
            }
        }, onCancel: { Task { @MainActor in gate.finish(.failure(CancellationError()), cancelWork: true) } })
        try Task.checkCancellation()
        return words
    }
}
