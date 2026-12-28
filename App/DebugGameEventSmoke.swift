// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import EditingCore
import UIKit
import Vision

/// End-to-end native OCR qualification using only synthetic generated text,
/// local video and diagnostic tones. This neither recognizes real game footage
/// nor establishes accuracy on any particular game or physical phone.
@MainActor
enum DebugGameEventSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static let width = 640
    private static let height = 360
    private static let fps = 8
    private static let length = 14

    static func run() async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-game-events-" + UUID().uuidString,
                                                                 isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let clear = try frame("KILL COUNT")
        let doubleKill = try frame("DOUBLE KILL")
        let victory = try frame("VICTORY")
        let blank = try frame("")

        // The negative control is actually read by Vision. Merely returning
        // no game-event hits on an undecodable image would not test rejection
        // of a recognized but irrelevant phrase.
        let negativeOCR = VNRecognizeTextRequest()
        negativeOCR.recognitionLevel = .accurate
        guard let english = try negativeOCR.supportedRecognitionLanguages().first(where: {
            $0.lowercased().hasPrefix("en")
        }) else { throw Failure(detail: "Vision English OCR is unavailable.") }
        negativeOCR.recognitionLanguages = [english]
        negativeOCR.usesLanguageCorrection = false
        negativeOCR.automaticallyDetectsLanguage = false
        try VNImageRequestHandler(cgImage: clear, orientation: .up, options: [:]).perform([negativeOCR])
        let rawNegative = (negativeOCR.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").uppercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // Label the synthetic control if the production adapter abstains;
        // never turn a failed positive or readable clear frame into success.
        func requiredHits(_ image: CGImage, label: String) throws -> [GameEventHit] {
            do {
                return try GameEventOCR.recognize(image)
            } catch {
                throw Failure(detail: "Native OCR control \(label): \(error.localizedDescription)")
            }
        }
        let clearHits = try requiredHits(clear, label: "KILL COUNT")
        let firstHits = try requiredHits(doubleKill, label: "DOUBLE KILL")
        let secondHits = try requiredHits(victory, label: "VICTORY")
        // Vision may report no observations as unknown on a blank frame.
        // Either reliable absence or abstention is a valid negative result.
        let blankHits = try? GameEventOCR.recognize(blank)
        guard rawNegative.contains("KILL COUNT"), clearHits.isEmpty,
              blankHits?.isEmpty != false,
              firstHits.contains(where: { $0.kind == .multiKill }),
              secondHits.contains(where: { $0.kind == .victory }) else {
            throw Failure(detail: "Native Vision must recognize both synthetic event phrases and reject the recognized static KILL COUNT label.")
        }
        try Task.checkCancellation()

        // Explicit missing-frame controls reuse *actual* positive/negative
        // Vision readings above. Nil deliberately represents an unavailable
        // frame; it is not a fabricated OCR match, and must neither confirm
        // a pending event nor re-arm a latched persistent label.
        let unavailable = GameEventEvidence.samples(from: [
            .init(time: 0, hits: clearHits), .init(time: 0.5, hits: firstHits),
            .init(time: 1, hits: nil), .init(time: 1.5, hits: firstHits),
            .init(time: 2, hits: firstHits), .init(time: 2.5, hits: clearHits),
            .init(time: 3, hits: firstHits), .init(time: 3.5, hits: firstHits),
            .init(time: 4, hits: nil), .init(time: 4.5, hits: firstHits),
            .init(time: 5, hits: firstHits), .init(time: 5.5, hits: clearHits),
            .init(time: 6, hits: secondHits), .init(time: 6.5, hits: secondHits)
        ], duration: 7)
        guard positive(unavailable).map(\.time) == [3, 6],
              unavailable.filter({ $0.textEvidence == nil }).map(\.time) == [1, 4] else {
            throw Failure(detail: "Missing-frame control incorrectly confirmed or re-armed a game event.")
        }
        let movie = root.appendingPathComponent("synthetic-events.mov")
        try await writeMovie(movie, clear: clear, first: doubleKill, second: victory)

        let started = ProcessInfo.processInfo.systemUptime
        DebugHighlightSmoke.stage("game event OCR: full 14s")
        let full = try await GameEventOCR.samples(url: movie, start: 0, duration: Double(length))
        let elapsedMS = (ProcessInfo.processInfo.systemUptime - started) * 1_000
        try checkSamples(full, duration: Double(length))
        let events = positive(full)
        guard events.count == 2,
              (2.8...4.7).contains(events[0].time),
              (8.8...10.7).contains(events[1].time) else {
            throw Failure(detail: "Expected exactly two actual OCR transitions after observed clear periods; got \(events.map(\.time)). Persistent labels must not repeat.")
        }

        // Re-run the same native source at an aligned, shifted interval. Both
        // events remain present, but their returned clocks must be relative
        // to the chosen selection rather than to the original recording.
        let trimStart = 1.0, trimDuration = 12.0
        DebugHighlightSmoke.stage("game event OCR: shifted 12s")
        let shifted = try await GameEventOCR.samples(url: movie, start: trimStart, duration: trimDuration)
        try checkSamples(shifted, duration: trimDuration)
        let shiftedEvents = positive(shifted)
        guard shiftedEvents.count == 2,
              (1.8...3.7).contains(shiftedEvents[0].time),
              (7.8...9.7).contains(shiftedEvents[1].time),
              zip(events, shiftedEvents).allSatisfy({
                  abs(($0.0.time - trimStart) - $0.1.time) <= 0.26
              }) else {
            throw Failure(detail: "Native OCR trim timestamps must refer to the selected source range; got \(shiftedEvents.map(\.time)).")
        }

        // Starting inside a pinned positive label provides no observed clear
        // history. It must not mint a new event simply because analysis starts.
        DebugHighlightSmoke.stage("game event OCR: pinned 2s")
        let pinned = try await GameEventOCR.samples(url: movie, start: 3.5, duration: 2)
        try checkSamples(pinned, duration: 2)
        guard positive(pinned).isEmpty else {
            throw Failure(detail: "A positive label already present throughout the selected clip was incorrectly counted as a new OCR event.")
        }

        // A separate local diagnostic waveform has loud bursts on the two
        // visual events. Decode actual PCM evidence through AudioEvidence;
        // never turn OCR confidence alone into a recommended highlight.
        let tones = root.appendingPathComponent("diagnostic.wav")
        try writeDiagnosticAudio(tones)
        let audio = try await AudioEvidence.samples(url: tones, start: 0, duration: Double(length))
        let textOnly = HighlightRanker.suggestions(from: full, duration: Double(length),
                                                    requiredEvidence: .eventText)
        let audioOnly = HighlightRanker.suggestions(from: audio, duration: Double(length),
                                                     requiredEvidence: .eventText)
        let corroborated = HighlightRanker.suggestions(from: full + audio, duration: Double(length),
                                                        requiredEvidence: .eventText)
        guard textOnly.isEmpty, audioOnly.isEmpty, corroborated.count == 2,
              corroborated.allSatisfy({ $0.evidence.contains(.eventText) && $0.evidence.contains(.audio) }),
              events.allSatisfy({ event in
                  corroborated.contains(where: {
                      abs($0.peakTime - event.time) <= 0.8 && $0.start <= event.time && event.time < $0.end
                  })
              }) else {
            throw Failure(detail: "Game-event ranking must require an independent observed audio/motion cue, not text or audio alone.")
        }
        // The draft planner receives the real accepted event windows,
        // represented by the same nearest-tick boundaries the review uses.
        // One-window budget must not shorten either event; a budget below
        // both returns nothing, and combined budget keeps both in rank order.
        let scale = Double(Project.timescale)
        let durations = corroborated.map {
            Int64(($0.end * scale).rounded()) - Int64(($0.start * scale).rounded())
        }
        let scores = corroborated.map(\.score)
        guard durations.count == 2, let longest = durations.max(), let shortest = durations.min(), shortest > 1
        else { throw Failure(detail: "Native event candidates could not be represented as whole tick windows.") }
        let quantized = scores.map { Int(($0 * 1_000_000).rounded()) }
        let ranked = durations.indices.sorted { lhs, rhs in
            if quantized[lhs] != quantized[rhs] { return quantized[lhs] > quantized[rhs] }
            if durations[lhs] != durations[rhs] { return durations[lhs] > durations[rhs] }
            return lhs < rhs
        }
        guard let best = ranked.first,
              HighlightDraftPlanner.select(durations: durations, scores: scores, budgetTicks: longest) == [best],
              HighlightDraftPlanner.select(durations: durations, scores: scores, budgetTicks: shortest - 1).isEmpty,
              HighlightDraftPlanner.select(durations: durations, scores: scores,
                                           budgetTicks: durations.reduce(0, +)) == [0, 1] else {
            throw Failure(detail: "Draft budget must select whole native event windows, never partially truncate one.")
        }
        try Task.checkCancellation()
        return String(format: "Native Vision: positive DOUBLE KILL and VICTORY; recognized KILL COUNT rejected, blank no positive. Actual readings + explicit missing-frame control reject interrupted/re-armed events. Synthetic movie: 2 new events at %@s, persistent/static suppressed; trim relative times %@s. OCR + separately decoded aligned diagnostic audio yields 2 dual-cue cuts (single cues 0); whole-window draft budgets verified. Full 14s scan %.3f ms. No real-game footage or accuracy claim.",
                      events.map { String(format: "%.3f", $0.time) }.joined(separator: ", "),
                      shiftedEvents.map { String(format: "%.3f", $0.time) }.joined(separator: ", "),
                      elapsedMS)
    }

    private static func positive(_ samples: [HighlightSample]) -> [HighlightSample] {
        samples.filter { ($0.textEvidence ?? 0) > 0 }
    }

    private static func checkSamples(_ samples: [HighlightSample], duration: Double) throws {
        guard !samples.isEmpty,
              samples.allSatisfy({ sample in
                  sample.time.isFinite && sample.time >= 0 && sample.time < duration &&
                  sample.audioRMS == nil && sample.sceneActivity == nil &&
                  (sample.textEvidence.map { $0.isFinite && (0...1).contains($0) } ?? true)
              }), zip(samples, samples.dropFirst()).allSatisfy({ $0.0.time < $0.1.time }) else {
            throw Failure(detail: "Native OCR did not return valid source-relative text-only observations.")
        }
    }

    private static func frame(_ text: String) throws -> CGImage {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: size))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 64, weight: .heavy), .foregroundColor: UIColor.white
            ]
            let label = text as NSString
            let dimensions = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: (size.width - dimensions.width) / 2,
                                   y: (size.height - dimensions.height) / 2),
                       withAttributes: attributes)
        }
        guard let image = rendered.cgImage, image.width == width, image.height == height
        else { throw Failure(detail: "Could not render a native synthetic text frame.") }
        return image
    }

    private static func writeMovie(_ output: URL, clear: CGImage, first: CGImage, second: CGImage) async throws {
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 900_000,
                                               AVVideoMaxKeyFrameIntervalKey: fps]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        guard writer.canAdd(input) else { throw Failure(detail: "Cannot add the synthetic OCR video input.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(detail: "Cannot start OCR video fixture.") }
        writer.startSession(atSourceTime: .zero)
        var finished = false
        defer {
            if !finished, writer.status == .writing { writer.cancelWriting() }
        }
        guard let pool = adaptor.pixelBufferPool else { throw Failure(detail: "OCR fixture buffer pool unavailable.") }

        // 0–3s observed clear, 3–6s positive label held, 6–9s clear,
        // 9–12s another positive held, 12–14s clear. Repeated decoded
        // occurrences of the same stable label must not count as extra events.
        for i in 0..<(length * fps) {
            try Task.checkCancellation()
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline, writer.status == .writing
                else { throw writer.error ?? Failure(detail: "OCR video fixture writer timed out.") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let secondIndex = i / fps
            let image = (3..<6).contains(secondIndex) ? first : (9..<12).contains(secondIndex) ? second : clear
            try autoreleasepool {
                var slot: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &slot) == kCVReturnSuccess, let b = slot
                else { throw Failure(detail: "Could not allocate a synthetic OCR frame.") }
                guard CVPixelBufferLockBaseAddress(b, []) == kCVReturnSuccess
                else { throw Failure(detail: "Could not lock a synthetic OCR frame.") }
                do {
                    defer { CVPixelBufferUnlockBaseAddress(b, []) }
                    guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(b), width: width, height: height,
                        bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                        CGImageAlphaInfo.premultipliedFirst.rawValue)
                    else { throw Failure(detail: "Could not create OCR fixture raster context.") }
                    ctx.interpolationQuality = .none
                    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                }
                guard adaptor.append(b, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps)))
                else { throw writer.error ?? Failure(detail: "Could not append OCR fixture video frame.") }
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(length), timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(detail: "OCR fixture video failed.") }
        finished = true
    }

    private static func writeDiagnosticAudio(_ path: URL) throws {
        let rate = 16_000, count = rate * length
        var data = Data()
        data.reserveCapacity(44 + count * 2)
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        func u32(_ v: UInt32) {
            var n = v.littleEndian
            withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        }
        func u16(_ v: UInt16) {
            var n = v.littleEndian
            withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        }
        text("RIFF"); u32(UInt32(36 + count * 2)); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        text("data"); u32(UInt32(count * 2))
        for i in 0..<count {
            let time = Double(i) / Double(rate)
            let loud = (2.75..<5.25).contains(time) || (8.75..<11.25).contains(time)
            let sample = Int16((sin(time * 2 * .pi * 440) * (loud ? 0.82 : 0.022) * Double(Int16.max)).rounded())
            u16(UInt16(bitPattern: sample))
        }
        try data.write(to: path, options: .atomic)
    }
}
#endif
