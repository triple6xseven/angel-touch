#if DEBUG
// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

/// Independent frequency measurement of decoded synthetic test PCM.
@MainActor
enum DebugPitchSmoke {
    struct Failure: LocalizedError {
        var detail: String
        var errorDescription: String? { detail }
    }

    private struct Probe {
        let frequency: Int
        let ratio: Double
        let rms: Double
        let count: Int
        let concentration: Double
    }

    private static func probe(asset: AVAsset, start: Double, mix: AVAudioMix? = nil,
                              algorithm: AVAudioTimePitchAlgorithm? = nil) async throws -> Probe {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw Failure(detail: "Pitch probe has no audio track.") }
        let reader = try AVAssetReader(asset: asset)
        let rate = 48_000
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                       duration: CMTime(value: 19_200, timescale: 48_000))
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = mix
        if let algorithm { output.audioTimePitchAlgorithm = algorithm }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "Pitch probe reader is unavailable.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Pitch probe did not start.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var pcm: [Double] = []
        pcm.reserveCapacity(24_000)
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure(detail: "Missing pitch PCM.") }
            let bytes = CMBlockBufferGetDataLength(block)
            guard bytes > 0, bytes.isMultiple(of: 4), pcm.count + bytes/4 <= 24_000 else {
                throw Failure(detail: "Unexpected PCM bounds.")
            }
            var buffer = [Int16](repeating: 0, count: bytes/2)
            let result = buffer.withUnsafeMutableBytes { raw -> OSStatus in
                guard let address = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: address)
            }
            guard result == noErr else { throw Failure(detail: "PCM copy failed.") }
            for index in stride(from: 0, to: buffer.count, by: 2) {
                pcm.append(Double(Int16(littleEndian: buffer[index])) / 32768)
            }
        }
        guard reader.status == .completed, (17_000...22_000).contains(pcm.count) else {
            throw Failure(detail: "Pitch probe truncated: \(pcm.count) frames.")
        }
        let rms = sqrt(pcm.reduce(0) { $0 + $1*$1 } / Double(pcm.count))
        guard rms > 0.01 else { throw Failure(detail: "Pitch probe silent.") }
        // Hann-windowed Goertzel search around independently expected bands.
        let samples = pcm.enumerated().map { index, value in
            value * (0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(pcm.count-1)))
        }
        func energy(_ frequency: Int) -> Double {
            let coefficient = 2*cos(2 * .pi * Double(frequency) / Double(rate))
            var prior = 0.0, older = 0.0
            for value in samples {
                let current = value + coefficient*prior - older
                older = prior; prior = current
            }
            return max(0, prior*prior + older*older - coefficient*prior*older)
        }
        var bands: [(Int,Double)] = []
        for center in [220,440,880] {
            var best = (center,0.0)
            for frequency in stride(from:center-20, through:center+20, by:5) {
                let power = energy(frequency)
                if power > best.1 { best = (frequency,power) }
            }
            bands.append(best)
        }
        bands.sort { $0.1 > $1.1 }
        let total = samples.reduce(0) { $0 + $1*$1 } * Double(samples.count)
        return Probe(frequency: bands[0].0, ratio: bands[0].1/max(1e-12,bands[1].1), rms: rms, count: pcm.count, concentration: bands[0].1/max(1e-12,total))
    }

    static func run(video: MediaAsset, audio: MediaAsset, root: URL) async throws -> String {
        let source = try MediaPipeline.mediaURL(for: audio)
        let original = try Data(contentsOf: source)
        let reference = try await probe(asset: AVURLAsset(url:source),start:0.3)
        guard abs(reference.frequency-440)<=5, reference.concentration>0.15 else { throw Failure(detail: "Reference test tone is invalid.") }
        let fast = Clip(assetID: video.id, sourceDurationTicks: 1200, playbackSpeed: .double)
        let slow = Clip(assetID: video.id, sourceDurationTicks: 1200, timelineStartTicks: 600, playbackSpeed: .half)
        let fastAudio = Clip(assetID: audio.id, sourceDurationTicks: 1200, track: 1, playbackSpeed: .double)
        let slowAudio = Clip(assetID: audio.id, sourceDurationTicks: 1200, timelineStartTicks: 600, track: 2, playbackSpeed: .half)
        var project = Project(assets: [video,audio], clips: [fast,slow,fastAudio,slowAudio], canvasWidth: 320,canvasHeight: 180)
        var details: [String] = []
        var failures: [String] = []
        for mode in TimelineAudioPitch.allCases {
            project.audioPitch = mode
            let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
            guard reopened == project else { throw Failure(detail: "Pitch mode not persisted.") }
            let prepared = try await MediaPipeline.prepare(reopened)
            let player = prepared.makePlayerItem()
            let expected: AVAudioTimePitchAlgorithm = mode == .preserve ? .spectral : .varispeed
            guard player.audioTimePitchAlgorithm == expected, prepared.timePitch == expected else {
                throw Failure(detail: "Preview and export pitch policies differ.")
            }
            let stem = mode == .preserve ? "preserve" : "follow"
            let movie = root.appendingPathComponent("pitch-\(stem).mp4")
            let sound = root.appendingPathComponent("pitch-\(stem).m4a")
            // Run the independent output paths even when one fails. A single
            // native M4A timing error must not hide a caption writer error (or
            // vice versa). The overall receipt still fails on any error.
            func retain(_ output: URL) throws {
                let proof = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-"+output.lastPathComponent)
                if FileManager.default.fileExists(atPath:proof.path) { try FileManager.default.removeItem(at:proof) }
                try FileManager.default.copyItem(at:output,to:proof)
            }
            var inputs: [(String,AVAsset,AVAudioMix?,AVAudioTimePitchAlgorithm?)] = [
                ("pre-encode",player.asset,player.audioMix,expected)
            ]
            func recordFailure(_ path: String, _ error: Error) throws {
                try Task.checkCancellation()
                failures.append("\(stem) \(path): \(error.localizedDescription)")
            }
            do {
                try await MediaPipeline.export(prepared, to: movie)
                try retain(movie)
                let encoded = AVURLAsset(url: movie)
                let length = try await encoded.load(.duration).seconds
                guard abs(length-5)<0.08 else { throw Failure(detail: "MP4 duration \(length).") }
                inputs.append(("MP4",encoded,nil,nil))
            } catch { try recordFailure("MP4",error) }
            do {
                _ = try await QuickOutput.audio(prepared, durationTicks: 3000, to: sound)
                try retain(sound)
                let encoded = AVURLAsset(url: sound)
                let length = try await encoded.load(.duration).seconds
                guard abs(length-5)<0.065 else { throw Failure(detail: "M4A duration \(length).") }
                inputs.append(("M4A",encoded,nil,nil))
            } catch { try recordFailure("M4A",error) }
            if mode == .followSpeed {
                do {
                    guard let plan = try CaptionBurnPlan.make(project: reopened, style: .classic) else {
                        throw Failure(detail: "Captioned pitch output fixture was not exercised.")
                    }
                    let captioned = root.appendingPathComponent("pitch-captioned.mp4")
                    try await MediaPipeline.export(prepared, to: captioned, captionPlan: plan)
                    try retain(captioned)
                    let asset = AVURLAsset(url: captioned)
                    let length = try await asset.load(.duration).seconds
                    guard abs(length-5)<0.08 else { throw Failure(detail: "Captioned pitch duration \(length).") }
                    inputs.append(("captioned", asset,nil,nil))
                } catch { try recordFailure("captioned",error) }
            }
            if inputs.count != (mode == .followSpeed ? 4 : 3) {
                failures.append("\(stem): missing verified output paths (\(inputs.count)).")
            }
            for (name,av,mix,algorithm) in inputs {
                do {
                    let a = try await probe(asset: av,start: 0.24,mix:mix,algorithm:algorithm)
                    let b = try await probe(asset: av,start: 3.2,mix:mix,algorithm:algorithm)
                    let expectedA = mode == .preserve ? 440 : 880
                    let expectedB = mode == .preserve ? 440 : 220
                    guard abs(a.frequency-expectedA)<=15, abs(b.frequency-expectedB)<=15,
                          a.ratio>4,b.ratio>4, a.concentration>0.04,b.concentration>0.04 else {
                        throw Failure(detail: "frequency \(a.frequency)/\(b.frequency) Hz, ratios \(a.ratio)/\(b.ratio), concentration \(a.concentration)/\(b.concentration), expected \(expectedA)/\(expectedB).")
                    }
                    details.append("\(stem) \(name): \(a.frequency)/\(b.frequency) Hz, RMS \(a.rms)/\(b.rms), ratio \(a.ratio)/\(b.ratio), samples \(a.count)/\(b.count), concentration \(a.concentration)/\(b.concentration)")
                } catch { try recordFailure(name+" probe",error) }
            }
        }
        guard failures.isEmpty else {
            throw Failure(detail: failures.joined(separator:" | ") + " | Passed independent probes: " + details.joined(separator:"; "))
        }
        guard try Data(contentsOf: source) == original else { throw Failure(detail: "Pitch edit modified original.") }
        return " | AUDIO_PITCH_V1: 440Hz test tone at 2×/0.5×; shared spectral/varispeed policy; 5s duration preserved; original unchanged. " + details.joined(separator:"; ")
    }
}
#endif
