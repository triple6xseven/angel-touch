// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import EditingCore

/// Native audio-mix qualification. Two disposable original diagnostic tones,
/// not music or a user's recording, drive actual MP4 exports and PCM/RMS
/// verification. The picture is the editor's ordinary black plate for an
/// audio-only project. No reliance on a UI volume label or just a mix object.
@MainActor
enum DebugAudioMixSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private struct Probe {
        let name: String
        let start: Double
        let expected: Double
        let tolerance: Double
    }

    private static let rate = 16_000
    private static let window = 0.25

    static func run() async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-audio-mix-" + UUID().uuidString,
                                                                 isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        // Frequencies are orthogonal over each 250ms observation window
        // (110 and 220 periods). Conservative amplitudes avoid clipping even
        // when summed. A different level before A's selected source offset
        // makes an accidental source-zero render observable.
        let primaryURL = root.appendingPathComponent("diagnostic-a.wav")
        let secondaryURL = root.appendingPathComponent("diagnostic-b.wav")
        try writeDiagnosticWave(primaryURL, frequency: 440, early: 0.10, later: 0.32, length: 6)
        try writeDiagnosticWave(secondaryURL, frequency: 880, early: 0.20, later: 0.20, length: 2)
        let sourceQuiet = try await rms(primaryURL, start: 0.25)
        let sourceMain = try await rms(primaryURL, start: 1.25)
        let sourceOther = try await rms(secondaryURL, start: 0.25)
        guard (0.06...0.09).contains(sourceQuiet), (0.20...0.25).contains(sourceMain),
              (0.125...0.16).contains(sourceOther) else {
            throw Failure(detail: "Original synthetic PCM levels did not match their expected RMS.")
        }

        let primary = try await MediaPipeline.importFile(primaryURL)
        defer { try? MediaPipeline.discardUncommittedImport(primary) }
        let secondary = try await MediaPipeline.importFile(secondaryURL)
        defer { try? MediaPipeline.discardUncommittedImport(secondary) }
        guard primary.kind == .audio, secondary.kind == .audio else {
            throw Failure(detail: "Diagnostic PCM did not import via the ordinary audio asset path.")
        }
        let primaryOriginal = try MediaPipeline.mediaURL(for: primary)
        let secondaryOriginal = try MediaPipeline.mediaURL(for: secondary)
        let primaryBytes = try Data(contentsOf: primaryOriginal)
        let secondaryBytes = try Data(contentsOf: secondaryOriginal)

        let unit = Int64(Project.timescale)
        // Track 0 has a source-offset 3s clip, an adjacent 1s mute and
        // adjacent 1s unity. Track 1 is an independent unity tone overlapping
        // the end of the mute and beginning of the unity clip. Baseline
        // and mixed projects have identical clip geometry.
        let fade = Clip(assetID: primary.id, sourceStartTicks: unit,
                        sourceDurationTicks: 3 * unit, timelineStartTicks: 0, track: 0)
        let mute = Clip(assetID: primary.id, sourceStartTicks: unit,
                        sourceDurationTicks: unit, timelineStartTicks: 3 * unit, track: 0)
        let unity = Clip(assetID: primary.id, sourceStartTicks: unit,
                         sourceDurationTicks: unit, timelineStartTicks: 4 * unit, track: 0)
        let overlap = Clip(assetID: secondary.id, sourceDurationTicks: unit,
                           timelineStartTicks: 3 * unit + unit / 2, track: 1)
        var baseline = Project(assets: [primary, secondary], clips: [fade, mute, unity, overlap],
                               canvasWidth: 320, canvasHeight: 180)
        try baseline.validate()
        var mixed = baseline
        try mixed.setAudioEnvelope(clipID: fade.id, gainPercent: 50, fadeInTicks: unit, fadeOutTicks: unit)
        try mixed.setAudioEnvelope(clipID: mute.id, gainPercent: 0, fadeInTicks: 0, fadeOutTicks: 0)
        // Explicitly exercise removing an edit, so the adjacent nil/unity
        // clip must reset the actual native lane after the preceding mute.
        try mixed.setAudioEnvelope(clipID: unity.id, gainPercent: 25, fadeInTicks: 0, fadeOutTicks: 0)
        try mixed.setAudioEnvelope(clipID: unity.id, gainPercent: 100, fadeInTicks: 0, fadeOutTicks: 0)
        guard let anchor = mixed.clips.first(where: { $0.id == fade.id })?.audioEnvelope,
              mixed.clips.first(where: { $0.id == mute.id })?.audioEnvelope?.gainPercent == 0,
              mixed.clips.first(where: { $0.id == unity.id })?.audioEnvelope == nil else {
            throw Failure(detail: "The requested gain, mute, fade and unity reset were not represented in the project.")
        }

        // Split inside the fade-out, then trim the first 100ms of its right
        // fragment. Non-ripple trimming leaves a small timeline gap. Both
        // projects get the exact same edit, but the mix's source-anchored
        // envelope must not restart at either new clip boundary.
        let rightID = UUID(), splitTick = 2 * unit + unit / 2
        _ = try baseline.split(clipID: fade.id, atTimelineTick: splitTick, newID: rightID)
        _ = try mixed.split(clipID: fade.id, atTimelineTick: splitTick, newID: rightID)
        let trimSource = 3 * unit + unit * 6 / 10
        let trimLength = unit * 4 / 10
        try baseline.trim(clipID: rightID, sourceStartTicks: trimSource, sourceDurationTicks: trimLength)
        try mixed.trim(clipID: rightID, sourceStartTicks: trimSource, sourceDurationTicks: trimLength)
        try baseline.validate()
        try mixed.validate()
        guard baseline.clips.allSatisfy({ $0.audioEnvelope == nil }),
              mixed.clips.first(where: { $0.id == fade.id })?.audioEnvelope == anchor,
              mixed.clips.first(where: { $0.id == rightID })?.audioEnvelope == anchor,
              mixed.clips.first(where: { $0.id == rightID })?.timelineStartTicks == 2 * unit + unit * 6 / 10 else {
            throw Failure(detail: "Split or trim did not preserve the source envelope's original anchor and timeline geometry.")
        }
        guard baseline.clips.count == mixed.clips.count else {
            throw Failure(detail: "Baseline/mixed clips have different edit counts.")
        }
        for (clean, edited) in zip(baseline.clips, mixed.clips) {
            var withoutEffect = edited
            withoutEffect.audioEnvelope = nil
            guard clean == withoutEffect else {
                throw Failure(detail: "Baseline/mixed clips have different source or timeline placements.")
            }
        }

        DebugHighlightSmoke.stage("audio mix: prepare native playback and mix")
        let basePrepared = try await MediaPipeline.prepare(baseline)
        let mixPrepared = try await MediaPipeline.prepare(mixed)
        guard basePrepared.makePlayerItem().audioMix == nil,
              let previewMix = mixPrepared.makePlayerItem().audioMix,
              previewMix.inputParameters.count == 1 else {
            throw Failure(detail: "Native playback did not restrict the mix parameters to the single adjusted lane, or default unity allocated a mix.")
        }
        let baselineURL = root.appendingPathComponent("unity.mp4")
        let mixedURL = root.appendingPathComponent("envelopes.mp4")
        DebugHighlightSmoke.stage("audio mix: export unity baseline")
        try await MediaPipeline.export(basePrepared, to: baselineURL)
        DebugHighlightSmoke.stage("audio mix: export edited envelope")
        let started = ProcessInfo.processInfo.systemUptime
        try await MediaPipeline.export(mixPrepared, to: mixedURL)
        let exportMS = (ProcessInfo.processInfo.systemUptime - started) * 1_000

        for output in [baselineURL, mixedURL] {
            let asset = AVURLAsset(url: output, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await asset.load(.duration)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            // A final video has one actual mixed audio output, not alternate
            // source lanes masquerading as a rendered mix.
            guard duration.isNumeric, abs(duration.seconds - 5) <= 0.10,
                  audioTracks.count == 1, videoTracks.count == 1 else {
                throw Failure(detail: "Native audio-mix MP4 did not contain five seconds of picture and one mixed sound track.")
            }
        }

        // One 250ms interval per probe implements observed RMS ratios rather
        // than comparing AAC waveform samples bit-for-bit. The root mean
        // square of a linear gain from a to b is sqrt((a²+ab+b²)/3).
        // Both actual exports use the identical trimmed source interval, so
        // channel-layout/codec scaling is divided out. The tolerances cover
        // small codec/ramp edge effects but reject unity, mute, and restarting
        // a clipped fade as substitutes for the requested gain.
        let probes = [
            Probe(name: "fade-in", start: 0.25, expected: rampRMS(0.125, 0.25), tolerance: 0.065),
            Probe(name: "half-gain plateau", start: 1.25, expected: 0.5, tolerance: 0.07),
            Probe(name: "fade-out before split", start: 2.15, expected: rampRMS(0.425, 0.30), tolerance: 0.065),
            Probe(name: "fade-out after split/trim", start: 2.65, expected: rampRMS(0.175, 0.05), tolerance: 0.05),
            Probe(name: "mute alone", start: 3.10, expected: 0, tolerance: 0.05),
            Probe(name: "separate lane survives mute", start: 3.65,
                  expected: sourceOther / hypot(sourceMain, sourceOther), tolerance: 0.09),
            Probe(name: "unity reset while overlapping", start: 4.10, expected: 1, tolerance: 0.10),
            Probe(name: "unity alone after mute", start: 4.65, expected: 1, tolerance: 0.10)
        ]
        let solo = try await rms(baselineURL, start: 0.25)
        let both = try await rms(baselineURL, start: 3.65)
        // Accept possible mono-to-stereo routing scale. Reject source zero
        // instead of the selected 1s offset, and prove that the *baseline*
        // export actually contains both independent orthogonal test signals.
        guard (0.14...0.30).contains(solo), solo > sourceQuiet * 1.8,
              abs(both / solo - hypot(sourceMain, sourceOther) / sourceMain) <= 0.10,
              both / solo > 1.08 else {
            throw Failure(detail: "Baseline export ignored the original source offset or did not actually mix both lanes (solo \(solo), overlap \(both)).")
        }

        DebugHighlightSmoke.stage("audio mix: decoded RMS probes")
        var ratios: [String] = []
        for probe in probes {
            try Task.checkCancellation()
            let clean = try await rms(baselineURL, start: probe.start)
            let edited = try await rms(mixedURL, start: probe.start)
            guard clean > 0.12 else {
                throw Failure(detail: "No adequate measured baseline signal for \(probe.name).")
            }
            let ratio = edited / clean
            guard abs(ratio - probe.expected) <= probe.tolerance else {
                throw Failure(detail: "Native \(probe.name) RMS ratio \(ratio) does not match expected \(probe.expected) ±\(probe.tolerance).")
            }
            ratios.append(String(format: "%@ %.3f/%.3f", probe.name, ratio, probe.expected))
        }

        // Independent discontinuity control: a non-unity segment follows
        // the mute on the SAME adjusted native track. Separating unity alone
        // cannot satisfy this probe; the explicit constant gain must reset.
        var quarter = mixed
        try quarter.setAudioEnvelope(clipID: unity.id, gainPercent: 25, fadeInTicks: 0, fadeOutTicks: 0)
        let quarterPrepared = try await MediaPipeline.prepare(quarter)
        let quarterURL = root.appendingPathComponent("quarter-after-mute.mp4")
        try await MediaPipeline.export(quarterPrepared, to: quarterURL)
        let quarterRMS = try await rms(quarterURL, start: 4.65)
        let quarterBaseline = try await rms(baselineURL, start: 4.65)
        guard quarterBaseline > 0.12 else { throw Failure(detail: "Missing quarter-reset baseline signal.") }
        let quarterRatio = quarterRMS / quarterBaseline
        guard abs(quarterRatio - 0.25) <= 0.07 else {
            throw Failure(detail: "Native adjusted-to-adjusted reset after mute: \(quarterRatio), expected 0.25.")
        }
        let resetReceipt = String(format: "Native mute→quarter reset %.3f/0.25.", quarterRatio)

        // Composed captions and audio adjustments must survive the same
        // streaming path. Reuse the identical PreparedMedia, with caption
        // metadata added only to the project value used to build the plan.
        DebugHighlightSmoke.stage("audio mix: captioned export with the same mix")
        var captioned = mixed
        guard let primaryIndex = captioned.assets.firstIndex(where: { $0.id == primary.id }) else {
            throw Failure(detail: "Caption/audio integration fixture lost the source asset.")
        }
        captioned.assets[primaryIndex].captionCues = [CaptionCue(startTicks: 900, durationTicks: 300, text: "MIX TEST")]
        guard let captionPlan = try CaptionBurnPlan.make(project: captioned, style: .classic) else {
            throw Failure(detail: "Caption/audio integration fixture did not produce its source-timed plan.")
        }
        let captionedURL = root.appendingPathComponent("captioned-mix.mp4")
        try await MediaPipeline.export(mixPrepared, to: captionedURL, captionPlan: captionPlan)
        let blackGridReceipt = try await qualifyAudioOnlyCaptionGrid(captionedURL)
        // The streaming writer explicitly emits stereo AAC, whereas the
        // ordinary encoder may pick mono. Normalize by its own unity probe.
        let captionedUnity = try await rms(captionedURL, start: 4.65)
        let captionedHalf = try await rms(captionedURL, start: 1.25)
        let captionedMute = try await rms(captionedURL, start: 3.10)
        let captionedOther = try await rms(captionedURL, start: 3.65)
        guard captionedUnity > 0.10,
              abs(captionedHalf / captionedUnity - 0.5) <= 0.07,
              captionedMute / captionedUnity <= 0.05,
              abs(captionedOther / captionedUnity - sourceOther / sourceMain) <= 0.10 else {
            throw Failure(detail: "Captioned MP4 did not preserve the same half-gain, mute, unity reset and independent overlapping audio lane.")
        }
        let captionedMixReceipt = String(format: "Captioned MP4 preserved half gain %.3f, mute %.3f, independent lane %.3f relative to its unity output.",
                                        captionedHalf / captionedUnity, captionedMute / captionedUnity,
                                        captionedOther / captionedUnity)

        // The exact HEVC clean path now receives the same native audio mix.
        // Run small real exports only when the Simulator exposes an encoder;
        // this is not a physical 8K qualification.
        DebugHighlightSmoke.stage("audio mix: exact HEVC routing")
        let hevcBase = root.appendingPathComponent("hevc-unity.mp4")
        let hevcMix = root.appendingPathComponent("hevc-mixed.mp4")
        let hevcStatus = try await MediaPipeline.qualifyExactHEVC(basePrepared, to: hevcBase)
        var hevcReceipt = hevcStatus
        if fm.fileExists(atPath: hevcBase.path) {
            let editedStatus = try await MediaPipeline.qualifyExactHEVC(mixPrepared, to: hevcMix)
            guard fm.fileExists(atPath: hevcMix.path) else { throw Failure(detail: editedStatus) }
            for probe in probes {
                let a = try await rms(hevcBase, start: probe.start)
                let b = try await rms(hevcMix, start: probe.start)
                guard a > 0.12, abs(b / a - probe.expected) <= probe.tolerance else {
                    throw Failure(detail: "Exact HEVC path did not preserve native \(probe.name) gain.")
                }
            }
            hevcReceipt = "Exact HEVC: all eight decoded RMS ratios verified at 320×180; not 8K hardware proof."
        }

        // A cheap passthrough container with a delayed embedded audio
        // track exercises source/track intersection without a third full
        // video encode. Its actual native playback ramp is inspected below.
        DebugHighlightSmoke.stage("audio mix: delayed embedded source")
        let delayedReceipt = try await qualifyDelayedAudio(from: baselineURL, in: root)
        guard basePrepared.makePlayerItem().audioMix == nil,
              mixPrepared.makePlayerItem().audioMix != nil,
              try Data(contentsOf: primaryOriginal) == primaryBytes,
              try Data(contentsOf: secondaryOriginal) == secondaryBytes else {
            throw Failure(detail: "Native export changed a preview mix or rewrote imported original audio.")
        }
        try Task.checkCancellation()
        return String(format: "Native audio mix: two actual 5s 320×180 MP4s, picture/audio tracks and source-offset baseline verified. Preview default nil and edited mix allocated for exactly one adjusted lane. Observed/expected decoded RMS ratios: %@. Split + non-ripple trim retain source-anchored fades; mute and adjacent unity tested with independent overlap. %@ Both original WAVs byte-identical. Edited export %.3f ms. Original diagnostic PCM only; no music/device performance claim.",
                      ratios.joined(separator: "; "), resetReceipt + " " + blackGridReceipt + " " + captionedMixReceipt + " " + hevcReceipt + " " + delayedReceipt, exportMS)
    }

    /// The black-plate fixture previously ended at frame 101/150. Decode every
    /// output video frame, assert the EXACT grid, and inspect text-on/off pixels
    /// including the previously missing final segment.
    private static func qualifyAudioOnlyCaptionGrid(_ url: URL) async throws -> String {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              var sequence = CaptionFrameSequence(durationTicks: 3_000) else {
            throw Failure(detail: "Audio-only captioned video missing.")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        guard reader.canAdd(output) else { throw Failure(detail: "Cannot decode audio-only video.") }
        reader.add(output)
        guard reader.startReading() else { throw Failure(detail: "Cannot start audio-only video decoder.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var active: [Int64: Int] = [:]
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            let index = sequence.acceptedCount
            guard pts.isNumeric, sequence.acceptNative(value: pts.value, timescale: pts.timescale) != nil
            else { throw Failure(detail: "Audio-only caption frame grid mismatch at \(index).") }
            if [Int64(23), 126, 144].contains(index) {
                guard let pixels = CMSampleBufferGetImageBuffer(sample),
                      CVPixelBufferGetWidth(pixels) == 320, CVPixelBufferGetHeight(pixels) == 180,
                      CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else {
                    throw Failure(detail: "Cannot inspect black-plate caption frame.")
                }
                defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(pixels) else {
                    throw Failure(detail: "Black-plate frame has no pixels.")
                }
                let stride = CVPixelBufferGetBytesPerRow(pixels)
                var bright = 0
                for y in 0..<180 {
                    let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<320 where row[x*4] > 170 && row[x*4+1] > 170 && row[x*4+2] > 170 { bright += 1 }
                }
                active[index] = bright
            }
        }
        guard reader.status == .completed, sequence.isComplete, sequence.acceptedCount == 150,
              (active[23] ?? 0) > 10, (active[126] ?? 100) < 3, (active[144] ?? 0) > 10
        else { throw Failure(detail: "Audio-only output did not preserve all 150 frames/text-on-off probes: \(active).") }
        return "Audio-only caption MP4: 150/150 exact decoded frames, early/tail text on and uncued black off."
    }

    /// Build a small actual delayed embedded audio source without re-encoding
    /// either existing diagnostic stream. Depending on the QuickTime muxer,
    /// delay may be represented as a positive track start or a leading edit.
    /// Record the actual track form; do not claim the positive-start branch
    /// was exercised when the container uses a leading empty/silent region.
    private static func qualifyDelayedAudio(from baseline: URL, in root: URL) async throws -> String {
        try Task.checkCancellation()
        let input = AVURLAsset(url: baseline, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let picture = try await input.loadTracks(withMediaType: .video).first,
              let sound = try await input.loadTracks(withMediaType: .audio).first else {
            throw Failure(detail: "Could not read the generated streams for the delayed-source fixture.")
        }
        let unit = Int64(Project.timescale)
        let one = CMTime(value: unit, timescale: Project.timescale)
        let two = CMTime(value: unit * 2, timescale: Project.timescale)
        let delayed = AVMutableComposition()
        guard let pictureLane = delayed.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let soundLane = delayed.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure(detail: "Could not allocate delayed diagnostic source tracks.") }
        try pictureLane.insertTimeRange(CMTimeRange(start: .zero, duration: two), of: picture, at: .zero)
        try soundLane.insertTimeRange(CMTimeRange(start: one, duration: one), of: sound, at: one)
        let output = root.appendingPathComponent("delayed-source.mov")
        guard let session = AVAssetExportSession(asset: delayed, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mov) else {
            throw Failure(detail: "Could not prepare the bounded delayed-source passthrough.")
        }
        try await session.export(to: output, as: .mov)
        try Task.checkCancellation()
        let encoded = AVURLAsset(url: output, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let encodedAudio = try await encoded.loadTracks(withMediaType: .audio).first else {
            throw Failure(detail: "Delayed-source fixture lost its embedded audio track.")
        }
        let actualAudioRange = try await encodedAudio.load(.timeRange)
        let actualStart = actualAudioRange.start.seconds
        guard actualAudioRange.start.isNumeric, actualAudioRange.duration.isNumeric,
              actualStart.isFinite, actualStart >= -0.02, actualStart <= 1.05 else {
            throw Failure(detail: "Delayed-source fixture did not produce a usable native audio range.")
        }
        let leading = try await AudioEvidence.samples(url: output, start: 0.25, duration: window)
        let audible = try await rms(output, start: 1.25)
        guard leading.allSatisfy({ ($0.audioRMS ?? 1) < 0.02 }), audible > 0.12 else {
            throw Failure(detail: "Delayed-source fixture did not contain the intended initial silence/absence and later actual PCM.")
        }
        let asset = try await MediaPipeline.importFile(output)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let selectedTicks = min(asset.durationTicks, 2 * unit)
        guard asset.kind == .video, selectedTicks >= 2 * unit - 2 else {
            throw Failure(detail: "Delayed embedded-source fixture could not be imported with its expected video span.")
        }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: selectedTicks)
        var project = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        try project.setAudioEnvelope(clipID: clip.id, gainPercent: 50, fadeInTicks: selectedTicks, fadeOutTicks: 0)
        let prepared = try await MediaPipeline.prepare(project)
        guard let params = prepared.makePlayerItem().audioMix?.inputParameters, params.count == 1,
              let parameter = params.first else { throw Failure(detail: "Delayed-source native mix missing.") }

        // At source/project 1.25s, the anchored two-second 0→0.5 fade
        // should be at ~0.3125, not a fade reset when the sound first arrives.
        let query = CMTime(value: unit * 5 / 4, timescale: Project.timescale)
        var first: Float = 0, last: Float = 0
        var nativeRange = CMTimeRange(start: .zero, duration: .zero)
        guard parameter.getVolumeRamp(for: query, startVolume: &first, endVolume: &last, timeRange: &nativeRange),
              nativeRange.isValid, nativeRange.start.isNumeric, nativeRange.duration.isNumeric,
              nativeRange.duration.seconds > 0, query >= nativeRange.start, query < CMTimeRangeGetEnd(nativeRange)
        else { throw Failure(detail: "No actual native fade ramp covered the delayed embedded sound.") }
        let progress = CMTimeSubtract(query, nativeRange.start).seconds / nativeRange.duration.seconds
        let actualGain = Double(first) + Double(last - first) * progress
        let expectedGain = 0.5 * Double(query.value) / Double(selectedTicks)
        guard actualGain.isFinite, abs(actualGain - expectedGain) < 0.0002 else {
            throw Failure(detail: "Delayed embedded audio restarted the source-anchored fade: native gain \(actualGain), expected \(expectedGain).")
        }
        let positiveStart = actualStart > 0.9
        if positiveStart {
            let expectedFirst = 0.5 * actualStart * Double(unit) / Double(selectedTicks)
            guard abs(nativeRange.start.seconds - actualStart) < 0.02,
                  abs(Double(first) - expectedFirst) < 0.005 else {
                throw Failure(detail: "Native ramp did not begin at the actual delayed audio track intersection.")
            }
        }
        return String(format: "Delayed embedded sound: actual track start %.3fs, native ramp starts %.3fs at %.4f, gain at 1.25s %.4f/%.4f (%@).",
                      actualStart, nativeRange.start.seconds, Double(first), actualGain, expectedGain,
                      positiveStart ? "positive-start intersection" : "container represented delay as a leading edit/silence; positive-start branch not forced")
    }

    private static func rampRMS(_ first: Double, _ last: Double) -> Double {
        sqrt((first * first + first * last + last * last) / 3)
    }

    static func rms(_ url: URL, start: Double) async throws -> Double {
        let samples = try await AudioEvidence.samples(url: url, start: start, duration: window)
        guard samples.count == 1, let sample = samples.first,
              abs(sample.time - window / 2) < 0.002, let value = sample.audioRMS,
              value.isFinite, (0...1).contains(value) else {
            throw Failure(detail: "Could not decode the actual 250ms audio-energy window at \(start)s.")
        }
        return value
    }

    static func writeDiagnosticWave(_ path: URL, frequency: Double,
                                            early: Double, later: Double, length: Int, pitchTailWitness: Bool = false) throws {
        let count = rate * length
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
            if i.isMultiple(of: rate) { try Task.checkCancellation() }
            let seconds = Double(i) / Double(rate)
            let marker = pitchTailWitness && seconds >= 1.65
            let silent = pitchTailWitness && seconds >= 1.45 && seconds < 1.60
            let gain = silent ? 0 : (i < rate ? early : later)
            let tone = pitchTailWitness && seconds >= 1.88 ? 990.0 : (marker ? 660.0 : frequency)
            let sample = Int16((sin(seconds * 2 * .pi * tone)
                                * gain * Double(Int16.max)).rounded())
            u16(UInt16(bitPattern: sample))
        }
        try data.write(to: path, options: .atomic)
    }
}
#endif
