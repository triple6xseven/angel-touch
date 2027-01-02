#if DEBUG
import AVFoundation
import CryptoKit
import Darwin
import EditingCore
import Foundation

/// Runs only with synthetic local inputs and a fresh queue directory.
@MainActor
enum DebugExportStudioSmoke {
    /// XCUITest sees only the report label. Preserve the failing assertion
    /// and observed values instead of collapsing them into ExportIssue.result.
    private struct Failure: LocalizedError, CustomDebugStringConvertible {
        let detail: String
        init(_ stage: String, _ detail: String, line: Int = #line) {
            self.detail = "[\(stage) L\(line)] \(detail)"
        }
        var errorDescription: String? { detail }
        var debugDescription: String { detail }
    }

    private static func describe(_ queue: BackgroundMovieQueue) -> String {
        let states = queue.jobs.map { $0.status.rawValue }.joined(separator: ",")
        return "jobs=[\(states)] receipts=\(queue.receipts.count) running=\(queue.running) " +
            "paused=\(queue.state.paused) issue=\(queue.issue ?? "none") diagnostic=\(queue.debugFailureDiagnostic ?? "none")"
    }

    private static func atStage(_ name: String, _ operation: () async throws -> Void) async throws {
        do { try await operation() }
        catch let failure as Failure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch {
            let issue = error as NSError
            throw Failure(name, "\(issue.domain) \(issue.code) · \(issue.localizedDescription)")
        }
    }

    static func run() async throws -> String {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("AngelQueueSmoke-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let png = root.appendingPathComponent("fixture.png")
        let wave = root.appendingPathComponent("diagnostic.wav")
        try DebugRenderSmoke.fixture(to: png)
        try DebugAudioMixSmoke.writeDiagnosticWave(wave, frequency: 440, early: 0.1, later: 0.32, length: 2)
        let picture = try await MediaPipeline.importFile(png)
        defer { try? MediaPipeline.discardUncommittedImport(picture) }
        let audio = try await MediaPipeline.importFile(wave)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        let originals = try [picture, audio].map { try MediaPipeline.mediaURL(for: $0) }
        let before = try originals.map { SHA256.hash(data: try Data(contentsOf: $0)) }
        let project = Project(assets: [picture, audio],
                              clips: [Clip(assetID: picture.id, sourceDurationTicks: 1_200),
                                      Clip(assetID: audio.id, sourceDurationTicks: 1_200, track: 1)],
                              canvasWidth: 320, canvasHeight: 180)
        let source = try BackgroundExportSnapshot(projectKey: UUID().uuidString, project: project)
        let directory = root.appendingPathComponent("queue")
        let queue = BackgroundMovieQueue(directory: directory)
        let square = try ExportPreset(name: "Small", width: 320, height: 320)
        queue.nextPresets = [.original, square]
        var finished = 0
        guard queue.start(source, onFinished: { finished += 1 }) else {
            throw Failure("batch.start", describe(queue))
        }
        queue.pause(true)
        guard queue.activityStatus.isWorking, !queue.activityStatus.heldPause else {
            throw Failure("batch.pauseWhileRendering", describe(queue))
        }
        await queue.waitForCurrent()
        guard queue.activityStatus.heldPause, !queue.activityStatus.isWorking,
              queue.activityStatus.phase == .paused, queue.activityStatus.waiting == 1 else {
            throw Failure("batch.pausedPresentation", describe(queue))
        }
        guard let firstRecovery = queue.debugCompletedNativeDecodeRecovery else {
            throw Failure("batch.firstRecoveryObservation", describe(queue))
        }
        // Exercise the real widget item projection and its existing open route.
        // No mount/physical gesture claim is made by this fixture.
        var openedExports = 0
        let idleCrops = FastCropController()
        let pausedItem = ActivityDockItem.jobs(exports: queue, crops: idleCrops,
            openExports: { openedExports += 1 }, openCrops: {}).first { $0.id.slot == .exports }
        guard let pausedItem, pausedItem.signal.phase == .paused,
              pausedItem.title == actFormat("Export queue paused · %lld waiting", Int64(1)),
              pausedItem.detail.contains(actText("Resume or stop the queue to unlock media tasks.")),
              let openPaused = pausedItem.primary else {
            throw Failure("batch.pausedTaskItem", describe(queue))
        }
        let pausedJobs = queue.jobs
        openPaused.perform()
        guard openedExports == 1, queue.jobs == pausedJobs, queue.running, finished == 0 else {
            throw Failure("batch.pausedRoute", describe(queue))
        }
        let staged = BackgroundMovieQueue(directory: root.appendingPathComponent("staged-presentation"))
        guard staged.enqueue(source, presets: [.original]),
              !staged.activityStatus.heldPause, !staged.activityStatus.isWorking,
              ActivityDockItem.jobs(exports: staged, crops: idleCrops, openExports: {}, openCrops: {})
                .first(where: { $0.id.slot == .exports })?.title == actText("Exports staged") else {
            throw Failure("batch.stagedPresentation", describe(staged))
        }
        guard finished == 0, queue.jobs.map(\.status) == [.completed, .waiting],
              let previous = queue.jobs.first, let next = queue.jobs.last else {
            throw Failure("batch.pause", "releases=\(finished) · \(describe(queue))")
        }
        queue.pause(false)
        // The second task has the lane but cannot run before this actor yields.
        // Replay the first row's delayed tap at that exact boundary.
        guard queue.attempt == next.id, next.id != previous.id,
              queue.activityStatus.isWorking, !queue.activityStatus.heldPause else {
            throw Failure("batch.resume", "claimedNext=\(queue.attempt == next.id) distinct=\(next.id != previous.id)")
        }
        queue.cancel(attempt: previous.id)
        await queue.waitForCurrent()
        guard finished == 1, queue.issue == nil, !queue.running, queue.receipts.count == 2,
              queue.activityStatus.phase == .ready, !queue.activityStatus.isWorking, !queue.activityStatus.heldPause,
              Set(queue.receipts.map(\.url)).count == 2 else {
            throw Failure("batch.complete", "releases=\(finished) unique=\(Set(queue.receipts.map(\.url)).count) · \(describe(queue))")
        }
        guard let secondRecovery = queue.debugCompletedNativeDecodeRecovery else {
            throw Failure("batch.secondRecoveryObservation", describe(queue))
        }
        for (index, receipt) in queue.receipts.enumerated() {
            let stage = "batch[\(index)]"
            let job = queue.jobs[index]
            let height = index == 0 ? 180 : 320
            guard receipt.snapshot == source, receipt.id == job.id,
                  let result = job.result, result.hasAudio, result.bytes > 0,
                  result.width == 320, result.height == height else {
                throw Failure(stage + ".metadata", "snapshot=\(receipt.snapshot == source) id=\(receipt.id == job.id) " +
                    "audio=\(job.result?.hasAudio == true) bytes=\(job.result?.bytes ?? -1) " +
                    "canvas=\(job.result?.width ?? 0)×\(job.result?.height ?? 0) · \(describe(queue))")
            }
            try await atStage(stage + ".decode") {
                let decoder = AVAssetImageGenerator(asset: AVURLAsset(url: receipt.url))
                decoder.appliesPreferredTrackTransform = true
                decoder.apertureMode = .cleanAperture
                let sample = try await decoder.image(at: CMTime(value: 300, timescale: 600))
                let frame = sample.image
                guard frame.width == 320, frame.height == height else {
                    throw Failure(stage + ".geometry", "decoded=\(frame.width)×\(frame.height) expected=320×\(height) PTS=\(sample.actualTime.seconds)")
                }
                let left = try pixel(frame, 80, height / 2)
                let right = try pixel(frame, 240, height / 2)
                guard left[0] > 135, right[1] > 135 else {
                    throw Failure(stage + ".color", "RGBA left=\(left) right=\(right) expected R,G>135 PTS=\(sample.actualTime.seconds)")
                }
                if index == 1 {
                    let border = try pixel(frame, 80, 20)
                    guard border.prefix(3).allSatisfy({ $0 < 40 }) else {
                        throw Failure(stage + ".fit", "RGBA(80,20)=\(border) expected RGB<40")
                    }
                }
            }
            try await atStage(stage + ".audio") {
                let early = try await DebugAudioMixSmoke.rms(receipt.url, start: 0.25)
                let later = try await DebugAudioMixSmoke.rms(receipt.url, start: 1.25)
                guard early > 0.01, later > early * 2 else {
                    throw Failure(stage + ".gain", "RMS(0.25)=\(early) RMS(1.25)=\(later) expected early>0.01 and late>2×early")
                }
            }
        }
        try await atStage("batch.coverage") {
            guard let file = queue.receipts.first?.url else { throw Failure("batch.coverage", describe(queue)) }
            try await DebugExportCoverageSmoke.checkTrack(file, root: root)
            try await DebugExportCoverageSmoke.checkVideoRetry(file, project: project, root: root)
            try DebugExportCoverageSmoke.checkJournal(queue, captioned: false)
        }
        guard queue.start(source), let active = queue.jobs.last, active.id == queue.attempt else {
            throw Failure("cancel.claim", describe(queue))
        }
        queue.cancel(attempt: active.id)
        await queue.waitForCurrent()
        guard let cancelled = queue.jobs.last, cancelled.id == active.id,
              cancelled.status == .cancelled, queue.receipts.count == 2,
              queue.retry(cancelled.id) else { throw Failure("cancel.retry", describe(queue)) }
        try await atStage("retry.reopen") { try queue.debugReopen() }
        guard queue.jobs.last?.status == .interrupted, queue.receipts.count == 2 else {
            throw Failure("retry.interrupted", describe(queue))
        }
        func checkOriginals(_ stage: String) throws {
            for (index, url) in originals.enumerated() {
                let data = try Data(contentsOf: url)
                guard SHA256.hash(data: data) == before[index] else {
                    throw Failure(stage, "original[\(index)] changed, bytes=\(data.count)")
                }
            }
        }
        try checkOriginals("batch.SHA256")
        try await atStage("replacement") { try checkReplacedResult(queue) }
        try await atStage("recovery") { try await checkPreservedMovies(queue) }
        // Keep the original static-photo regression and the moving case.
        // Collect both diagnostics even if only one variant fails.
        var captionFailures = [String]()
        for moving in [false, true] {
            let name = moving ? "moving" : "static"
            do {
                try await checkCaptioned(source, root: root, moving: moving)
                try checkOriginals("caption." + name + ".SHA256")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                captionFailures.append(name + " " + error.localizedDescription)
            }
        }
        do {
            try await checkCaptioned(source, root: root, moving: false, forcePrefix: true)
            try checkOriginals("caption.forcedPrefix.SHA256")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            captionFailures.append("forced 41-frame prefix " + error.localizedDescription)
        }
        try await atStage("outputSwap") { try await checkSwappedOutput(source, root: root) }
        try await atStage("pausedWrite") { try await checkPausedFailure(source, root: root) }
        try await atStage("staging") { try checkInterruptedStaging(source, root: root) }
        try await atStage("journal") { try checkJournalRecovery(root: root) }
        try await atStage("expiration") { try await checkExpiredHost(source, root: root) }
        try await atStage("sourceSwap") { try await checkChangedSource(source, root: root, pictureURL: originals[0]) }
        try checkOriginals("final.SHA256")
        if !captionFailures.isEmpty { throw Failure("caption", captionFailures.joined(separator: " | ")) }
        // Run the injected proof after all ordinary queue checks so it cannot
        // warm the native codec or change their first-use sequence.
        // A separate short ordinary photo+audio graph receives the exact
        // known native error identity, not a forged successful result. Its
        // alternate export must independently decode picture and audio.
        try await atStage("batch.nativeDecodeRetry") {
            let render=try await MediaPipeline.prepare(project,fullResolutionStills:true)
            let output=root.appendingPathComponent("native-decode-retry.mp4")
            var injectedRecovery: Bool?
            try await MediaPipeline.export(render,to:output,queuedCoverageRecovery:true,debugNativeDecodeFailure:true,
                                           debugNativeDecodeRecovery: { injectedRecovery = $0 })
            guard injectedRecovery == true else {throw Failure("batch.nativeDecodeRetry.route","Verified alternate route not observed")}
            let decoder=AVAssetImageGenerator(asset:AVURLAsset(url:output))
            let frame=try await decoder.image(at:CMTime(value:300,timescale:600)).image
            guard frame.width==320,frame.height==180,
                  try pixel(frame,80,90)[0]>135,try pixel(frame,240,90)[1]>135 else {
                throw Failure("batch.nativeDecodeRetry.picture","Incorrect decoded picture")
            }
            let early=try await DebugAudioMixSmoke.rms(output,start:0.25)
            let later=try await DebugAudioMixSmoke.rms(output,start:1.25)
            guard early>0.01,later>early*2 else {throw Failure("batch.nativeDecodeRetry.audio","Incorrect decoded PCM")}
        }
        return "QUEUED_NATIVE_DECODE_RETRY_V1: ordinary first=\(firstRecovery ? "recovered" : "no-decode-retry"), second=\(secondRecovery ? "recovered" : "no-decode-retry"); injected exact native error in ordinary photo/audio export; actual replacement decoded both colors and PCM. | EXPORT_PAUSED_PRESENTATION_V1: actual paused batch holds the lease with one waiting job; static status and real widget item/open route, staged title, resumed job and final drain distinguished. | DECODED_EXPORT_COVERAGE_V1: compressed and independently decoded video coverage, delayed audio control. | DECODED_PTS_WITNESS_V1: actual decoded picture with duration metadata omitted, exact packet timestamp extent, duplicate refused. | DECODED_PCM_COVERAGE_V1: actual independent PCM bytes and exact output interval verification with delayed sound. | QUEUED_VIDEO_RETRY_V1: actual truncated picture rejected, alternate render with exact original graph checked by decoded terminal picture and PCM. | QUEUED_SUFFIX_41_V1: genuine independent 41-frame video-only prefix, 19 missing ticks generated from original graph, independently decoded 60/60 exact picture ticks and dimensions. | QUEUED_CAPTION_SUFFIX_V1: actual static caption queue with independent 41-frame picture prefix, decoded 60/60, active caption at recovered tick 880 and absent at 900, PCM and original bytes preserved. | EXPORT_STUDIO_V1 verified serial 320×180 and 320×320 MP4s, fit borders, decoded colors, timed captions on static and moving photos (60/60 each) and PCM, original SHA-256, delayed sound, truncated audio rejection, edit-bound receipts, paused reorder, failed write, targeted cancel, stale tap, source labels, expiry, interrupted retry, competing editor, swapped file and recovered movie."
    }

    /// Keep a same-size replacement distinct from a verified receipt.
    private static func checkReplacedResult(_ queue: BackgroundMovieQueue) throws {
        guard let receipt = queue.receipts.first else { throw Failure("replacement.before", describe(queue)) }
        let bytes = try Data(contentsOf: receipt.url)
        try replaceWithIdenticalCopy(receipt.url, bytes: bytes, stage: "replacement.movie")
        guard queue.verifiedReceipt(receipt.id) == nil,
              queue.jobs.first?.status == .interrupted, queue.receipts.count == 1 else {
            throw Failure("replacement.invalidate", "bytes=\(bytes.count) · \(describe(queue))")
        }
        queue.removeReceipt(receipt.id)
        try queue.debugReopen()
        let after = try Data(contentsOf: receipt.url)
        guard queue.jobs.first?.status == .interrupted, queue.receipts.count == 1,
              after == bytes else {
            throw Failure("replacement.reopen", "bytes=\(after.count)/\(bytes.count) unchanged=\(after == bytes) · \(describe(queue))")
        }
    }

    /// Two files must exist at once so the filesystem cannot reuse the old
    /// file ID. Prove the precondition of both replacement tests explicitly.
    private static func replaceWithIdenticalCopy(_ url: URL, bytes: Data, stage: String) throws {
        let sibling = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try bytes.write(to: sibling, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: sibling) }
        let old = try ExportFileStamp(url)
        let replacement = try ExportFileStamp(sibling)
        guard replacement.identity != old.identity, replacement.bytes == old.bytes else {
            throw Failure(stage, "replacement identity distinct=\(replacement.identity != old.identity) bytes=\(replacement.bytes)/\(old.bytes)")
        }
        guard Darwin.rename(sibling.path, url.path) == 0 else {
            throw Failure(stage, "fixture replacement failed errno=\(errno)")
        }
        let current = try ExportFileStamp(url)
        guard current.identity != old.identity, try Data(contentsOf: url) == bytes else {
            throw Failure(stage, "installed identity distinct=\(current.identity != old.identity) bytes=\(current.bytes)/\(old.bytes)")
        }
    }

    private static func checkCaptioned(_ snapshot: BackgroundExportSnapshot, root: URL, moving: Bool,
                                       forcePrefix: Bool = false) async throws {
        var project = snapshot.project
        guard let audio = project.assets.firstIndex(where: { $0.kind == .audio }) else {
            throw Failure("caption.source", "missing audio, assets=\(project.assets.count)")
        }
        project.assets[audio].captionCues = [
            CaptionCue(startTicks: 300, durationTicks: 600, text: "FRAME CHECK")
        ]
        // Both must meet the same caption clock. A camera ramp additionally
        // exercises frame-by-frame movement over the identical image proxy.
        if moving {
            guard let picture = project.clips.first(where: { $0.track == 0 }),
                  let pan = CameraCurve(points: [
                    .init(position: 0, zoom: 125, x: 100, y: 0),
                    .init(position: 1_000, zoom: 125, x: -100, y: 0)
                  ]) else { throw Failure("caption.pan", "clips=\(project.clips.count)") }
            try project.setCameraCurve(clipID: picture.id, curve: pan)
        }
        let captioned = try BackgroundExportSnapshot(projectKey: snapshot.projectKey, project: project,
                                                     captionStyle: .classic)
        guard let plan = try CaptionBurnPlan.make(project: project, style: .classic),
              plan.durationTicks == 1_200, plan.intervals.count == 1,
              plan.intervals[0].startTicks == 300, plan.intervals[0].endTicks == 900 else {
            throw Failure("caption.plan", "expected one interval [300,900) in 1200 ticks")
        }
        let directory = root.appendingPathComponent(forcePrefix ? "caption-forced-prefix" : (moving ? "caption-moving" : "caption-static"))
        let queue = BackgroundMovieQueue(directory: directory)
        if forcePrefix {
            guard !moving else { throw Failure("caption.prefix", "The independent prefix is the static original graph.") }
            queue.debugCaptionPicturePrefix = root.appendingPathComponent("reader-41-of-60.mp4")
        }
        guard queue.start(captioned) else { throw Failure("caption.start", describe(queue)) }
        await queue.waitForCurrent()
        guard let movie = queue.receipts.first, movie.snapshot == captioned,
              queue.jobs.first?.result?.hasAudio == true else {
            throw Failure("caption.publish", "snapshot=\(queue.receipts.first?.snapshot == captioned) " +
                "audio=\(queue.jobs.first?.result?.hasAudio == true) · \(describe(queue))")
        }
        try DebugExportCoverageSmoke.checkJournal(queue, captioned: true)
        let rms = try await DebugAudioMixSmoke.rms(movie.url, start: 1.25)
        guard rms > 0.04 else { throw Failure("caption.audio", "RMS(1.25)=\(rms) expected>0.04") }
        let count = try await DebugCaptionBurnSmoke.verifyFrameClock(movie.url, plan: plan, frameWidth: 320, frameHeight: 180)
        guard count == 60 else { throw Failure("caption.clock", "decoded=\(count) expected=60") }

        // The red/green diagnostic picture contains no white. Check the actual
        // encoded frames before, during and after a white caption.
        let decoder = AVAssetImageGenerator(asset: AVURLAsset(url: movie.url))
        decoder.apertureMode = .cleanAperture
        decoder.requestedTimeToleranceBefore = .zero
        decoder.requestedTimeToleranceAfter = .zero
        for tick in [120, 280, 300, 600, 880, 900, 1_080] {
            let request = CMTime(value: Int64(tick), timescale: Project.timescale)
            let sample = try await decoder.image(at: request)
            let frame = sample.image
            guard frame.width == 320, frame.height == 180, CMTimeCompare(sample.actualTime, request) == 0 else {
                throw Failure("caption.frame", "tick=\(tick) PTS=\(sample.actualTime.value)/\(sample.actualTime.timescale) " +
                    "decoded=\(frame.width)×\(frame.height) expected=320×180")
            }
            let data = try rgba(frame)
            if moving && (tick == 120 || tick == 1_080) {
                let center = try pixel(frame, 160, 90)
                let delta = Int(center[0]) - Int(center[1])
                guard tick == 120 ? delta > 60 : delta < -60 else {
                    throw Failure("caption.pan", "tick=\(tick) centerRGBA=\(center) R-G=\(delta)")
                }
            }
            let light = stride(from: 0, to: data.count, by: 4).reduce(into: 0) { count, i in
                if min(data[i], data[i + 1], data[i + 2]) >= 176 { count += 1 }
            }
            let active = (300..<900).contains(tick)
            guard active ? light > 50 : light < 5 else {
                throw Failure("caption.pixels", "tick=\(tick) whiteRGB>=176 count=\(light) expected \(active ? ">50" : "<5")")
            }
        }
        try queue.debugReopen()
        guard queue.receipts.first?.snapshot.captionStyle == .classic else {
            throw Failure("caption.reopen", "style=\(queue.receipts.first?.snapshot.captionStyle?.rawValue ?? "none") · \(describe(queue))")
        }
    }

    private static func checkPreservedMovies(_ queue: BackgroundMovieQueue) async throws {
        let storage = try queue.debugStorage()
        guard let receipt = queue.receipts.first else { throw Failure("recovery.before", describe(queue)) }
        try storage.setAsideJournal()
        try queue.debugReopen()
        let preserved = try await queue.recoveryList()
        guard preserved.count == 1, let movie = preserved.first, movie.id == receipt.id,
              queue.verifiedRecovery(movie) == receipt.url, queue.receipts.isEmpty,
              queue.removeRecovery(movie), !queue.removeRecovery(movie),
              ExportFileStamp.info(receipt.url) == nil else {
            throw Failure("recovery.delete", "preserved=\(preserved.count) correctID=\(preserved.first?.id == receipt.id) " +
                "remainingBytes=\(ExportFileStamp.info(receipt.url)?.st_size ?? -1) · \(describe(queue))")
        }
    }

    /// The output path alone cannot authorize publication or cleanup.
    private static func checkSwappedOutput(_ snapshot: BackgroundExportSnapshot, root: URL) async throws {
        let directory = root.appendingPathComponent("output-race")
        let queue = BackgroundMovieQueue(directory: directory)
        let storage = try queue.debugStorage()
        let replacement = Data("foreign bytes".utf8)
        var url: URL?
        queue.debugBeforePublication = { [weak queue] in
            guard let job = queue?.jobs.first else { throw Failure("outputSwap.before", "jobs=0") }
            let target = storage.output(job)
            try replacement.write(to: target, options: .atomic)
            url = target
        }
        guard queue.start(snapshot) else { throw Failure("outputSwap.start", describe(queue)) }
        await queue.waitForCurrent()
        guard let url, queue.jobs.first?.status == .failed, queue.receipts.isEmpty,
              try Data(contentsOf: url) == replacement else {
            let size = url.flatMap { ExportFileStamp.info($0)?.st_size } ?? -1
            throw Failure("outputSwap.publication", "swapped=\(url != nil) bytes=\(size)/\(replacement.count) · \(describe(queue))")
        }
        try queue.debugReopen()
        let restored = try Data(contentsOf: url)
        guard restored == replacement else {
            throw Failure("outputSwap.reopen", "bytes=\(restored.count)/\(replacement.count) · \(describe(queue))")
        }
    }

    /// A stalled paused batch must always release the editor's render slot,
    /// even if the queue cannot persist its final state.
    private static func checkPausedFailure(_ snapshot: BackgroundExportSnapshot, root: URL) async throws {
        let directory = root.appendingPathComponent("paused-failure")
        let queue = BackgroundMovieQueue(directory: directory)
        queue.nextPresets = [.original, .square, .shorts]
        var releases = 0
        guard queue.start(snapshot, onFinished: { releases += 1 }) else { throw Failure("pause.start", describe(queue)) }
        queue.pause(true)
        await queue.waitForCurrent()
        guard releases == 0, queue.state.paused, queue.running, queue.receipts.count == 1 else {
            throw Failure("pause.drain", "releases=\(releases) · \(describe(queue))")
        }
        let competing = BackgroundMovieQueue(directory: directory)
        guard !competing.ready, !competing.needsRecovery, competing.issue != nil else {
            throw Failure("pause.competitor", "ready=\(competing.ready) recovery=\(competing.needsRecovery) · \(describe(competing))")
        }
        let journal = directory.appendingPathComponent("queue-v1.json")
        let before = queue.jobs
        guard before.map(\.status) == [.completed, .waiting, .waiting],
              queue.swapWaiting(earlier: before[1].id, later: before[2].id),
              queue.jobs == [before[0], before[2], before[1]],
              queue.state.paused, queue.running, releases == 0 else {
            throw Failure("pause.swap", "order=\(queue.jobs.map { $0.preset.name }) releases=\(releases) · \(describe(queue))")
        }
        let reordered = queue.jobs
        let saved = try Data(contentsOf: journal)
        let restored = try ExportQueueStore.restore(saved) { $0 == before[0] }
        guard restored.jobs.map(\.id) == reordered.map(\.id), restored.paused,
              !queue.swapWaiting(earlier: before[1].id, later: before[2].id),
              queue.jobs == reordered, try Data(contentsOf: journal) == saved else {
            throw Failure("pause.staleSwap", "reopened=\(restored.jobs.count) journalBytes=\(saved.count) · \(describe(queue))")
        }
        queue.dismissIssue()
        let manager = FileManager.default
        let parked = directory.appendingPathComponent("previous.json")
        try manager.moveItem(at: journal, to: parked)
        try manager.createDirectory(at: journal, withIntermediateDirectories: false)
        guard !queue.swapWaiting(earlier: reordered[1].id, later: reordered[2].id),
              queue.issue != nil, queue.jobs == reordered, queue.state.paused,
              queue.running, releases == 0, try Data(contentsOf: parked) == saved else {
            throw Failure("pause.failedWrite", "unchanged=\(queue.jobs == reordered) releases=\(releases) · \(describe(queue))")
        }
        queue.dismissIssue()
        queue.pause(false)
        guard queue.running, queue.state.paused, queue.issue != nil else {
            throw Failure("pause.failedResume", describe(queue))
        }
        queue.cancel(reason: "Explicit stop")
        guard releases == 1, !queue.running, queue.receipts.count == 1,
              !queue.activityStatus.isWorking, !queue.activityStatus.heldPause,
              queue.jobs.last?.status == .interrupted else {
            throw Failure("pause.release", "releases=\(releases) · \(describe(queue))")
        }
    }

    /// Recover two distinct crash windows and leave unrelated files alone.
    private static func checkInterruptedStaging(_ snapshot: BackgroundExportSnapshot, root: URL) throws {
        let manager = FileManager.default
        let storage = try ExportMovieFiles(directory: root.appendingPathComponent("interrupted"))
        var state = ExportQueueStore()
        let identity = try ExportFileStamp.capture(snapshot)
        try state.enqueue(snapshot, title: "Test", sourceIdentity: identity,
                          presets: [.original, .square], availableBytes: .max)
        guard let job = state.beginNext() else { throw Failure("staging.claim", "jobs=\(state.jobs.count)") }
        try state.advance(job.id, to: .rendering)
        try storage.save(state)
        let result = try storage.create(job)
        let folder = result.deletingLastPathComponent()
        let scratch = folder.appendingPathComponent("zxc-export-" + UUID().uuidString + ".mp4")
        let foreign = folder.appendingPathComponent("untouched.txt")
        let link = folder.appendingPathComponent("zxc-caption-picture-" + UUID().uuidString + ".mp4")
        let content = Data([1, 2, 3])
        try content.write(to: result)
        try storage.pinOutput(job)
        try content.write(to: scratch)
        try content.write(to: foreign)
        try manager.createSymbolicLink(at: link, withDestinationURL: foreign)

        // A UUID folder without the queue marker never proves ownership.
        let other = storage.output(state.jobs[1])
        try manager.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: false)
        try content.write(to: other)
        let competing = BackgroundMovieQueue(directory: storage.directory)
        guard !competing.ready, try Data(contentsOf: result) == content else {
            throw Failure("staging.competitor", "ready=\(competing.ready) bytes=\(ExportFileStamp.info(result)?.st_size ?? -1)")
        }
        for pass in 1...2 {
            let restored = try storage.restore()
            guard restored.jobs.allSatisfy({ $0.status == .interrupted }),
                  ExportFileStamp.info(result) == nil, ExportFileStamp.info(scratch) == nil,
                  ExportFileStamp.info(link) != nil, try Data(contentsOf: other) == content,
                  try Data(contentsOf: foreign) == content else {
                let sizes = [result, scratch, link, other, foreign].map { ExportFileStamp.info($0)?.st_size ?? -1 }
                throw Failure("staging.restore", "pass=\(pass) jobs=\(restored.jobs.map { $0.status.rawValue }) " +
                    "bytes(result,scratch,link,other,foreign)=\(sizes)")
            }
        }
    }

    private static func checkJournalRecovery(root: URL) throws {
        let manager = FileManager.default
        let folder = root.appendingPathComponent("bad-journal")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let content = Data([1, 2, 3])
        let movie = folder.appendingPathComponent("saved.mp4")
        let journal = folder.appendingPathComponent("queue-v1.json")
        try content.write(to: movie)
        try content.write(to: journal)
        let queue = BackgroundMovieQueue(directory: folder)
        guard queue.needsRecovery, !queue.ready, try Data(contentsOf: journal) == content else {
            throw Failure("journal.detect", "ready=\(queue.ready) recovery=\(queue.needsRecovery) · \(describe(queue))")
        }
        queue.preserveAndRestart()
        let names = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard let backup = names.first(where: { $0.lastPathComponent.hasPrefix("preserved-") }),
              queue.ready, !queue.needsRecovery, queue.jobs.isEmpty,
              try Data(contentsOf: backup) == content, try Data(contentsOf: movie) == content,
              queue.savePreset("Recovered", width: 320, height: 180) else {
            throw Failure("journal.preserve", "entries=\(names.count) recovery=\(queue.needsRecovery) · \(describe(queue))")
        }
    }

    private static func checkExpiredHost(_ snapshot: BackgroundExportSnapshot, root: URL) async throws {
        let queue = BackgroundMovieQueue(directory: root.appendingPathComponent("expired"))
        var released = 0
        queue.nextPresets = [.original, .square]
        guard queue.start(snapshot, onFinished: { released += 1 }) else { throw Failure("expiry.start", describe(queue)) }
        queue.cancel(reason: "Test expiration")
        queue.pause(false)
        guard released == 0, queue.stopping, queue.state.paused, queue.jobs.count == 2,
              !queue.enqueue(snapshot, presets: [.original]),
              !queue.retry(queue.jobs[1].id) else {
            throw Failure("expiry.stop", "releases=\(released) stopping=\(queue.stopping) · \(describe(queue))")
        }
        await queue.waitForCurrent()
        guard released == 1, queue.state.paused, !queue.running, queue.receipts.isEmpty,
              queue.jobs.map(\.status) == [.cancelled, .interrupted],
              !queue.start(snapshot) else {
            throw Failure("expiry.release", "releases=\(released) · \(describe(queue))")
        }
    }

    /// Replace only our disposable synthetic test proxy, never an original.
    private static func checkChangedSource(_ snapshot: BackgroundExportSnapshot, root: URL,
                                           pictureURL: URL) async throws {
        let folder = root.appendingPathComponent("changed")
        let queue = BackgroundMovieQueue(directory: folder)
        guard queue.enqueue(snapshot, presets: [.original]) else { throw Failure("source.stage", describe(queue)) }
        try queue.debugReopen()
        let restored = queue
        guard let job = restored.jobs.first, job.status == .interrupted else { throw Failure("source.reopen", describe(restored)) }
        let current: (BackgroundExportSnapshot) -> Bool = { $0 == snapshot }
        let initial = ExportSourceCheck(queue: restored, active: true, isCurrent: current)
        let labels = await initial.verifiedIDs(queue: restored, isCurrent: current)
        let differentProject = ExportSourceCheck(queue: restored, active: true, isCurrent: { _ in false })
        let stale = await initial.verifiedIDs(queue: restored, isCurrent: { _ in false })
        guard labels == [job.id], initial != differentProject, stale.isEmpty else {
            throw Failure("source.labels", "current=\(labels.count) stale=\(stale.count) distinct=\(initial != differentProject)")
        }
        let proxy = pictureURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("still.mov")
        let copy = try Data(contentsOf: proxy)
        // Change the proxy after a real encode and media inspection. Publication
        // must still fail and only this attempt's staging may be discarded.
        let running = BackgroundMovieQueue(directory: root.appendingPathComponent("source-race"))
        var replaced = false
        running.debugBeforePublication = {
            try replaceWithIdenticalCopy(proxy, bytes: copy, stage: "replacement.proxy")
            replaced = true
        }
        guard running.start(snapshot) else { throw Failure("source.start", describe(running)) }
        await running.waitForCurrent()
        guard replaced, running.jobs.first?.status == .failed, running.receipts.isEmpty,
              running.issue == ExportIssue.source.localizedDescription, !running.running,
              !restored.retry(job.id) else {
            throw Failure("source.retry", "replaced=\(replaced) code=\(restored.issue ?? "none") · \(describe(running))")
        }
        // Failed actions preserve all IDs and statuses. The mounted sheet must
        // still discard its previous "Current" labels and recheck the inputs.
        let afterRetry = ExportSourceCheck(queue: restored, active: true, isCurrent: current)
        let rechecked = await afterRetry.verifiedIDs(queue: restored, isCurrent: current)
        guard initial != afterRetry, rechecked.isEmpty,
              !restored.enqueue(snapshot, presets: [.square], expectedIdentity: job.sourceIdentity) else {
            throw Failure("source.variant", "rechecked=\(rechecked.count) revised=\(initial != afterRetry) · \(describe(restored))")
        }
        let afterVariant = ExportSourceCheck(queue: restored, active: true, isCurrent: current)
        guard afterVariant != afterRetry,
              restored.jobs == [job], restored.receipts.isEmpty else {
            throw Failure("source.invalidate", "revised=\(afterVariant != afterRetry) · \(describe(restored))")
        }
    }

    private static func pixel(_ frame: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
        guard let part = frame.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            throw Failure("crop", "point=(\(x),\(y)) frame=\(frame.width)×\(frame.height)")
        }
        return try rgba(part)
    }

    /// Own the bytes for the entire draw. Sample the same SDR color space on
    /// the simulator and device regardless of their display profile.
    private static func rgba(_ image: CGImage) throws -> [UInt8] {
        let width = image.width, height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        try buffer.withUnsafeMutableBytes { raw in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                      CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw Failure("raster", "RGBA canvas=\(width)×\(height) stride=\(width * 4)")
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return buffer
    }
}
#endif
