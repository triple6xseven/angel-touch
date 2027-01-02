// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Vision
@preconcurrency import CoreGraphics
import EditingCore

/// Bounded local OCR over an explicitly selected recording. Recognized strings
/// are examined transiently and discarded; only classified event hits and
/// relative observation times reach the portable novelty detector.
enum GameEventOCR {
    private enum Issue: LocalizedError {
        case localFileRequired, invalidRange, tooLong, noVideo, noUsableFrames
        case unsupportedLanguages, oversizedFrame, uncertainText

        var errorDescription: String? {
            switch self {
            case .localFileRequired: return "Choose an existing local video file."
            case .invalidRange: return "The selected source range is invalid or has no video."
            case .tooLong: return "Game event OCR processes up to 5 minutes at a time. Split the recording and select a shorter clip."
            case .noVideo: return "The selected recording has no video track."
            case .noUsableFrames: return "No reliable text observations could be made within the selected video range."
            case .unsupportedLanguages: return "This device has no supported English or Russian OCR language."
            case .oversizedFrame: return "The OCR frame exceeds the analysis resolution limit."
            case .uncertainText: return "The frame contains uncertain text or too many OCR observations."
            }
        }
    }

    private static let maximumDimension = 960
    private static let maximumObservations = 128
    private static let maximumDuration = 300.0

    /// A diagnostic entry point for an upright, bounded image. This is the
    /// same native detector used for decoded recording frames. No image or
    /// recognized text is saved. [] means OCR succeeded with no matched event.
    /// Errors (including weak likely event text) mean unknown, not absence.
    static func recognize(_ image: CGImage) throws -> [GameEventHit] {
        let languages = try recognitionLanguages()
        return try autoreleasepool {
            try match(image, request: makeRequest(languages: languages))
        }
    }

    /// Source start and duration are in seconds. Known rows derive only from
    /// actual decoded frame times within the selected interval. Failed seeks
    /// occupy their scheduled bins as unknown (never fabricated event cues).
    /// At most 180 seeks for <=90s, otherwise <=300 seeks at 1Hz.
    static func samples(url: URL, start: Double, duration: Double, progress: MediaScanProgressSink? = nil) async throws -> [HighlightSample] {
        try Task.checkCancellation()
        guard url.isFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true
        else { throw Issue.localFileRequired }
        let end = start + duration
        guard start.isFinite, duration.isFinite, end.isFinite, start >= 0,
              duration > 0, end > start else { throw Issue.invalidRange }
        guard duration <= maximumDuration else { throw Issue.tooLong }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let requestedStart = CMTime(seconds: start, preferredTimescale: 600_000)
        let requestedEnd = CMTime(seconds: end, preferredTimescale: 600_000)
        let range = try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let actualDuration = try await asset.load(.duration)
            guard actualDuration.isNumeric, requestedStart.isNumeric, requestedEnd.isNumeric,
                  requestedStart >= .zero, requestedEnd > requestedStart, requestedEnd <= actualDuration
            else { throw Issue.invalidRange }
            guard let track = try await asset.loadTracks(withMediaType: .video).first
            else { throw Issue.noVideo }
            return try await track.load(.timeRange)
        }, onCancel: { asset.cancelLoading() })
        try Task.checkCancellation()
        let trackEnd = CMTimeRangeGetEnd(range)
        guard range.isValid, range.start.isNumeric, trackEnd.isNumeric,
              range.start.seconds.isFinite, trackEnd.seconds.isFinite
        else { throw Issue.invalidRange }
        let lower = max(start, range.start.seconds)
        let upper = min(end, trackEnd.seconds)
        guard lower < upper else { throw Issue.invalidRange }
        let languages = try recognitionLanguages()

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumDimension, height: maximumDimension)
        defer { generator.cancelAllCGImageGeneration() }

        let rate = duration <= 75 ? 4.0 : (duration <= 150 ? 2.0 : 1.0)
        let step = 1 / rate
        let count = min(300, Int(ceil(duration * rate)))
        var frames: [GameEventFrame] = []
        frames.reserveCapacity(count)
        var previousActual: Double?
        var usable = 0

        var meter = MediaBinProgress(title: "Reading game events", total: count, sink: progress)
        for i in 0..<count {
            try Task.checkCancellation()
            meter.report(i)
            let binStart = Double(i) * step
            let binEnd = min(duration, Double(i + 1) * step)
            guard binStart < binEnd else { continue }
            let missingTime = binStart + (binEnd - binStart) / 2
            let lo = max(lower, start + binStart)
            let hi = min(upper, start + binEnd)
            guard lo < hi else {
                frames.append(GameEventFrame(time: missingTime, hits: nil))
                continue
            }
            let target = lo + (hi - lo) / 2
            let requestTime = CMTime(seconds: target, preferredTimescale: 600_000)
            let seek = requestTime.seconds
            guard requestTime.isNumeric, seek.isFinite, seek >= lo, seek < hi else {
                frames.append(GameEventFrame(time: missingTime, hits: nil))
                continue
            }
            let before = max(0, min(step * 0.35, seek - lo))
            let after = max(0, min(step * 0.35, hi - seek))
            generator.requestedTimeToleranceBefore = CMTime(seconds: before, preferredTimescale: 600_000)
            generator.requestedTimeToleranceAfter = CMTime(seconds: after, preferredTimescale: 600_000)

            let decoded: (image: CGImage, actualTime: CMTime)
            do {
                decoded = try await withTaskCancellationHandler(operation: {
                    try Task.checkCancellation()
                    return try await generator.image(at: requestTime)
                }, onCancel: { generator.cancelAllCGImageGeneration() })
            } catch {
                // A failed seek is unknown, not "no event". Cancellation
                // remains terminal even if AVFoundation wraps it as AVError.
                try Task.checkCancellation()
                frames.append(GameEventFrame(time: missingTime, hits: nil))
                continue
            }
            try Task.checkCancellation()

            let actual = decoded.actualTime.seconds
            guard decoded.actualTime.isNumeric, actual.isFinite,
                  actual >= lo, actual < hi,
                  actual >= seek - before - 1e-4, actual <= seek + after + 1e-4,
                  previousActual.map({ actual - $0 >= 0.001 }) ?? true
            else {
                frames.append(GameEventFrame(time: missingTime, hits: nil))
                continue
            }
            previousActual = actual
            let relative = actual - start
            guard relative >= 0, relative < duration else {
                frames.append(GameEventFrame(time: missingTime, hits: nil))
                continue
            }

            do {
                let hits = try await recognizeFrame(decoded.image, languages: languages)
                try Task.checkCancellation()
                frames.append(GameEventFrame(time: relative, hits: hits))
                usable += 1
            } catch {
                try Task.checkCancellation()
                frames.append(GameEventFrame(time: relative, hits: nil))
            }
        }

        try Task.checkCancellation()
        meter.report(count)
        guard usable > 0 else { throw Issue.noUsableFrames }
        // Only the portable matcher decides what constitutes a new, temporally
        // corroborated event. Neither an isolated OCR hit nor static HUD text
        // automatically becomes a positive highlight cue.
        let result = GameEventEvidence.samples(from: frames, duration: duration)
        try Task.checkCancellation()
        return result
    }

    private static func makeRequest(languages: [String]? = nil) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        // This explicit profile favors reliable banner text over fast
        // recognition. The simulator fixture returned uncertain
        // fast-path text on a clean control. Keep the existing confidence
        // floor and one bounded Vision request per sampled frame.
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = false
        // Ignore tiny text that cannot be read reliably from a 960px input.
        request.minimumTextHeight = 0.012
        if let languages { request.recognitionLanguages = languages }
        return request
    }

    private static func recognitionLanguages() throws -> [String] {
        try Task.checkCancellation()
        // Ask Vision for languages at THIS recognition level/revision. Do not
        // configure a locale that only works in a different model or OS.
        let supported = try makeRequest().supportedRecognitionLanguages()
        func choose(_ base: String, preferred: String) -> String? {
            let matching = supported.filter {
                let language = $0.replacingOccurrences(of: "_", with: "-").lowercased()
                return language == base || language.hasPrefix(base + "-")
            }
            return matching.first { $0.replacingOccurrences(of: "_", with: "-").lowercased() == preferred }
                ?? matching.sorted().first
        }
        let languages = [
            choose("en", preferred: "en-us"),
            choose("ru", preferred: "ru-ru"),
            choose("pl", preferred: "pl-pl"),
            choose("uk", preferred: "uk-ua")
        ].compactMap { $0 }
        guard !languages.isEmpty else { throw Issue.unsupportedLanguages }
        return languages
    }

    private static func recognizeFrame(_ image: CGImage, languages: [String]) async throws -> [GameEventHit] {
        let request = makeRequest(languages: languages)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try autoreleasepool { try match(image, request: request) }
        }, onCancel: { request.cancel() })
    }

    private static func match(_ image: CGImage, request: VNRecognizeTextRequest) throws -> [GameEventHit] {
        try Task.checkCancellation()
        guard image.width > 0, image.height > 0,
              image.width <= maximumDimension, image.height <= maximumDimension
        else { throw Issue.oversizedFrame }
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([request])
        try Task.checkCancellation()
        guard let observations = request.results, observations.count <= maximumObservations
        else { throw Issue.uncertainText }

        var hits: [GameEventHit] = []
        var reliableTextSeen = false
        for observation in observations {
            try Task.checkCancellation()
            guard let candidate = observation.topCandidates(1).first else { throw Issue.uncertainText }
            let text = candidate.string
            let confidence = Double(candidate.confidence)
            guard confidence.isFinite, (0...1).contains(confidence) else { throw Issue.uncertainText }
            if confidence >= GameEventEvidence.minimumConfidence { reliableTextSeen = true }
            if let hit = GameEventEvidence.match(text: text, confidence: confidence) {
                hits.append(hit)
            } else if confidence < GameEventEvidence.minimumConfidence,
                      GameEventEvidence.match(text: text, confidence: 1) != nil {
                // A weak reading of a likely event is not reliable absence.
                // Treat the entire frame as unknown, even if other strong
                // text is present, so low confidence cannot rearm a static HUD.
                throw Issue.uncertainText
            }
        }
        if !observations.isEmpty, !reliableTextSeen { throw Issue.uncertainText }
        return hits
    }
}
