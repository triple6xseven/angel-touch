// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreGraphics
import CoreMedia
import CoreVideo
import EditingCore

/// Independent diagnostic test of the actual exported MP4. Original synthetic
/// color fields and gated PCM tones are test signals, not music or user media.
@MainActor
enum DirectorExportQualification {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Director 2 qualification: " + detail }
    }
    private enum Scene: String { case red, blue }
    private struct SceneRun { let scene: Scene; let firstTick: Int64; var frames: Int }
    private static let width = 320, height = 180, fps = 30
    private static let pcmRate = 48_000
    private static let sourceVideoTicks: Int64 = 11_400
    private static let sourceAudioTicks: Int64 = 9_600
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(detail: message) }
    }

    static func run() async throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("director-rhythm-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("diagnostic-colors.mov")
        let wave = root.appendingPathComponent("diagnostic-pulses.wav")
        let output = root.appendingPathComponent("director-synchronized.mp4")
        try await writeVideo(video)
        let authored = try writeWave(wave)
        let videoAsset = try await MediaPipeline.importFile(video)
        defer { try? MediaPipeline.discardUncommittedImport(videoAsset) }
        let soundAsset = try await MediaPipeline.importFile(wave)
        defer { try? MediaPipeline.discardUncommittedImport(soundAsset) }
        let videoURL = try MediaPipeline.mediaURL(for: videoAsset)
        let audioURL = try MediaPipeline.mediaURL(for: soundAsset)
        let videoBytes = try Data(contentsOf: videoURL), audioBytes = try Data(contentsOf: audioURL)
        try require(videoAsset.kind == .video && soundAsset.kind == .audio &&
                    videoAsset.durationTicks >= sourceVideoTicks && soundAsset.durationTicks >= sourceAudioTicks,
                    "fixture import duration or media type changed")
        let input = Clip(assetID: videoAsset.id, sourceDurationTicks: sourceVideoTicks)
        let bed = Clip(assetID: soundAsset.id, sourceStartTicks: 600, sourceDurationTicks: 8700,
                       timelineStartTicks: 1200, track: 1)
        let original = Project(assets: [videoAsset, soundAsset], clips: [input, bed], canvasWidth: width, canvasHeight: height)
        try original.validate()
        let origin = max(try requiredMap(input).timelineEnd, try requiredMap(bed).timelineEnd)
        try require(origin == 11_400, "unexpected independently authored append origin")
        let clock = ProcessInfo.processInfo
        let scanStart = clock.systemUptime
        let videoScan = try await DirectorEvidenceScan.scan(asset: videoAsset, clip: input, options: .init(beats: false, gameEvents: false))
        let audioScan = try await DirectorSoundtrackScan.scan(asset: soundAsset, clip: bed)
        let scanMS = (clock.systemUptime - scanStart) * 1000
        try require(videoScan.videoPasses == 1 && audioScan.audioPasses == 1 && audioScan.evidence.status == .observedCadence,
                    "actual source observations unavailable")
        let projection = try requiredProjection(audioScan, asset: soundAsset, clip: bed, origin: origin)
        let actualSourcePulses = authored.filter { $0 >= bed.sourceStartTicks && $0 < bed.sourceStartTicks + bed.sourceDurationTicks }
        let detected = projection.beats
        try require(actualSourcePulses.count == 28 && detected.count == actualSourcePulses.count,
                    "observed marker coverage did not match 28 authored pulse identities")
        var detectorErrors: [Double] = []
        for (marker, pulse) in zip(detected, actualSourcePulses) {
            let error = Double(abs(marker.source.sourceTick - pulse)) / 0.6
            detectorErrors.append(error)
            try require(error <= 30, "detected onset was outside its authored pulse tolerance")
        }
        // Placement-only adjustment has no new scan, and the same marker ID
        // must move by the exact offset. Edited trim must invalidate.
        guard let moved = DirectorSoundtrackScan.project(audioScan, asset: soundAsset, clip: bed,
                                                        draftPlacementTicks: 600, appendOriginTicks: origin) else {
            throw Failure(detail: "placement reproject failed")
        }
        try require(moved.beats.count == detected.count && zip(moved.beats, detected).allSatisfy {
            $0.0.source == $0.1.source && $0.0.draftTick - $0.1.draftTick == 300
        } && audioScan.audioPasses == 1, "placement reproject changed observed marker identity")
        var editedTrim = bed; editedTrim.sourceStartTicks += 1
        try require(DirectorSoundtrackScan.project(audioScan, asset: soundAsset, clip: editedTrim, draftPlacementTicks: 300) == nil,
                    "changed trim reused stale soundtrack observations")
        let intervals = [(600,3600),(4200,7200),(7800,10800)].compactMap {
            DirectorRange(start: Int64($0.0), end: Int64($0.1))
        }
        let baseline = try DirectorRhythmPlanner.reviewedCinematicBaseline(evidence: videoScan.evidence,
                                                                             ranges: intervals, budget: .seconds15)
        let planStart = clock.systemUptime
        let proposal = try DirectorRhythmPlanner.refine(baseline: baseline, evidence: videoScan.evidence, soundtrack: projection)
        let planMS = (clock.systemUptime - planStart) * 1000
        try require(proposal.durationTicks == 9000 && proposal.metrics.internalCuts == 2 &&
                    proposal.baselineMetrics.matchedCuts == 0 && proposal.metrics.matchedCuts == 2,
                    "the reviewed baseline was not improved on two actual soundtrack cuts")
        // The exact immutable review displayed by the compact panel is now
        // also the source of the real native export. It must not mint a
        // different set of clips between preview and Apply.
        let reviewRevision = UUID()
        let presentation = try DirectorRhythmReview(revision: reviewRevision, base: original,
            proposal: proposal, choice: .prioritizeDuration, video: input, videoAsset: videoAsset,
            soundtrack: bed, soundtrackAsset: soundAsset)
        guard let review = presentation.montage else { throw Failure(detail: "immutable review unavailable") }
        let combined = try presentation.applying(to: original, revision: reviewRevision)
        let repeated = try presentation.applying(to: original, revision: reviewRevision)
        let raster = presentation.columns(maximum: 320)
        try require(combined == repeated &&
                    Array(combined.clips.dropFirst(original.clips.count)).map(\.id) == review.project.clips.map(\.id) &&
                    raster.reduce(0, { $0 + $1.observedBeats }) == detected.count &&
                    raster.reduce(0, { $0 + $1.matchedCuts }) == 2 &&
                    raster.reduce(0, { $0 + $1.unmatchedCuts }) == 0,
                    "review changed clip identity or drew invented markers")
        do {
            _ = try presentation.applying(to: original, revision: UUID())
            throw Failure(detail: "stale review revision accepted")
        } catch DirectorRhythmMontageIssue.staleSource {}
        var changedProject = original
        changedProject.clips[1].timelineStartTicks += 1
        do {
            _ = try presentation.applying(to: changedProject, revision: reviewRevision)
            throw Failure(detail: "changed project accepted")
        } catch DirectorRhythmMontageIssue.staleSource {}
        try require(combined.assets == original.assets && Array(combined.clips.prefix(original.clips.count)) == original.clips &&
                    combined.clips.count == original.clips.count + 4,
                    "appending altered original project or lost soundtrack")
        var history = try ProjectHistory(original)
        try history.edit { $0 = combined }
        history.undo(); try require(history.current == original && !history.canUndo, "append did not undo as one transaction")
        history.redo(); try require(history.current == combined, "redo did not recover exact proposal")
        let renderStart = clock.systemUptime
        let prepared = try await MediaPipeline.prepare(combined, fullResolutionStills: true)
        try await MediaPipeline.export(prepared, to: output)
        let exportMS = (clock.systemUptime - renderStart) * 1000
        let end = origin + proposal.durationTicks
        let decodedAsset = AVURLAsset(url: output, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let actualDuration = try await decodedAsset.load(.duration)
        try require(actualDuration.isNumeric && abs(actualDuration.seconds - Double(end)/600) <= 1.0/30,
                    "decoded output duration changed the requested montage")
        let decodeStart = clock.systemUptime
        let runs = try await readSceneRuns(decodedAsset, from: origin, to: end)
        let audioOnsets = try await readPulseOnsets(decodedAsset, from: origin, to: end, quietPulseTick: 13_044)
        let decodeMS = (clock.systemUptime - decodeStart) * 1000
        try require(runs.map(\.scene) == [.red, .blue, .red] && runs.allSatisfy { $0.frames >= 3 } &&
                    review.boundaries.count == runs.count - 1 && review.boundaries.count == 2,
                    "independent video decoder did not see exactly three distinct scenes")
        guard let outputBed = combined.clips.last else { throw Failure(detail: "appended audio missing") }
        let appendedBed = try requiredMap(outputBed)
        // Independent authored arithmetic: do not make the oracle depend on
        // the production placement map, which could contain the same error.
        try require(appendedBed.sourceStart == 600 && appendedBed.sourceEnd == 9300 &&
                    appendedBed.timelineStart == 11_700 && appendedBed.timelineEnd == 20_400,
                    "appended audio trim/placement differs from authored timing")
        let expectedAudio: [Int64] = actualSourcePulses.map { 11_400 + 300 + $0 - 600 }
        let mapped = actualSourcePulses.compactMap { appendedBed.timelineBoundary(atSourceTick: $0) }
        try require(mapped == expectedAudio && audioOnsets.count == 28 && runs.reduce(0, { $0 + $1.frames }) == 450,
                    "independent PCM or picture decoder lost/duplicated actual samples")
        var maxPCMError = 0.0
        for (observed, expected) in zip(audioOnsets, expectedAudio) {
            let error = abs(observed - Double(expected)/600) * 1000
            maxPCMError = max(maxPCMError,error)
            try require(error <= 30, "decoded audio pulse moved outside tolerance")
        }
        var known = Set<Int>(), avErrors: [Double] = [], videoErrors: [Double] = [], planErrors: [Double] = []
        for (index, boundary) in review.boundaries.enumerated() {
            guard let marker = boundary.observedSoundtrackMarker,
                  let pulseIndex = actualSourcePulses.indices.min(by: { a,b in
                      abs(actualSourcePulses[a]-marker.source.sourceTick) < abs(actualSourcePulses[b]-marker.source.sourceTick)
                  }), abs(actualSourcePulses[pulseIndex] - marker.source.sourceTick) <= 18,
                  known.insert(pulseIndex).inserted else { throw Failure(detail: "cut has no unique observed pulse identity") }
            let firstNew = runs[index + 1].firstTick
            let planError = Double(abs(boundary.projectTick - marker.projectTick))/0.6
            let frameError = Double(abs(firstNew - boundary.projectTick))/0.6
            let avError = abs(Double(firstNew)/600 - audioOnsets[pulseIndex])*1000
            planErrors.append(planError); videoErrors.append(frameError); avErrors.append(avError)
            try require(frameError <= 35 && avError <= 75, "decoded cut is not aligned with its independently decoded audio pulse")
        }
        try require(avErrors.count == proposal.metrics.internalCuts && (try Data(contentsOf: videoURL)) == videoBytes &&
                    (try Data(contentsOf: audioURL)) == audioBytes, "unmatched cut or modified source bytes")
        let cancelled = root.appendingPathComponent("cancelled.mp4")
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await MediaPipeline.export(prepared, to: cancelled)
        }
        do { try await task.value; throw Failure(detail: "pre-start cancellation exported a file") }
        catch is CancellationError {}
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
        try require(!FileManager.default.fileExists(atPath: cancelled.path) &&
                    !remainingFiles.contains(where: { $0.hasPrefix("zxc-export-") }),
                    "cancellation published output or left scratch data")
        // Independent session admission/cache test, separate from the
        // export measurements above. The real scan is reused after moving
        // the soundtrack and changing pacing, without a second PCM pass.
        let session = DirectorDraftSession()
        // Short independent soundtrack trim ensures both pacing outcomes
        // can expose a real applicable candidate. The earlier export proof
        // retains the full 28-pulse fixture.
        var sessionBed = bed
        sessionBed.sourceDurationTicks = 1200
        var sessionOriginal = original
        sessionOriginal.clips[1] = sessionBed
        try sessionOriginal.validate()
        session.choose(mode: .cinematicMusic, budget: .seconds15)
        session.start(asset: videoAsset, clip: input, options: .init(beats: false, gameEvents: false))
        await session.awaitCurrentWork()
        guard let sessionTape = session.snapshot?.evidence.tape else {
            throw Failure(detail: "review session lacks measured source tape")
        }
        try require(session.canApply && session.scanCount == 1 && session.snapshot?.videoPasses == 1,
                    "review session lacks baseline or one real visual pass")
        session.reviewRhythm(project: sessionOriginal, soundtrack: sessionBed, asset: soundAsset,
            placement: 0, pacing: .balanced, allowScan: true, mayStartWork: { false })
        try require(!session.isBusy && session.soundtrackScanCount == 0, "busy host admitted soundtrack decode")
        session.reviewRhythm(project: sessionOriginal, soundtrack: sessionBed, asset: soundAsset,
            placement: 0, pacing: .balanced, allowScan: true, mayStartWork: { true })
        await session.awaitCurrentWork()
        guard let firstRhythm = session.rhythmReview,
              let sourceEvidence = session.soundtrackSnapshot?.evidence else {
            throw Failure(detail: "review session soundtrack result missing")
        }
        try require(session.soundtrackScanCount == 1 && session.soundtrackSnapshot?.audioPasses == 1 &&
                    sourceEvidence.observedBins > 0,
                    "session soundtrack observations changed")
        session.choosePacing(.energetic)
        session.cancel() // before the new pacing revision can publish
        await session.awaitCurrentWork()
        try require(!session.canApply, "cancel exposed a stale pacing baseline")
        session.rebuild()
        await session.awaitCurrentWork()
        try require(session.canApply && session.scanCount == 1, "pacing rebuild repeated scan or remained stale")
        session.reviewRhythm(project: sessionOriginal, soundtrack: sessionBed, asset: soundAsset,
            placement: 60, pacing: .energetic, allowScan: false, mayStartWork: { true })
        await session.awaitCurrentWork()
        guard let secondRhythm = session.rhythmReview else { throw Failure(detail: "session re-review missing") }
        try require(session.scanCount == 1 && session.snapshot?.videoPasses == 1 &&
                    session.snapshot?.evidence.tape == sessionTape &&
                    session.soundtrackScanCount == 1 && session.soundtrackSnapshot?.audioPasses == 1 &&
                    session.soundtrackSnapshot?.evidence == sourceEvidence &&
                    secondRhythm.proposal.pacing == .energetic &&
                    secondRhythm.proposal.soundtrack.draftStartTicks == 60 &&
                    firstRhythm.revision != secondRhythm.revision,
                    "placement/pacing caused repeated scan or stale result")
        if session.hasShorterRhythmOption {
            session.chooseRhythm(.prioritizeDuration, project: sessionOriginal, reviewRevision: secondRhythm.revision)
        }
        let request = try session.rhythmHostRequest(project: sessionOriginal, reviewRevision: secondRhythm.revision)
        let repeatedRequest = try session.rhythmHostRequest(project: sessionOriginal, reviewRevision: secondRhythm.revision)
        try session.validateRhythmRequest(request, liveProject: sessionOriginal)
        try require(request.candidate == repeatedRequest.candidate &&
                    session.rhythmControlRevision(project: sessionOriginal, reviewRevision: secondRhythm.revision) != nil,
                    "session generated different candidate or rejected current command")
        var changedSession = sessionOriginal
        changedSession.clips[1].timelineStartTicks += 1
        do {
            try session.validateRhythmRequest(request, liveProject: changedSession)
            throw Failure(detail: "changed host project accepted")
        } catch DirectorRhythmMontageIssue.staleSource {}
        do {
            _ = try session.rhythmCandidate(project: sessionOriginal, reviewRevision: firstRhythm.revision)
            throw Failure(detail: "old session review accepted")
        } catch DirectorRhythmMontageIssue.staleSource {}
        try require(session.rhythmControlRevision(project: sessionOriginal, reviewRevision: firstRhythm.revision) == nil,
                    "old session command accepted")
        session.reviewRhythm(project: sessionOriginal, soundtrack: sessionBed, asset: soundAsset,
            placement: 120, pacing: .energetic, allowScan: false, mayStartWork: { true })
        try require(session.isBusy, "cached re-review did not enter the worker slot")
        session.cancel()
        await session.awaitCurrentWork()
        try require(!session.isBusy && session.rhythmReview == nil && session.soundtrackScanCount == 1,
                    "in-flight cancel retained applicable rhythm review or rescanned")
        try require((try Data(contentsOf: videoURL)) == videoBytes &&
                    (try Data(contentsOf: audioURL)) == audioBytes, "review session modified original bytes")
        let meanAV = avErrors.reduce(0,+) / Double(avErrors.count)
        let fmt: (Double) -> String = { String(format: "%.2f", $0) }
        return "DIRECTOR_BEAT_SYNC_V1: actual independent PCM+color video, one soundtrack scan, no duplicated placement decode; 2/2 distinct internal cuts vs baseline 0/2; exact 15s draft appended at \(origin) ticks; decoded \(runs.reduce(0) { $0 + $1.frames }) picture frames, \(audioOnsets.count) authored pulses incl missing-pulse negative; max detector/PCM/plan/frame errors ms \(fmt(detectorErrors.max() ?? 0))/\(fmt(maxPCMError))/\(fmt(planErrors.max() ?? 0))/\(fmt(videoErrors.max() ?? 0)), decoded A/V mean/worst \(fmt(meanAV))/\(fmt(avErrors.max() ?? 0))ms. Source bytes unchanged, editable one Undo/Redo, pre-start cancellation. scan/plan/export/decode ms \(fmt(scanMS))/\(fmt(planMS))/\(fmt(exportMS))/\(fmt(decodeMS)); synthetic Simulator, not physical-device performance. DIRECTOR_RHYTHM_REVIEW_V1: exact immutable preview/Apply clip IDs, stale revision and changed project refused, 320-column observed marker/cut counts match measured evidence, decoded export from reviewed candidate. Independent native session: denied host starts zero scans, one video + one soundtrack scan reused across changed pacing/placement, prior review refused, cancellation clears review, original bytes unchanged."
    }

    private static func requiredMap(_ clip: Clip) throws -> ClipTimeMap {
        guard let map = clip.timeMap else { throw Failure(detail: "invalid canonical time map") }
        return map
    }
    private static func requiredProjection(_ snapshot: DirectorSoundtrackSnapshot, asset: MediaAsset,
                                           clip: Clip, origin: Int64) throws -> DirectorSoundtrackProjection {
        guard let projected = DirectorSoundtrackScan.project(snapshot, asset: asset, clip: clip,
                                                              draftPlacementTicks: 300, appendOriginTicks: origin) else {
            throw Failure(detail: "verified soundtrack projection unavailable")
        }
        return projected
    }

    private static func writeWave(_ url: URL) throws -> [Int64] {
        let rate = pcmRate, count = rate * 16, period = rate / 2
        let first = rate * 24 / 100, active = rate * 6 / 100
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: text.utf8) }
        func little<T: FixedWidthInteger>(_ x: T) { var v = x.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        ascii("RIFF"); little(UInt32(36 + count * 2)); ascii("WAVEfmt "); little(UInt32(16))
        little(UInt16(1)); little(UInt16(1)); little(UInt32(rate)); little(UInt32(rate * 2)); little(UInt16(2)); little(UInt16(16))
        ascii("data"); little(UInt32(count * 2))
        for i in 0..<count {
            let elapsed = i - first
            let phase = elapsed >= 0 ? elapsed % period : active
            let slot = elapsed >= 0 ? elapsed / period : -1
            let sample: Int16 = slot >= 0 && slot != 6 && phase < active
                ? Int16((sin(2 * Double.pi * 440 * Double(phase) / Double(rate)) * 0.82 * 32767).rounded()) : 0
            little(sample)
        }
        try data.write(to: url, options: .atomic)
        return (0..<32).filter { $0 != 6 }.map { Int64(144 + $0 * 300) }
    }

    private static func writeVideo(_ url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        guard writer.canAdd(input) else { throw Failure(detail: "cannot create color video") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(detail: "cannot start color video") }
        writer.startSession(atSourceTime: .zero)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        guard let pool = adaptor.pixelBufferPool else { throw Failure(detail: "no video buffer pool") }
        for i in 0..<(19 * fps) {
            try Task.checkCancellation()
            let deadline = Date().addingTimeInterval(30)
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing, Date() < deadline else { throw writer.error ?? Failure(detail: "color writer timeout") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let b = pixel,
                  CVPixelBufferLockBaseAddress(b, []) == kCVReturnSuccess else { throw Failure(detail: "color pixel buffer unavailable") }
            let rendered: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(b, []) }
                guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(b), width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
                let blue = i >= 195 && i < 375 // 6.5s ... 12.5s
                ctx.setFillColor(red: blue ? 0.10 : 0.90, green: 0.16, blue: blue ? 0.90 : 0.10, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                // Contrast at the top/bottom yields real measured luma spread;
                // central region remains an independent red/blue scene oracle.
                ctx.setFillColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: 35))
                ctx.setFillColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1)
                ctx.fill(CGRect(x: 0, y: height - 35, width: width, height: 35))
                return true
            }()
            guard rendered, adaptor.append(b, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))) else {
                throw writer.error ?? Failure(detail: "color frame failed")
            }
        }
        writer.endSession(atSourceTime: CMTime(value: sourceVideoTicks, timescale: 600)); input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(detail: "color video failed") }
    }

    private static func readSceneRuns(_ asset: AVAsset, from start: Int64, to end: Int64) async throws -> [SceneRun] {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure(detail: "missing exported video") }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(value: start,timescale: 600), end: CMTime(value: end,timescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "cannot attach scene reader") }
        reader.add(output); guard reader.startReading() else { throw Failure(detail: "cannot start scene reader") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var frames: [(Int64, Scene)] = []
        while true {
            try Task.checkCancellation()
            let next: (Int64, Scene?)? = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return nil }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let time = CMTimeConvertScale(pts, timescale: Project.timescale, method: .roundTowardZero)
                guard pts.isNumeric, time.isNumeric, CMTimeCompare(pts,time) == 0 else { throw Failure(detail: "unexpected video PTS") }
                guard time.value >= start, time.value < end else { return (time.value,nil) }
                guard let image = CMSampleBufferGetImageBuffer(sample), CVPixelBufferGetWidth(image) == width,
                      CVPixelBufferGetHeight(image) == height, CVPixelBufferLockBaseAddress(image,.readOnly) == kCVReturnSuccess else {
                    throw Failure(detail: "decoded frame missing pixels")
                }
                defer { CVPixelBufferUnlockBaseAddress(image,.readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(image) else { throw Failure(detail: "missing pixel data") }
                let stride = CVPixelBufferGetBytesPerRow(image), data = base.assumingMemoryBound(to: UInt8.self)
                var diff = 0
                for y in (height/2-4)..<(height/2+4) { for x in (width/2-4)..<(width/2+4) {
                    let p = y * stride + x * 4
                    diff += Int(data[p+2]) - Int(data[p])
                } }
                guard abs(diff) > 80 * 64 else { throw Failure(detail: "unclassified scene pixel") }
                return (time.value, diff > 0 ? .red : .blue)
            }
            guard let value = next else { break }
            if let scene = value.1 { frames.append((value.0,scene)) }
            guard frames.count <= 480 else { throw Failure(detail: "too many decoded appended frames") }
        }
        guard reader.status == .completed else { throw reader.error ?? Failure(detail: "scene decode failed") }
        frames.sort { $0.0 < $1.0 }
        let expected = Int((end-start)/20)
        try require(frames.count == expected && frames.enumerated().allSatisfy { index, row in row.0 == start + Int64(index)*20 },
                    "appended decoded frames lost or duplicated presentation ticks")
        var runs: [SceneRun] = []
        for (tick, scene) in frames {
            if runs.last?.scene == scene { runs[runs.count-1].frames += 1 }
            else { runs.append(.init(scene: scene, firstTick: tick, frames: 1)) }
        }
        return runs
    }

    private static func readPulseOnsets(_ asset: AVAsset, from start: Int64, to end: Int64,
                                        quietPulseTick: Int64) async throws -> [Double] {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure(detail: "missing exported audio") }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(value: start,timescale: 600), end: CMTime(value: end,timescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: pcmRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "cannot attach PCM decoder") }
        reader.add(output); guard reader.startReading() else { throw Failure(detail: "cannot start PCM decoder") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let first = start * 80, last = end * 80, binFrames: Int64 = 240 // 5ms
        let bins = Int((last-first+binFrames-1)/binFrames)
        var energy = [Double](repeating: 0,count: bins), count = [Int](repeating: 0,count: bins)
        var cursor = first
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0, let desc = CMSampleBufferGetFormatDescription(sample),
                  let descPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { throw Failure(detail: "PCM format missing") }
            let pcm = descPtr.pointee, channels = Int(pcm.mChannelsPerFrame)
            guard pcm.mFormatID == kAudioFormatLinearPCM, pcm.mSampleRate == Double(pcmRate),
                  (channels == 1 || channels == 2), pcm.mBitsPerChannel == 16,
                  pcm.mBytesPerFrame == UInt32(channels*2),
                  pcm.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                  pcm.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0 else {
                throw Failure(detail: "unexpected decoded PCM format")
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let outPTS = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            let outDuration = CMSampleBufferGetOutputDuration(sample)
            guard pts.isNumeric, outPTS.isNumeric, outDuration.isNumeric, outDuration >= .zero,
                  frames <= 262_144 else { throw Failure(detail: "invalid PCM timing") }
            let baseTime = CMTimeConvertScale(pts,timescale: Int32(pcmRate),method: .roundHalfAwayFromZero)
            let firstTime = CMTimeConvertScale(outPTS,timescale: Int32(pcmRate),method: .roundTowardPositiveInfinity)
            let lastTime = CMTimeConvertScale(outPTS + outDuration,timescale: Int32(pcmRate),method: .roundTowardPositiveInfinity)
            guard baseTime.isNumeric, firstTime.isNumeric, lastTime.isNumeric else { throw Failure(detail: "invalid converted PCM timestamp") }
            let base = baseTime.value, outFirst = firstTime.value, outLast = lastTime.value
            guard base >= -Int64(pcmRate), base <= last else { throw Failure(detail: "unexpected PCM presentation offset") }
            let lower = max(first,cursor,base,outFirst), upper = min(last,base+Int64(frames),outLast)
            if lower >= upper { continue }
            try sample.withAudioBufferList(blockBufferMemoryAllocator: nil,flags: .audioBufferListAssure16ByteAlignment) { list,_ in
                guard list.count == 1, list[0].mNumberChannels == UInt32(channels),
                      Int(list[0].mDataByteSize) >= frames * channels * 2, let data = list[0].mData else { throw Failure(detail: "invalid PCM buffer") }
                let values = data.assumingMemoryBound(to: Int16.self)
                for tick in lower..<upper {
                    let frame = Int(tick-base), bin = Int((tick-first)/binFrames)
                    var sampleEnergy = 0.0
                    for ch in 0..<channels { let v = Double(Int16(littleEndian: values[frame*channels+ch]))/32768; sampleEnergy += v*v }
                    energy[bin] += sampleEnergy / Double(channels); count[bin] += 1
                }
            }
            cursor = upper
        }
        guard reader.status == .completed else { throw reader.error ?? Failure(detail: "audio decode failed") }
        let quietStart = Int((quietPulseTick * 80 - first) / binFrames)
        let quietRange = quietStart..<(quietStart + 12)
        guard quietStart >= 0, quietRange.upperBound <= count.count else { throw Failure(detail: "missing-pulse control outside decode") }
        let measuredQuiet = quietRange.filter { i in
            count[i] == Int(binFrames) && sqrt(energy[i]/Double(count[i])) < 0.1
        }.count
        try require(measuredQuiet >= 8, "omitted pulse was not independently measured as quiet")
        let high = count.indices.map { i in count[i] == Int(binFrames) && sqrt(energy[i]/Double(count[i])) > 0.2 }
        var onsets: [Double] = []
        var i = 0
        while i < high.count {
            if !high[i] { i += 1; continue }
            let firstHigh = i
            while i < high.count, high[i] { i += 1 }
            if i-firstHigh >= 2 { onsets.append(Double(first + Int64(firstHigh)*binFrames)/Double(pcmRate)) }
        }
        return onsets
    }
}
#endif
