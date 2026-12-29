#if DEBUG
import AVFoundation
import CryptoKit
import EditingCore
import Foundation

/// Runs only with synthetic local inputs and a fresh queue directory.
@MainActor
enum DebugExportStudioSmoke {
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
        guard queue.start(source, onFinished: { finished += 1 }) else { throw ExportIssue.state }
        queue.pause(true)
        await queue.waitForCurrent()
        guard finished == 0, queue.jobs.map(\.status) == [.completed, .waiting],
              let previous = queue.jobs.first, let next = queue.jobs.last else { throw ExportIssue.state }
        queue.pause(false)
        // The second task has the lane but cannot run before this actor yields.
        // Replay the first row's delayed tap at that exact boundary.
        guard queue.attempt == next.id, next.id != previous.id else { throw ExportIssue.state }
        queue.cancel(attempt: previous.id)
        await queue.waitForCurrent()
        guard finished == 1, queue.issue == nil, !queue.running, queue.receipts.count == 2,
              Set(queue.receipts.map(\.url)).count == 2 else { throw ExportIssue.state }
        for (index, receipt) in queue.receipts.enumerated() {
            guard receipt.snapshot == source, queue.jobs[index].result?.hasAudio == true,
                  queue.jobs[index].result?.bytes ?? 0 > 0 else { throw ExportIssue.result }
            let decoder = AVAssetImageGenerator(asset: AVURLAsset(url: receipt.url))
            decoder.appliesPreferredTrackTransform = true
            let frame = try await decoder.image(at: CMTime(value: 300, timescale: 600)).image
            guard frame.width == 320, frame.height == (index == 0 ? 180 : 320),
                  try pixel(frame, 80, frame.height / 2)[0] > 135,
                  try pixel(frame, 240, frame.height / 2)[1] > 135 else { throw ExportIssue.result }
            if index == 1 {
                guard try pixel(frame, 80, 20).prefix(3).allSatisfy({ $0 < 40 }) else { throw ExportIssue.result }
            }
            let early = try await DebugAudioMixSmoke.rms(receipt.url, start: 0.25)
            let later = try await DebugAudioMixSmoke.rms(receipt.url, start: 1.25)
            guard early > 0.01, later > early * 2 else { throw ExportIssue.result }
        }
        guard queue.start(source), let active = queue.jobs.last, active.id == queue.attempt else {
            throw ExportIssue.state
        }
        queue.cancel(attempt: active.id)
        await queue.waitForCurrent()
        guard let cancelled = queue.jobs.last, cancelled.id == active.id,
              cancelled.status == .cancelled, queue.receipts.count == 2,
              queue.retry(cancelled.id) else { throw ExportIssue.state }
        try queue.debugReopen()
        guard queue.jobs.last?.status == .interrupted, queue.receipts.count == 2,
              try originals.map({ SHA256.hash(data: try Data(contentsOf: $0)) }) == before else { throw ExportIssue.result }
        try checkReplacedResult(queue)
        try await checkPreservedMovies(queue)
        try await checkCaptioned(source, root: root)
        try await checkSwappedOutput(source, root: root)
        try await checkPausedFailure(source, root: root)
        try checkInterruptedStaging(source, root: root)
        try checkJournalRecovery(root: root)
        try await checkExpiredHost(source, root: root)
        try await checkChangedSource(source, root: root, pictureURL: originals[0])
        guard try originals.map({ SHA256.hash(data: try Data(contentsOf: $0)) }) == before else {
            throw ExportIssue.source
        }
        return "EXPORT_STUDIO_V1 verified serial 320×180 and 320×320 MP4s, fit borders, decoded colors, timed captions and PCM, original SHA-256, paused reorder, failed write, targeted cancel, stale tap, source labels, expiry, interrupted retry, competing editor, swapped file and recovered movie."
    }

    /// Keep a same-size replacement distinct from a verified receipt.
    private static func checkReplacedResult(_ queue: BackgroundMovieQueue) throws {
        guard let receipt = queue.receipts.first else { throw ExportIssue.result }
        let bytes = try Data(contentsOf: receipt.url)
        try bytes.write(to: receipt.url, options: .atomic)
        guard queue.verifiedReceipt(receipt.id) == nil,
              queue.jobs.first?.status == .interrupted, queue.receipts.count == 1 else {
            throw ExportIssue.result
        }
        queue.removeReceipt(receipt.id)
        try queue.debugReopen()
        guard queue.jobs.first?.status == .interrupted, queue.receipts.count == 1,
              try Data(contentsOf: receipt.url) == bytes else { throw ExportIssue.result }
    }

    private static func checkCaptioned(_ snapshot: BackgroundExportSnapshot, root: URL) async throws {
        var project = snapshot.project
        guard let audio = project.assets.firstIndex(where: { $0.kind == .audio }) else { throw ExportIssue.source }
        project.assets[audio].captionCues = [
            CaptionCue(startTicks: 300, durationTicks: 600, text: "FRAME CHECK")
        ]
        let captioned = try BackgroundExportSnapshot(projectKey: snapshot.projectKey, project: project,
                                                     captionStyle: .classic)
        let queue = BackgroundMovieQueue(directory: root.appendingPathComponent("caption-check"))
        guard queue.start(captioned) else { throw ExportIssue.state }
        await queue.waitForCurrent()
        guard let movie = queue.receipts.first, movie.snapshot == captioned,
              queue.jobs.first?.result?.hasAudio == true,
              try await DebugAudioMixSmoke.rms(movie.url, start: 1.25) > 0.04 else { throw ExportIssue.result }

        // The red/green diagnostic picture contains no white. Check the actual
        // encoded frames before, during and after a white caption.
        let decoder = AVAssetImageGenerator(asset: AVURLAsset(url: movie.url))
        decoder.requestedTimeToleranceBefore = .zero
        decoder.requestedTimeToleranceAfter = .zero
        for tick in [120, 600, 1_080] {
            let frame = try await decoder.image(at: CMTime(value: Int64(tick), timescale: 600)).image
            guard frame.width == 320, frame.height == 180,
                  let bitmap = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 1_280,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                     CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { throw ExportIssue.result }
            bitmap.draw(frame, in: CGRect(x: 0, y: 0, width: 320, height: 180))
            let light = withExtendedLifetime(bitmap) {
                stride(from: 0, to: 320 * 180 * 4, by: 4).reduce(into: 0) { count, i in
                    if min(data[i], data[i + 1], data[i + 2]) >= 176 { count += 1 }
                }
            }
            guard tick == 600 ? light > 50 : light < 5 else { throw ExportIssue.result }
        }
        try queue.debugReopen()
        guard queue.receipts.first?.snapshot.captionStyle == .classic else { throw ExportIssue.result }
    }

    private static func checkPreservedMovies(_ queue: BackgroundMovieQueue) async throws {
        let storage = try queue.debugStorage()
        guard let receipt = queue.receipts.first else { throw ExportIssue.result }
        try storage.setAsideJournal()
        try queue.debugReopen()
        let preserved = try await queue.recoveryList()
        guard preserved.count == 1, let movie = preserved.first, movie.id == receipt.id,
              queue.verifiedRecovery(movie) == receipt.url, queue.receipts.isEmpty,
              queue.removeRecovery(movie), !queue.removeRecovery(movie),
              ExportFileStamp.info(receipt.url) == nil else { throw ExportIssue.archive }
    }

    /// The output path alone cannot authorize publication or cleanup.
    private static func checkSwappedOutput(_ snapshot: BackgroundExportSnapshot, root: URL) async throws {
        let directory = root.appendingPathComponent("output-race")
        let queue = BackgroundMovieQueue(directory: directory)
        let storage = try queue.debugStorage()
        let replacement = Data("foreign bytes".utf8)
        var url: URL?
        queue.debugBeforePublication = { [weak queue] in
            guard let job = queue?.jobs.first else { throw ExportIssue.state }
            let target = storage.output(job)
            try replacement.write(to: target, options: .atomic)
            url = target
        }
        guard queue.start(snapshot) else { throw ExportIssue.state }
        await queue.waitForCurrent()
        guard let url, queue.jobs.first?.status == .failed, queue.receipts.isEmpty,
              try Data(contentsOf: url) == replacement else { throw ExportIssue.result }
        try queue.debugReopen()
        guard try Data(contentsOf: url) == replacement else { throw ExportIssue.archive }
    }

    /// A stalled paused batch must always release the editor's render slot,
    /// even if the queue cannot persist its final state.
    private static func checkPausedFailure(_ snapshot: BackgroundExportSnapshot, root: URL) async throws {
        let directory = root.appendingPathComponent("paused-failure")
        let queue = BackgroundMovieQueue(directory: directory)
        queue.nextPresets = [.original, .square, .shorts]
        var releases = 0
        guard queue.start(snapshot, onFinished: { releases += 1 }) else { throw ExportIssue.state }
        queue.pause(true)
        await queue.waitForCurrent()
        guard releases == 0, queue.state.paused, queue.running, queue.receipts.count == 1 else {
            throw ExportIssue.state
        }
        let competing = BackgroundMovieQueue(directory: directory)
        guard !competing.ready, !competing.needsRecovery, competing.issue != nil else { throw ExportIssue.state }
        let journal = directory.appendingPathComponent("queue-v1.json")
        let before = queue.jobs
        guard before.map(\.status) == [.completed, .waiting, .waiting],
              queue.swapWaiting(earlier: before[1].id, later: before[2].id),
              queue.jobs == [before[0], before[2], before[1]],
              queue.state.paused, queue.running, releases == 0 else { throw ExportIssue.state }
        let reordered = queue.jobs
        let saved = try Data(contentsOf: journal)
        let restored = try ExportQueueStore.restore(saved) { $0 == before[0] }
        guard restored.jobs.map(\.id) == reordered.map(\.id), restored.paused,
              !queue.swapWaiting(earlier: before[1].id, later: before[2].id),
              queue.jobs == reordered, try Data(contentsOf: journal) == saved else { throw ExportIssue.state }
        queue.dismissIssue()
        let manager = FileManager.default
        let parked = directory.appendingPathComponent("previous.json")
        try manager.moveItem(at: journal, to: parked)
        try manager.createDirectory(at: journal, withIntermediateDirectories: false)
        guard !queue.swapWaiting(earlier: reordered[1].id, later: reordered[2].id),
              queue.issue != nil, queue.jobs == reordered, queue.state.paused,
              queue.running, releases == 0, try Data(contentsOf: parked) == saved else { throw ExportIssue.state }
        queue.dismissIssue()
        queue.pause(false)
        guard queue.running, queue.state.paused, queue.issue != nil else { throw ExportIssue.state }
        queue.cancel(reason: "Explicit stop")
        guard releases == 1, !queue.running, queue.receipts.count == 1,
              queue.jobs.last?.status == .interrupted else { throw ExportIssue.state }
    }

    /// Recover two distinct crash windows and leave unrelated files alone.
    private static func checkInterruptedStaging(_ snapshot: BackgroundExportSnapshot, root: URL) throws {
        let manager = FileManager.default
        let storage = try ExportMovieFiles(directory: root.appendingPathComponent("interrupted"))
        var state = ExportQueueStore()
        let identity = try ExportFileStamp.capture(snapshot)
        try state.enqueue(snapshot, title: "Test", sourceIdentity: identity,
                          presets: [.original, .square], availableBytes: .max)
        guard let job = state.beginNext() else { throw ExportIssue.state }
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
        guard !competing.ready, try Data(contentsOf: result) == content else { throw ExportIssue.archive }
        for _ in 0..<2 {
            let restored = try storage.restore()
            guard restored.jobs.allSatisfy({ $0.status == .interrupted }),
                  ExportFileStamp.info(result) == nil, ExportFileStamp.info(scratch) == nil,
                  ExportFileStamp.info(link) != nil, try Data(contentsOf: other) == content,
                  try Data(contentsOf: foreign) == content else { throw ExportIssue.archive }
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
            throw ExportIssue.archive
        }
        queue.preserveAndRestart()
        let names = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard let backup = names.first(where: { $0.lastPathComponent.hasPrefix("preserved-") }),
              queue.ready, !queue.needsRecovery, queue.jobs.isEmpty,
              try Data(contentsOf: backup) == content, try Data(contentsOf: movie) == content,
              queue.savePreset("Recovered", width: 320, height: 180) else { throw ExportIssue.archive }
    }

    private static func checkExpiredHost(_ snapshot: BackgroundExportSnapshot, root: URL) async throws {
        let queue = BackgroundMovieQueue(directory: root.appendingPathComponent("expired"))
        var released = 0
        queue.nextPresets = [.original, .square]
        guard queue.start(snapshot, onFinished: { released += 1 }) else { throw ExportIssue.state }
        queue.cancel(reason: "Test expiration")
        queue.pause(false)
        guard released == 0, queue.stopping, queue.state.paused,
              !queue.enqueue(snapshot, presets: [.original]),
              !queue.retry(queue.jobs[1].id) else { throw ExportIssue.state }
        await queue.waitForCurrent()
        guard released == 1, queue.state.paused, !queue.running, queue.receipts.isEmpty,
              queue.jobs.map(\.status) == [.cancelled, .interrupted],
              !queue.start(snapshot) else { throw ExportIssue.state }
    }

    /// Replace only our disposable synthetic test proxy, never an original.
    private static func checkChangedSource(_ snapshot: BackgroundExportSnapshot, root: URL,
                                           pictureURL: URL) async throws {
        let folder = root.appendingPathComponent("changed")
        let queue = BackgroundMovieQueue(directory: folder)
        guard queue.enqueue(snapshot, presets: [.original]) else { throw ExportIssue.state }
        try queue.debugReopen()
        let restored = queue
        guard let job = restored.jobs.first, job.status == .interrupted else { throw ExportIssue.state }
        let current: (BackgroundExportSnapshot) -> Bool = { $0 == snapshot }
        let initial = ExportSourceCheck(queue: restored, active: true, isCurrent: current)
        let labels = await initial.verifiedIDs(queue: restored, isCurrent: current)
        let differentProject = ExportSourceCheck(queue: restored, active: true, isCurrent: { _ in false })
        let stale = await initial.verifiedIDs(queue: restored, isCurrent: { _ in false })
        guard labels == [job.id], initial != differentProject, stale.isEmpty else { throw ExportIssue.source }
        let proxy = pictureURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("still.mov")
        let copy = try Data(contentsOf: proxy)
        // Change the proxy after a real encode and media inspection. Publication
        // must still fail and only this attempt's staging may be discarded.
        let running = BackgroundMovieQueue(directory: root.appendingPathComponent("source-race"))
        var replaced = false
        running.debugBeforePublication = {
            try copy.write(to: proxy, options: .atomic)
            replaced = true
        }
        guard running.start(snapshot) else { throw ExportIssue.state }
        await running.waitForCurrent()
        guard replaced, running.jobs.first?.status == .failed, running.receipts.isEmpty,
              running.issue == ExportIssue.source.localizedDescription, !running.running,
              !restored.retry(job.id) else { throw ExportIssue.source }
        // Failed actions preserve all IDs and statuses. The mounted sheet must
        // still discard its previous "Current" labels and recheck the inputs.
        let afterRetry = ExportSourceCheck(queue: restored, active: true, isCurrent: current)
        let rechecked = await afterRetry.verifiedIDs(queue: restored, isCurrent: current)
        guard initial != afterRetry, rechecked.isEmpty,
              !restored.enqueue(snapshot, presets: [.square], expectedIdentity: job.sourceIdentity) else {
            throw ExportIssue.source
        }
        let afterVariant = ExportSourceCheck(queue: restored, active: true, isCurrent: current)
        guard afterVariant != afterRetry,
              restored.jobs == [job], restored.receipts.isEmpty else { throw ExportIssue.source }
    }

    private static func pixel(_ frame: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
        guard let part = frame.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                  CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data?.assumingMemoryBound(to: UInt8.self) else { throw ExportIssue.result }
        context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return withExtendedLifetime(context) { Array(UnsafeBufferPointer(start: data, count: 4)) }
    }
}
#endif
