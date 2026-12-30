// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

/// Diagnostic only. Compare the native sample rate, the export sample rate,
/// and an exact PCM48k source proxy on the same short authored composition.
/// No candidate samples enter production, and no existing gate is relaxed.
@MainActor
enum DebugScaledPCMProbe {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static func proxy(source: URL, to url: URL) throws {
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let fmt = file.processingFormat
        guard file.length == 32_000, fmt.sampleRate == 16_000, fmt.channelCount == 1,
              let input = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32_000),
              let dest = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: fmt, to: dest) else {
            throw Failure(detail: "Cannot create exact diagnostic proxy.")
        }
        try file.read(into: input, frameCount: 32_000)
        guard input.frameLength == 32_000, let plane = input.floatChannelData?[0] else {
            throw Failure(detail: "Incomplete native source.")
        }
        let outputFile = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        converter.primeMethod = .normal
        var consumed = 0, emitted = 0, finished = false
        for _ in 0..<32 {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: dest, frameCapacity: 4096) else {
                throw Failure(detail: "Cannot allocate proxy buffer.")
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, ioStatus in
                let take = min(32_000 - consumed, Int(requested))
                guard take > 0 else { ioStatus.pointee = .endOfStream; return nil }
                guard let chunk = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(take)),
                      let target = chunk.floatChannelData?[0] else { ioStatus.pointee = .noDataNow; return nil }
                target.update(from: plane.advanced(by: consumed), count: take)
                chunk.frameLength = AVAudioFrameCount(take)
                consumed += take
                ioStatus.pointee = .haveData
                return chunk
            }
            if let error { throw error }
            guard status != .error, emitted + Int(output.frameLength) <= 96_000 else {
                throw Failure(detail: "Unexpected proxy conversion extent.")
            }
            if output.frameLength > 0 { try outputFile.write(from: output); emitted += Int(output.frameLength) }
            if status == .endOfStream { finished = true; break }
        }
        guard finished, consumed == 32_000, emitted == 96_000, outputFile.length == 96_000 else {
            throw Failure(detail: "Proxy length does not match physical source duration.")
        }
    }

    private static func measure(_ prepared: PreparedMedia, rate: Int, expected: [Range<Int>]) async throws -> [String: Any] {
        let player = prepared.makePlayerItem()
        let asset = player.asset
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = player.audioMix
        if let pitch = prepared.timePitch { output.audioTimePitchAlgorithm = pitch }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "No diagnostic mixer.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Diagnostic reader failed.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let scale = 48_000 / rate
        func idx(_ t: CMTime) throws -> Int {
            let frame = CMTimeConvertScale(t, timescale: Int32(rate), method: .roundHalfAwayFromZero)
            guard t.isNumeric, t.epoch == 0, let v = Int(exactly: frame.value), abs(v) <= rate * 10 else {
                throw Failure(detail: "Invalid diagnostic timestamp.")
            }
            return v
        }
        var seen = [Bool](repeating: false, count: rate * 5)
        var samples = [Int16](repeating: 0, count: seen.count)
        var rows: [[String: Int]] = []
        var duplicates = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let count = CMSampleBufferGetNumSamples(sample)
            let raw = try idx(CMSampleBufferGetPresentationTimeStamp(sample))
            let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            let low = try idx(start), high = try idx(start + CMSampleBufferGetOutputDuration(sample))
            guard count > 0, count <= rate * 4, rows.count < 4096,
                  let block = CMSampleBufferGetDataBuffer(sample),
                  CMBlockBufferGetDataLength(block) == count * 4 else {
                throw Failure(detail: "Invalid diagnostic PCM layout.")
            }
            rows.append(["raw": raw * scale, "count": count * scale, "low": low * scale, "high": high * scale])
            let a = max(0, raw, low), b = min(seen.count, raw + count, high)
            if a >= b { continue }
            var values = [Int16](repeating: 0, count: (b-a)*2)
            guard values.withUnsafeMutableBytes({ bytes -> OSStatus in
                guard let p = bytes.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: (a-raw)*4, dataLength: (b-a)*4, destination: p)
            }) == noErr else { throw Failure(detail: "Diagnostic sample copy.") }
            for i in a..<b {
                if seen[i] { duplicates += 1 }
                seen[i] = true; samples[i] = Int16(littleEndian: values[(i-a)*2])
            }
        }
        let ranges: [[String: Any]] = expected.map { r in
            let a = r.lowerBound / scale, b = r.upperBound / scale
            let missing = (a..<b).filter { !seen[$0] }
            let tailStart = max(a,b - rate / 10)
            let tail = samples[tailStart..<b].map { Double($0) / 32768 }
            return ["start48": r.lowerBound, "end48": r.upperBound,
                    "missing48": missing.count * scale,
                    "firstMissing48": missing.first.map { $0 * scale } ?? -1,
                    "lastMissing48": missing.last.map { $0 * scale } ?? -1,
                    "rmsLast100ms": sqrt(tail.reduce(0) { $0 + $1*$1 } / Double(tail.count)),
                    "nonzeroLast100ms": tail.filter { abs($0) > 0.00001 }.count]
        }
        return ["rate": rate, "status": reader.status.rawValue, "rows": rows,
                "duplicates": duplicates, "expected": ranges]
    }

    static func run(project: Project, audio: MediaAsset, source: URL, original: Data, root: URL) async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-scaled-pcm-diagnostic.json")
        var rows: [[String: Any]] = []
        func record(_ row: [String: Any]) throws {
            rows.append(row)
            let value: [String: Any] = ["schema": "SCALED_PCM_DIAGNOSTIC_V1", "probes": rows]
            try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: destination, options: .atomic)
        }
        let proxyURL = root.appendingPathComponent("pitch-proxy-48k.wav")
        try proxy(source: source, to: proxyURL)
        let proxyAsset = try await MediaPipeline.importFile(proxyURL)
        defer { try? MediaPipeline.discardUncommittedImport(proxyAsset) }
        let proxySource = try MediaPipeline.mediaURL(for: proxyAsset)
        let proxyFile = try AVAudioFile(forReading: proxySource)
        guard proxyAsset.durationTicks == audio.durationTicks, proxyFile.length == 96_000,
              proxyFile.fileFormat.sampleRate == 48_000 else { throw Failure(detail: "Proxy import changed duration.") }
        try record(["probe": "proxy", "frames": proxyFile.length, "rate": proxyFile.fileFormat.sampleRate])
        // Same clip maps, pitch and picture track. Substitute only the audio
        // asset. The second fixture includes real empty timeline intervals.
        var gap = project
        gap.clips.removeAll { $0.assetID == audio.id }
        gap.clips += [Clip(assetID: audio.id, sourceDurationTicks: 1200, timelineStartTicks: 240, track: 1, playbackSpeed: .double),
                      Clip(assetID: audio.id, sourceDurationTicks: 600, timelineStartTicks: 1200, track: 2, playbackSpeed: .half)]
        gap.audioPitch = .followSpeed
        for (name, graph, ranges) in [
            ("continuous", project, [0..<240_000]),
            ("gaps", gap, [19_200..<67_200, 96_000..<192_000])
        ] {
            for mode in TimelineAudioPitch.allCases where name == "continuous" || mode == .followSpeed {
                for useProxy in [false, true] {
                    var candidate = graph
                    candidate.audioPitch = mode
                    if useProxy {
                        candidate.assets.removeAll { $0.id == audio.id }
                        candidate.assets.append(proxyAsset)
                        for i in candidate.clips.indices where candidate.clips[i].assetID == audio.id {
                            candidate.clips[i].assetID = proxyAsset.id
                        }
                    }
                    do {
                        let prepared = try await MediaPipeline.prepare(candidate)
                        for rate in [16_000, 48_000] {
                            var row: [String: Any] = ["graph": name, "pitch": String(describing: mode), "proxy": useProxy, "rate": rate]
                            do { row["result"] = try await measure(prepared, rate: rate, expected: ranges) }
                            catch is CancellationError { throw CancellationError() }
                            catch { row["error"] = error.localizedDescription }
                            try record(row)
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch { try record(["graph": name, "pitch": String(describing: mode), "proxy": useProxy, "error": error.localizedDescription]) }
                }
            }
        }
        try record(["sourceUnchanged": try Data(contentsOf: source) == original])
    }
}
#endif
