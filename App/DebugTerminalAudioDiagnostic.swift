// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia

/// Synthetic-fixture-only diagnosis of the exact 3 ms missing at the end of
/// the unity-rate segment. This never contributes samples to production output.
@MainActor
enum DebugTerminalAudioDiagnostic {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    /// Distinct asymmetric source; compare bounded production conversion
    /// against a separate decode/converter starting at the physical origin.
    /// Both common-grid and one-frame off-grid suffixes must match including
    /// the pre-AAC overlap. A repeated tone or RMS alone could hide a shift.
    static func qualifyPhase(root: URL, original: Data) async throws -> String {
        guard original.count == 64_044 else { throw Failure(detail: "Invalid phase fixture header.") }
        var bytes = Data(original.prefix(44))
        var state: UInt32 = 0x7f31_2ab1
        for i in 0..<32_000 {
            state = state &* 1_664_525 &+ 1_013_904_223
            let noise = Double(Int32(state >> 16) - 32_768) / 32_768
            let x = Double(i)
            let value = Int16((10_000 * sin(x * 0.051 + x*x*0.000002)
                              + 4_000 * noise + Double((i / 79) % 7 - 3) * 700).rounded())
            var word = value.littleEndian
            withUnsafeBytes(of: &word) { bytes.append(contentsOf: $0) }
        }
        let url = root.appendingPathComponent("asymmetric-terminal.wav")
        try bytes.write(to: url, options: .atomic)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let fmt = file.processingFormat
        guard file.length == 32_000, fmt.sampleRate == 16_000, fmt.channelCount == 1,
              let input = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32_000),
              let dest = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                       channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: fmt, to: dest)
        else { throw Failure(detail: "Cannot create full-origin phase witness.") }
        try file.read(into: input, frameCount: 32_000)
        guard input.frameLength == 32_000, let plane = input.floatChannelData?[0] else {
            throw Failure(detail: "Incomplete full-origin phase witness.")
        }
        converter.primeMethod = .normal
        var consumed = 0, reference: [Float] = [], finished = false
        for _ in 0..<32 {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: dest, frameCapacity: 4096) else {
                throw Failure(detail: "Cannot allocate phase reference.")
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
            guard status != .error, let samples = output.floatChannelData?[0],
                  reference.count + Int(output.frameLength) <= 96_000 else {
                throw Failure(detail: "Unexpected full-origin conversion extent.")
            }
            reference.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            if status == .endOfStream { finished = true; break }
        }
        guard finished, consumed == 32_000, reference.count == 96_000,
              reference.allSatisfy(\.isFinite) else { throw Failure(detail: "Incomplete source-origin conversion.") }
        // Verify a source landmark far from the converter's initialization
        // or endpoint; this fixture's asymmetric low-frequency component
        // makes the one-frame-shift control readily distinguishable.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Failure(detail: "Phase witness track missing.")
        }
        var comparisons: [[String: Any]] = []
        for start in [Int64(95_856), 95_855, 95_712] {
            let window = start..<96_000
            guard let observed = try await TimelinePCMExport.nativeMonoSuffix(url: url, track: track, window: window),
                  observed.count == window.count else { throw Failure(detail: "Bounded native suffix unavailable.") }
            let expected = reference[Int(start)..<96_000]
            let errors = zip(observed, expected).map { Double($0 - $1) }
            let shifted = zip(observed, reference[(Int(start)-1)..<95_999]).map { Double($0 - $1) }
            let rms = sqrt(errors.reduce(0) { $0 + $1*$1 } / Double(errors.count))
            let shiftedRMS = sqrt(shifted.reduce(0) { $0 + $1*$1 } / Double(shifted.count))
            let maxError = errors.map(abs).max() ?? .infinity
            guard rms < 0.0003, maxError < 0.0015, shiftedRMS > max(0.005, rms * 8) else {
                throw Failure(detail: "Bounded source phase mismatch at \(start): \(rms)/\(maxError), shift \(shiftedRMS).")
            }
            comparisons.append(["start": start, "count": observed.count,
                                "rmsError": rms, "maxError": maxError, "oneFrameShiftRMS": shiftedRMS])
        }
        let refused = try await TimelinePCMExport.nativeMonoSuffix(url: url, track: track, window: 95_856..<95_997)
        guard refused == nil, try Data(contentsOf: url) == bytes else {
            throw Failure(detail: "Interior suffix accepted or source changed.")
        }
        let report: [String: Any] = ["schema": "NATIVE_MONO_PHASE_V1", "fullOriginFrames": reference.count,
                                    "comparisons": comparisons, "interiorRefused": true, "sourceUnchanged": true]
        let receipt = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-terminal-phase-witness.json")
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: receipt, options: .atomic)
        return " | NATIVE_MONO_PHASE_V1: asymmetric 16 kHz source against 96,000-frame origin conversion; on/off-grid suffixes and overlap match, deliberate one-frame shift fails, interior suffix refused."
    }

    static func run(url: URL, original: Data, phase: String = "before-export") async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(phase == "before-export" ? "Angel-terminal-audio-diagnostic.json" : "Angel-terminal-audio-diagnostic-post.json")
        var probes: [[String: Any]] = []
        func record(_ name: String, _ detail: [String: Any]) throws {
            var row = detail
            row["probe"] = name
            probes.append(row)
            let data = try JSONSerialization.data(withJSONObject: [
                "schema": "TERMINAL_SOURCE_DIAGNOSTIC_V1",
                "phase": phase,
                "sourceNativeFrames": 32_000,
                "sourceTailNative": [31_952, 32_000],
                "sourceTailOutput": [95_856, 96_000],
                "timelineTailOutput": [131_856, 132_000],
                "probes": probes
            ], options: [.prettyPrinted, .sortedKeys])
            try data.write(to: destination, options: .atomic)
        }
        // The known diagnostic generator emits 16-bit mono RIFF with a 44-byte
        // header. Read its final 48 raw values independently of native decode.
        guard original.count == 64_044, original.prefix(4) == Data("RIFF".utf8),
              original[36..<40] == Data("data".utf8) else {
            throw Failure(detail: "Unexpected source fixture byte layout.")
        }
        let raw = (31_952..<32_000).map { frame -> Int16 in
            let i = 44 + frame * 2
            return Int16(bitPattern: UInt16(original[i]) | (UInt16(original[i + 1]) << 8))
        }
        func rms(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            return sqrt(values.reduce(0) { $0 + $1 * $1 } / Double(values.count))
        }
        let expectedRMS = rms(raw.map { Double($0) / 32_768 })
        try record("raw-wav", ["count": raw.count, "rms": expectedRMS, "nonzero": raw.filter { $0 != 0 }.count])

        // AVAudioFile exposes the source frame index, without the composition
        // timeRange or an output-rate sample clock.
        do {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
            let format = file.processingFormat
            guard format.sampleRate == 16_000, format.channelCount == 1, file.length == 32_000,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48) else {
                throw Failure(detail: "Unexpected AVAudioFile source format or length.")
            }
            file.framePosition = 31_952
            try file.read(into: buffer, frameCount: 48)
            guard let channel = buffer.int16ChannelData?[0] else { throw Failure(detail: "No Int16 source data.") }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            try record("avAudioFile-native-tail", [
                "sampleRate": format.sampleRate, "channels": Int(format.channelCount),
                "fileLength": file.length, "readCount": samples.count,
                "positionAfterRead": file.framePosition, "equalsRaw": samples == raw,
                "rms": rms(samples.map { Double($0) / 32_768 })
            ])
        } catch { try record("avAudioFile-native-tail", ["error": error.localizedDescription]) }

        // Test an independent, explicitly flushed conversion on a bounded
        // 4096-frame window ending exactly at the source's final frame. Report
        // output extent and last 144 values; do not make a recovery decision.
        var convertedTails: [String: [Float]] = [:]
        for (primeName, primeMethod) in [("none", AVAudioConverterPrimeMethod.none), ("normal", AVAudioConverterPrimeMethod.normal)] {
        do {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let inputFormat = file.processingFormat
            guard inputFormat.sampleRate == 16_000, inputFormat.channelCount == 1,
                  file.length == 32_000,
                  let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 4096),
                  let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                   channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw Failure(detail: "Cannot create bounded native converter.")
            }
            file.framePosition = 32_000 - 4096
            try file.read(into: input, frameCount: 4096)
            guard input.frameLength == 4096, let source = input.floatChannelData?[0] else {
                throw Failure(detail: "Native converter input incomplete.")
            }
            converter.primeMethod = primeMethod
            var consumed = 0, converted: [Float] = [], statuses: [Int] = []
            for _ in 0..<8 {
                try Task.checkCancellation()
                guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096) else {
                    throw Failure(detail: "Cannot allocate diagnostic output.")
                }
                var conversionError: NSError?
                let status = converter.convert(to: output, error: &conversionError) { requested, ioStatus in
                    let count = min(Int(requested), 4096 - consumed)
                    guard count > 0 else {
                        ioStatus.pointee = .endOfStream
                        return nil
                    }
                    guard let chunk = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count)),
                          let plane = chunk.floatChannelData?[0] else {
                        ioStatus.pointee = .noDataNow
                        return nil
                    }
                    plane.update(from: source.advanced(by: consumed), count: count)
                    chunk.frameLength = AVAudioFrameCount(count)
                    consumed += count
                    ioStatus.pointee = .haveData
                    return chunk
                }
                statuses.append(Int(status.rawValue))
                if let conversionError { throw conversionError }
                guard status != .error, let plane = output.floatChannelData?[0],
                      converted.count + Int(output.frameLength) <= 16_384 else {
                    throw Failure(detail: "Unexpected native conversion output.")
                }
                converted.append(contentsOf: UnsafeBufferPointer(start: plane, count: Int(output.frameLength)))
                if status == .endOfStream { break }
            }
            let tail = Array(converted.suffix(144))
            let exact = converted.count >= 12_288 ? Array(converted[12_144..<12_288]) : []
            convertedTails[primeName] = exact
            // Compare original native positions against resampled positions at
            // several offsets. A frame count alone cannot establish phase.
            let offsets = [0, 32, 96, 109, 128]
            let alignment = offsets.compactMap { offset -> [String: Any]? in
                guard 3500 * 3 + offset < converted.count else { return nil }
                let diffs = (512..<3500).map { i in Double(converted[i * 3 + offset] - source[i]) }
                return ["offset": offset, "rmsError": rms(diffs)]
            }
            try record("avAudioConverter-tail-\(primeName)", [
                "primeLeading": converter.primeInfo.leadingFrames, "primeTrailing": converter.primeInfo.trailingFrames,
                "alignment": alignment, "exactWindowCount": exact.count, "exactWindowRMS": rms(exact.map(Double.init)),
                "inputCount": consumed, "outputCount": converted.count, "expectedOutputCount": 12_288,
                "statusSequence": statuses, "tailCount": tail.count,
                "tailRMS": rms(tail.map(Double.init)), "tailNonzero": tail.filter { abs($0) > 0.00001 }.count,
                "finite": converted.allSatisfy(\.isFinite)
            ])
        } catch { try record("avAudioConverter-tail-\(primeName)", ["error": error.localizedDescription]) }
        }

        // Same source, two requested output formats and two read intervals.
        // The bounded 48 kHz read matches the previously failed recovery path.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let track = try await asset.loadTracks(withMediaType: .audio).first
        guard let track else { throw Failure(detail: "No diagnostic audio track.") }
        let range = try await track.load(.timeRange)
        try record("track-range", ["trackID": Int(track.trackID),
            "start": range.start.seconds, "duration": range.duration.seconds])
        for (rate, channels) in [(16_000, 1), (48_000, 2)] {
            for bounded in [false, true] {
                let name = "track-reader-\(rate)-\(bounded ? "bounded" : "full")"
                do {
                    let reader = try AVAssetReader(asset: asset)
                    if bounded {
                        reader.timeRange = CMTimeRange(start: CMTime(value: 87_664, timescale: 48_000),
                            end: CMTime(value: 96_000, timescale: 48_000))
                    }
                    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                        AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ])
                    output.alwaysCopiesSampleData = false
                    guard reader.canAdd(output) else { throw Failure(detail: "Reader cannot add output.") }
                    reader.add(output)
                    guard reader.startReading() else { throw reader.error ?? Failure(detail: "Cannot start reader.") }
                    defer { if reader.status == .reading { reader.cancelReading() } }
                    var rows: [[String: Any]] = [], total = 0, tailValues: [Double] = []
                    while let sample = output.copyNextSampleBuffer() {
                        try Task.checkCancellation()
                        let count = CMSampleBufferGetNumSamples(sample)
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        let effective = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                        let duration = CMSampleBufferGetOutputDuration(sample)
                        guard let desc = CMSampleBufferGetFormatDescription(sample),
                              let f = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
                              let block = CMSampleBufferGetDataBuffer(sample),
                              f.mSampleRate == Double(rate), f.mChannelsPerFrame == UInt32(channels),
                              f.mBitsPerChannel == 16, count > 0, count <= rate * 2,
                              CMBlockBufferGetDataLength(block) == count * channels * 2,
                              pts.isNumeric, effective.isNumeric, duration.isNumeric,
                              rows.count < 4096 else { throw Failure(detail: "Unexpected diagnostic PCM layout.") }
                        let raw = CMTimeConvertScale(pts, timescale: Int32(rate), method: .roundHalfAwayFromZero).value
                        let low = CMTimeConvertScale(effective, timescale: Int32(rate), method: .roundHalfAwayFromZero).value
                        let high = CMTimeConvertScale(effective + duration, timescale: Int32(rate), method: .roundHalfAwayFromZero).value
                        rows.append(["rawStart": raw, "count": count, "effectiveStart": low, "effectiveEnd": high])
                        total += count
                        let start = max(low, Int64(rate * 2 - rate * 3 / 1000))
                        let end = min(high, Int64(rate * 2))
                        if start < end, start >= raw, end <= raw + Int64(count) {
                            let n = Int(end - start) * channels
                            var pcm = [Int16](repeating: 0, count: n)
                            let copied = pcm.withUnsafeMutableBytes { bytes -> OSStatus in
                                guard let address = bytes.baseAddress else { return -1 }
                                return CMBlockBufferCopyDataBytes(block, atOffset: Int(start - raw) * channels * 2,
                                    dataLength: n * 2, destination: address)
                            }
                            guard copied == noErr else { throw Failure(detail: "Cannot copy diagnostic PCM.") }
                            tailValues.append(contentsOf: pcm.map { Double(Int16(littleEndian: $0)) / 32_768 })
                        }
                    }
                    var comparison: [[String: Any]] = []
                    if rate == 48_000, bounded, tailValues.count == 288 {
                        let reference = stride(from: 0, to: 288, by: 2).map { tailValues[$0] }
                        for (primeName, samples) in convertedTails.sorted(by: { $0.key < $1.key }) where samples.count == 144 {
                            let errors = zip(reference, samples).map { abs($0 - Double($1)) }
                            comparison.append(["prime": primeName, "rmsError": rms(errors), "maxAbsError": errors.max() ?? 0])
                        }
                    }
                    try record(name, ["status": reader.status.rawValue, "error": reader.error?.localizedDescription ?? "",
                        "buffers": rows.count, "first": rows.first ?? [:], "last": Array(rows.suffix(4)),
                        "totalFrames": total, "tailSampleValues": tailValues.count, "tailRMS": rms(tailValues),
                        "converterComparison": comparison])
                } catch { try record(name, ["error": error.localizedDescription]) }
            }
        }
        try record("finished", ["sourceUnchanged": try Data(contentsOf: url) == original])
    }
}
#endif
