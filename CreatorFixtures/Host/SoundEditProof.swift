// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import CryptoKit
@preconcurrency import AVFoundation
import EditingCore

/// Read WAV results through an independent planar AVAudioFile, without
/// invoking the conversion stream or playing an amplified sample.
enum SoundEditProof {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
        init(_ value: String) { detail = value }
    }

    static func run() async throws -> String {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("Sound-Edit-Test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let store = SoundShelfStore(root: scratch.appendingPathComponent("Sounds", isDirectory: true))
        var verified = 0
        for probe in [DebugSoundConversionSmoke.Probe(rate: 48_000, channels: 2, floating: false),
                      DebugSoundConversionSmoke.Probe(rate: 44_100, channels: 1, floating: true)] {
            let url = scratch.appendingPathComponent("Diagnostic-\(probe.rate).wav")
            let reference = try probe.generate(at: url)
            let item = try await store.add(url)
            let source = try await store.url(for: item)
            let recording = try await SoundConversionEngine.analyze(item: item, source: source) { _ in }
            let plan = recording.plan
            guard plan.frames == Int64(probe.rate), plan.channels == probe.channels,
                  recording.waveform.count == 4_096, let maximum = recording.waveform.max(),
                  maximum > 0.6, Double(maximum) == recording.levels.peak
            else { throw Failure("incomplete waveform or sample extent") }
            let frames = plan.frames
            for index in 0..<5 {
                var settings = SoundEditSettings(frames: frames)
                switch index {
                case 0:
                    settings.selection = 7..<(frames - 11)
                case 1:
                    settings.selection = (frames / 4 + 1)..<(frames / 2 + 3)
                    settings.mode = .cut
                case 2:
                    settings.selection = 11..<(frames / 3)
                    settings.mode = .mute
                case 3:
                    settings.selection = (frames / 10)..<(frames * 9 / 10)
                    settings.levels = [2, -3, 5, 1, -2]
                    settings.gainPercent = 300
                    settings.fadeIn = 9
                    settings.fadeOut = 17
                default:
                    settings.mode = .mute
                    settings.selection = (frames / 8)..<(frames / 4)
                    settings.levels = [3, 0, 0, 0, -3]
                }
                let edit = try SoundEditPlan(input: plan, settings: settings)
                let owner = try AudioShareDirectory()
                let result = owner.url.appendingPathComponent("Test-\(index).wav")
                defer { owner.discardUnpublished(result) }
                let product = try await SoundConversionEngine.render(item: item, source: source, edit: edit,
                                                                     destination: result) { _ in }
                guard let levels = product.measurements, product.output.frames == edit.output.frames,
                      levels.input.samples == Int64(reference.count), levels.input.peak == recording.levels.peak
                else { throw Failure("measurement coverage \(probe.name) / \(index)") }
                let decoded = try pcm(result, plan: edit.output)
                let a = Int(settings.selection.lowerBound) * plan.channels
                let b = Int(settings.selection.upperBound) * plan.channels
                switch index {
                case 0:
                    guard decoded.elementsEqual(reference[a..<b]) else { throw Failure("trimmed sample mismatch") }
                case 1:
                    guard decoded.prefix(a).elementsEqual(reference.prefix(a)),
                          decoded.dropFirst(a).elementsEqual(reference.dropFirst(b))
                    else { throw Failure("cut shifted a channel or skipped a sample") }
                case 2:
                    guard decoded.prefix(a).elementsEqual(reference.prefix(a)),
                          decoded[a..<b].allSatisfy({ $0 == 0 }),
                          decoded.dropFirst(b).elementsEqual(reference.dropFirst(b)) else { throw Failure("mute mismatch") }
                case 3:
                    let channelCount = plan.channels
                    guard levels.maximumReductionDB > 3, levels.preLimiterPeak > 1, levels.output.peak > 0.75,
                          levels.output.peak <= 0.891251, decoded.allSatisfy({ $0.isFinite && abs($0) <= 0.891251 }),
                          decoded.prefix(channelCount).allSatisfy({ $0 == 0 }),
                          decoded.suffix(channelCount).allSatisfy({ $0 == 0 }) else { throw Failure("gain, cap or fades") }
                    let imported = try await store.add(result, title: "Test copy \(probe.rate)")
                    guard imported.id != item.id, imported.digest != item.digest,
                          try await store.url(for: item) == source else { throw Failure("original replaced") }
                default:
                    guard decoded[a..<b].allSatisfy({ $0 == 0 }) else { throw Failure("EQ tail entered silence") }
                }
                guard try digest(source) == item.digest, try digest(url) == item.digest
                else { throw Failure("source was modified") }
                verified += 1
            }
            let owner = try AudioShareDirectory()
            let existing = owner.url.appendingPathComponent("Existing.wav")
            defer { owner.discardUnpublished(existing) }
            try Data([1, 2, 3]).write(to: existing, options: .withoutOverwriting)
            do {
                let edit = try SoundEditPlan(input: plan, settings: SoundEditSettings(frames: frames))
                _ = try await SoundConversionEngine.render(item: item, source: source, edit: edit, destination: existing) { _ in }
                throw Failure("accepted an existing destination")
            } catch SoundConversionPlan.Issue.writeFailed {}
            guard try Data(contentsOf: existing) == Data([1, 2, 3]) else { throw Failure("overwrote a file") }
        }
        return "\(verified) exact WAV edits · trim, cut, mute, fades, EQ, linked limiter · originals unchanged"
    }

    private static func digest(_ url: URL) throws -> Data {
        Data(SHA256.hash(data: try Data(contentsOf: url)))
    }

    private static func pcm(_ url: URL, plan: SoundConversionPlan) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        defer { file.close() }
        let format = file.processingFormat
        guard file.length == plan.frames, format.sampleRate == Double(plan.sampleRate),
              format.channelCount == UInt32(plan.channels), file.length <= 48_000,
              let data = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { throw Failure("wrong file extent") }
        try file.read(into: data)
        guard Int64(data.frameLength) == plan.frames, let samples = data.floatChannelData
        else { throw Failure("short WAV decode") }
        var values: [Float] = []
        for i in 0..<Int(data.frameLength) {
            for c in 0..<plan.channels { values.append(samples[c][i]) }
        }
        return values
    }
}
#endif
