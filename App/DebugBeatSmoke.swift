// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import EditingCore

/// Native local PCM qualification. The inputs are original diagnostic gated
/// sine-wave pulses and continuous tone, not music or game recordings. No
/// audio generator, remote service, actual video renderer, or user media.
@MainActor
enum DebugBeatSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static let rate = 16_000
    private static let length = 12
    private static let tolerance = 0.03

    static func run() async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-beat-" + UUID().uuidString,
                                                                 isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let regular = root.appendingPathComponent("diagnostic-pulses.wav")
        let constant = root.appendingPathComponent("diagnostic-constant.wav")
        let irregular = root.appendingPathComponent("diagnostic-irregular.wav")

        // A 120 BPM diagnostic pulse train, 60ms active duration each,
        // starting after real silence. Omit the ninth pulse at 4.24s.
        // Energy must be calculated per channel before aggregation: both
        // tracks contain identical magnitude and opposite signal phase.
        let onsets = (0..<24).filter { $0 != 8 }.map { 0.24 + Double($0) * 0.5 }
        try writeWave(regular, onsets: onsets)
        try writeWave(constant, onsets: [], continuous: true)
        let irregularOnsets: [Double] = [0.24, 0.58, 1.76, 2.16, 3.14, 3.82,
                                         5.30, 5.66, 6.54, 7.66, 8.18, 9.54, 10.36, 11.44]
        try writeWave(irregular, onsets: irregularOnsets)

        let started = ProcessInfo.processInfo.systemUptime
        let full = try await AudioEvidence.beatSamples(url: regular, start: 0, duration: Double(length))
        let decodeMS = (ProcessInfo.processInfo.systemUptime - started) * 1_000
        try checkBins(full, duration: Double(length))
        guard full.count == 600, let first = full.first, let last = full.last,
              abs(first.time - 0.01) < 1e-6, abs(last.time - 11.99) < 1e-6,
              first.audioRMS == 0,
              full.contains(where: { abs($0.time - 0.25) < 1e-6 && ($0.audioRMS ?? 0) > 0.5 }) else {
            throw Failure(detail: "Native beat PCM did not return 20ms relative bins or canceled anti-phase stereo energy.")
        }
        let fullAnalysis = BeatAnalyzer.analyze(samples: full, duration: Double(length))
        try checkRegular(fullAnalysis, onsets: onsets, omitted: 4.24)

        // A partial final bin must be centered at its actual selected length,
        // not at the nominal 20ms boundary. These three bins lie wholly
        // within the same anti-phase diagnostic pulse.
        let partial = try await AudioEvidence.beatSamples(url: regular, start: 1.24, duration: 0.053)
        try checkBins(partial, duration: 0.053)
        guard partial.count == 3, abs(partial[0].time - 0.01) < 1e-6,
              abs(partial[1].time - 0.03) < 1e-6, abs(partial[2].time - 0.0465) < 1e-6,
              partial.allSatisfy({ ($0.audioRMS ?? 0) > 0.5 }) else {
            throw Failure(detail: "Beat PCM failed the anti-phase, nonzero-source, shorter-final-bin control.")
        }

        // The source ends at 12s. Only the first of these three requested
        // bins is fully covered; do not pad the partial/out-of-track bins
        // with synthetic silence (which could rearm the beat detector).
        let uncovered = try await AudioEvidence.beatSamples(url: regular, start: 11.97, duration: 0.06)
        try checkBins(uncovered, duration: 0.06)
        guard uncovered.count == 1, abs(uncovered[0].time - 0.01) < 1e-6,
              uncovered[0].audioRMS == 0 else {
            throw Failure(detail: "Beat PCM manufactured covered observations across the end of the source.")
        }

        let trimmedStart = 1.0, duration = 9.0
        let trimmedBins = try await AudioEvidence.beatSamples(url: regular, start: trimmedStart, duration: duration)
        try checkBins(trimmedBins, duration: duration)
        let trimmedOnsets = onsets.filter { $0 >= trimmedStart && $0 < trimmedStart + duration }
            .map { $0 - trimmedStart }
        guard trimmedBins.count == 450 else {
            throw Failure(detail: "The selected source range did not produce actual beat observations.")
        }
        let trimmedAnalysis = BeatAnalyzer.analyze(samples: trimmedBins, duration: duration)
        try checkRegular(trimmedAnalysis, onsets: trimmedOnsets, omitted: 4.24 - trimmedStart)

        // No beat grid must be inferred merely from energy. Constant tone
        // contains signal but not repeated attacks; irregular diagnostic
        // impulses are observations, not evidence of a stable tempo.
        let tone = try await AudioEvidence.beatSamples(url: constant, start: 0, duration: Double(length))
        try checkBins(tone, duration: Double(length))
        guard tone.count == 600, tone.allSatisfy({ ($0.audioRMS ?? 0) > 0.25 }) else {
            throw Failure(detail: "Constant-tone negative control was not actually decoded.")
        }
        let toneAnalysis = BeatAnalyzer.analyze(samples: tone, duration: Double(length))
        guard toneAnalysis.estimatedBPM == nil, toneAnalysis.markers.isEmpty else {
            throw Failure(detail: "Continuous non-rhythmic tone was interpreted as a beat guide.")
        }
        let uneven = try await AudioEvidence.beatSamples(url: irregular, start: 0, duration: Double(length))
        try checkBins(uneven, duration: Double(length))
        let irregularAnalysis = BeatAnalyzer.analyze(samples: uneven, duration: Double(length))
        guard uneven.count == 600, irregularAnalysis.estimatedBPM == nil,
              irregularAnalysis.markers.isEmpty else {
            throw Failure(detail: "Uneven diagnostic impulses were interpreted as a stable beat guide.")
        }

        // Qualify the actual editor scan using an imported audio asset. The
        // synthetic clip starts at source 1s, but occupies timeline 2s.
        let audioAsset = try await MediaPipeline.importFile(regular)
        defer { try? MediaPipeline.discardUncommittedImport(audioAsset) }
        guard audioAsset.kind == .audio else { throw Failure(detail: "Diagnostic WAV did not import as an audio asset.") }
        let originalURL = try MediaPipeline.mediaURL(for: audioAsset)
        let originalBytes = try Data(contentsOf: originalURL)
        let unit = Int64(Project.timescale)
        let bed = Clip(assetID: audioAsset.id, sourceStartTicks: unit,
                       sourceDurationTicks: 9 * unit, timelineStartTicks: 2 * unit, track: 1)
        let scanStarted = ProcessInfo.processInfo.systemUptime
        let scan = try await BeatScan.analyze(asset: audioAsset, clip: bed)
        let scanMS = (ProcessInfo.processInfo.systemUptime - scanStarted) * 1_000
        guard scan.observationCount == trimmedBins.count,
              let guide = scan.guide, guide.sourceClip == bed,
              let directGuide = BeatGuide(analysis: trimmedAnalysis, sourceClip: bed), guide == directGuide,
              guide.timelineTicks.count >= 6 else {
            throw Failure(detail: "Editor beat scan did not match direct decoding and timeline projection.")
        }
        let projected = trimmedAnalysis.markers.map {
            bed.timelineStartTicks + Int64(($0.time * Double(unit)).rounded())
        }
        guard guide.timelineTicks == projected,
              guide.timelineTicks.allSatisfy({ tick in
                  tick >= bed.timelineStartTicks && tick < bed.timelineStartTicks + bed.sourceDurationTicks
              }) else {
            throw Failure(detail: "Beat guide did not project already-trimmed relative times to the timeline offset.")
        }

        // A video clip is a metadata-only independent target here: source
        // media is not rendered. Its boundaries intentionally sit on guide
        // beats, so strict endpoint exclusion and real model split are tested.
        let ticks = guide.timelineTicks
        let video = MediaAsset(filename: "synthetic-video-target.mov", kind: .video, durationTicks: 10 * unit)
        let target = Clip(assetID: video.id, sourceStartTicks: 2 * unit,
                          sourceDurationTicks: ticks[5] - ticks[1], timelineStartTicks: ticks[1], track: 0)
        var project = Project(assets: [audioAsset, video], clips: [bed, target])
        try project.validate()
        guard BeatScan.isCurrent(scan, project: project),
              guide.nearest(to: ticks[1], within: 0, inside: target) == nil,
              guide.nearest(to: ticks[5], within: 0, inside: target) == nil,
              guide.nearest(to: ticks[3] + 5, within: 4, inside: target) == nil,
              let snap = guide.nearest(to: ticks[3] + 5, within: 5, inside: target),
              snap == ticks[3],
              guide.previous(before: snap) == ticks[2],
              guide.next(after: snap) == ticks[4] else {
            throw Failure(detail: "Nearest beat accepted an endpoint, exceeded tolerance, or missed an interior beat on another clip.")
        }

        let rightID = try project.split(clipID: target.id, atTimelineTick: snap)
        try project.validate()
        guard let left = project.clips.first(where: { $0.id == target.id }),
              let right = project.clips.first(where: { $0.id == rightID }),
              left.sourceStartTicks == target.sourceStartTicks,
              left.timelineStartTicks == target.timelineStartTicks,
              left.sourceDurationTicks == snap - target.timelineStartTicks,
              right.sourceStartTicks == left.sourceStartTicks + left.sourceDurationTicks,
              right.timelineStartTicks == snap,
              right.sourceDurationTicks + left.sourceDurationTicks == target.sourceDurationTicks,
              project.clips.contains(bed), project.assets.count == 2,
              BeatScan.isCurrent(scan, project: project) else {
            throw Failure(detail: "Beat split did not preserve the exact source duration/offset or invalidated unrelated audio guide.")
        }
        var stale = project
        guard let bedIndex = stale.clips.firstIndex(where: { $0.id == bed.id })
        else { throw Failure(detail: "Guide source disappeared after unrelated split.") }
        stale.clips[bedIndex].timelineStartTicks += 1
        guard !BeatScan.isCurrent(scan, project: stale),
              try Data(contentsOf: originalURL) == originalBytes else {
            throw Failure(detail: "Moving the guide source did not invalidate its projection, or edited media bytes changed.")
        }
        try Task.checkCancellation()

        return String(format: "Beat PCM: %d full 20ms bins, %d trimmed bins, partial-bin/anti-phase/uncovered-tail controls verified; %d observed markers at %.2f BPM with omitted attack not invented. Constant tone/irregular tempo rejected. Imported audio guide projected at +2s, exact interior split on different clip (%lld + %lld ticks), endpoint/tolerance/stale guide checks passed, original WAV byte-identical. Full 12s decode %.3f ms; selected 9s editor scan %.3f ms. Diagnostic tones only, no music/render/device accuracy claim.",
                      full.count, trimmedBins.count, fullAnalysis.markers.count, fullAnalysis.estimatedBPM ?? 0,
                      left.sourceDurationTicks, right.sourceDurationTicks, decodeMS, scanMS)
    }

    private static func checkBins(_ samples: [HighlightSample], duration: Double) throws {
        guard !samples.isEmpty, samples.allSatisfy({ sample in
            sample.time.isFinite && sample.time >= 0 && sample.time < duration &&
            sample.sceneActivity == nil && sample.textEvidence == nil &&
            (sample.audioRMS.map { $0.isFinite && (0...1).contains($0) } ?? false)
        }), zip(samples, samples.dropFirst()).allSatisfy({ $0.0.time < $0.1.time }) else {
            throw Failure(detail: "Beat PCM must be observed audio-only, finite, monotonic and source-relative.")
        }
    }

    private static func checkRegular(_ analysis: BeatAnalysis, onsets: [Double], omitted: Double) throws {
        guard let bpm = analysis.estimatedBPM, (116...124).contains(bpm),
              analysis.markers.count == onsets.count,
              zip(analysis.markers, onsets).allSatisfy({
                  abs($0.0.time - $0.1) <= tolerance
              }), !analysis.markers.contains(where: { abs($0.time - omitted) <= tolerance }) else {
            throw Failure(detail: "Expected real 120 BPM attack times with one gap; got BPM \(String(describing: analysis.estimatedBPM)), markers \(analysis.markers.map(\.time)).")
        }
    }

    private static func writeWave(_ path: URL, onsets: [Double], continuous: Bool = false) throws {
        let count = rate * length, pulseFrames = rate * 60 / 1_000
        let starts = onsets.map { Int(($0 * Double(rate)).rounded()) }
        var next = 0
        var data = Data()
        data.reserveCapacity(44 + count * 4)
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        func u32(_ v: UInt32) {
            var n = v.littleEndian
            withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        }
        func u16(_ v: UInt16) {
            var n = v.littleEndian
            withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        }
        text("RIFF"); u32(UInt32(36 + count * 4)); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(2)
        u32(UInt32(rate)); u32(UInt32(rate * 4)); u16(4); u16(16)
        text("data"); u32(UInt32(count * 4))
        for i in 0..<count {
            while next < starts.count && i >= starts[next] + pulseFrames { next += 1 }
            let active = next < starts.count && i >= starts[next]
            let gain: Double = continuous ? 0.45 : (active ? 0.82 : 0)
            let sample = Int16((sin(Double(i) / Double(rate) * 2 * .pi * 440)
                * gain * Double(Int16.max)).rounded())
            u16(UInt16(bitPattern: sample)); u16(UInt16(bitPattern: -sample))
        }
        try data.write(to: path, options: .atomic)
    }
}
#endif
