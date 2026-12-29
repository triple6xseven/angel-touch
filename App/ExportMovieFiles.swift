// SPDX-License-Identifier: MIT
import AVFoundation
import Darwin
import EditingCore
import Foundation

/// A verified local movie whose receipt may no longer be in the journal.
/// URLs are derived from validated attempts, never decoded from disk.
struct ExportStorageMovie: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: URL
    let result: ExportFileInfo
    let completed: Date
}

/// Copies share a nonblocking, exclusive lease on one queue directory. A
/// separate queue cannot restore our waiting jobs or remove active staging.
struct ExportMovieFiles: Sendable {
    let directory: URL
    private let lease: ExportStorageLease
    private var root: ExportStorageDirectory { lease.root }
    private let manager = FileManager.default
    private static let journal = "queue-v1.json"
    private static let ownerName = ".angel-attempt-v1"
    private static let pinName = ".angel-output-v1"
    private static let receiptName = ".angel-completed-v1"

    init(directory custom: URL? = nil) throws {
        var url: URL
        if let custom { url = custom }
        else {
            url = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
                .appendingPathComponent("AngelMovieQueue", isDirectory: true)
        }
        try Self.validateDirectory(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        lease = try ExportStorageLease(root: ExportStorageDirectory(url))
        if custom == nil {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
        directory = url
    }

    private static func validateDirectory(_ url: URL) throws {
        guard url.isFileURL, !url.path.utf8.contains(0),
              !url.pathComponents.contains("."), !url.pathComponents.contains("..") else { throw ExportIssue.archive }
        // iOS may spell its own sandbox prefix using /var or /private/var.
        // Below the trusted roots, reject a linked ancestor before mkdir.
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let trusted = [manager.temporaryDirectory.path] + support.map(\.path)
        var ancestor = url
        while !trusted.contains(ancestor.path) && ancestor.path != "/" {
            if let found = ExportFileStamp.info(ancestor),
               found.st_mode & mode_t(S_IFMT) != mode_t(S_IFDIR) { throw ExportIssue.archive }
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { throw ExportIssue.archive }
            ancestor = parent
        }
    }

    var hasJournal: Bool { (try? root.info(Self.journal)) != nil }

    func restore() throws -> ExportQueueStore {
        try lease.check()
        guard try root.info(Self.journal) != nil else { return ExportQueueStore() }
        let data = try root.read(Self.journal, limit: ExportQueueStore.archiveLimit)
        var unfinished: [ExportJob] = []
        let result = try ExportQueueStore.restore(data, interrupted: {
            unfinished.append($0)
        }, verified: verified)
        for job in unfinished { try? discard(job) }
        return result
    }

    /// Requires explicit user confirmation. Never overwrite an earlier backup.
    func setAsideJournal() throws {
        try lease.check()
        _ = try ExportFileStamp(directory.appendingPathComponent(Self.journal))
        try root.moveExclusively(Self.journal, to: "preserved-" + UUID().uuidString + ".json")
    }

    func save(_ store: ExportQueueStore) throws {
        try lease.check()
        let journal = directory.appendingPathComponent(Self.journal)
        if try root.info(Self.journal) != nil { _ = try ExportFileStamp(journal) }
        try store.archive().write(to: journal, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // Do the first encoding off the main actor during preparation. A lease
    // also primes its cache while restoring a journal on the worker.
    func prepareReceipt(_ job: ExportJob) async throws {
        try Task.checkCancellation()
        _ = try lease.recipeDigest(job)
        try Task.checkCancellation()
    }

    private struct Owner: Codable, Equatable {
        let id: UUID
        let snapshot: UUID
        let source: Data
        let captioned: Bool
        // Old signed records still decode. They are recoverable as standalone
        // movies, but cannot prove which edit the journal is describing.
        let recipe: Data?
        let directoryIdentity: String

        init(_ job: ExportJob, directory: ExportStorageDirectory, recipe: Data) {
            id = job.id
            snapshot = job.snapshot.id
            source = job.sourceIdentity
            captioned = job.snapshot.captionStyle != nil
            self.recipe = recipe
            directoryIdentity = directory.identity
        }
    }

    private struct Pin: Codable, Equatable {
        let owner: Owner
        let bytes: Int64
        let identity: Data
    }

    private struct Receipt: Codable {
        let pin: Pin
        let result: ExportFileInfo
        let completed: Date
    }

    private struct Slot {
        let owner: Owner
        let folder: ExportStorageDirectory
        var output: URL {
            folder.url.appendingPathComponent(owner.captioned ? "Angel-Captioned.mp4" : "Angel-Clean.mp4")
        }
    }

    private func folder(_ id: UUID) throws -> ExportStorageDirectory {
        try lease.check()
        return try ExportStorageDirectory(directory.appendingPathComponent(id.uuidString, isDirectory: true), parent: root)
    }

    private func slot(_ id: UUID) throws -> Slot {
        let directory = try folder(id)
        let owner = try lease.read(Owner.self, from: directory, name: Self.ownerName)
        guard owner.id == id, owner.directoryIdentity == directory.identity else { throw ExportIssue.archive }
        return Slot(owner: owner, folder: directory)
    }

    private func slot(_ job: ExportJob) throws -> Slot {
        let slot = try slot(job.id)
        let recipe = try lease.recipeDigest(job)
        guard slot.owner == Owner(job, directory: slot.folder, recipe: recipe) else { throw ExportIssue.archive }
        return slot
    }

    private func ids() throws -> [UUID] {
        try lease.check()
        return try manager.contentsOfDirectory(atPath: directory.path).compactMap { name in
            guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
            return id
        }
    }

    private func pipelineScratch(_ name: String) -> Bool {
        for prefix in ["zxc-export-", "zxc-caption-picture-"] where name.hasPrefix(prefix) && name.hasSuffix(".mp4") {
            let suffix = String(name.dropFirst(prefix.count).dropLast(4))
            if UUID(uuidString: suffix)?.uuidString == suffix { return true }
        }
        return false
    }

    func availableBytes() throws -> Int64 {
        try lease.check()
        let attrs = try manager.attributesOfFileSystem(forPath: directory.path)
        guard let free = attrs[.systemFreeSize] as? NSNumber else { throw ExportIssue.capacity }
        var remaining = ExportQueueStore.outputLimit
        // Charge only proven queue files against the private limit. System
        // free space still accounts for every byte, including unknown files.
        for id in try ids() {
            guard let owned = try? slot(id) else { continue }
            if let file = try? checkedOutput(owned) {
                guard remaining >= file.bytes else { throw ExportIssue.capacity }
                remaining -= file.bytes
            }
            try owned.folder.check()
            for name in try manager.contentsOfDirectory(atPath: owned.folder.url.path) where pipelineScratch(name) {
                guard let stamp = try? ExportFileStamp(owned.folder.url.appendingPathComponent(name)) else { continue }
                guard remaining >= stamp.bytes else { throw ExportIssue.capacity }
                remaining -= stamp.bytes
            }
        }
        return min(remaining, free.int64Value - 128 * 1_024 * 1_024)
    }

    func output(_ job: ExportJob) -> URL {
        directory.appendingPathComponent(job.id.uuidString, isDirectory: true)
            .appendingPathComponent(job.snapshot.captionStyle == nil ? "Angel-Clean.mp4" : "Angel-Captioned.mp4")
    }

    func create(_ job: ExportJob) throws -> URL {
        try lease.check()
        guard Darwin.mkdirat(root.descriptor, job.id.uuidString, mode_t(0o700)) == 0 else { throw ExportIssue.archive }
        let owned = try folder(job.id)
        let owner = try Owner(job, directory: owned, recipe: lease.recipeDigest(job))
        try lease.write(owner, to: owned, name: Self.ownerName)
        return output(job)
    }

    /// Called immediately on return from the canonical writer. The first
    /// identity wins, including across relaunches. Never rebind a replacement.
    func pinOutput(_ job: ExportJob) throws {
        let owned = try slot(job)
        if try owned.folder.info(Self.pinName) == nil {
            let file = try ExportFileStamp(owned.output)
            let pin = Pin(owner: owned.owner, bytes: file.bytes, identity: file.identity)
            try lease.write(pin, to: owned.folder, name: Self.pinName)
        }
        _ = try checkedOutput(owned)
    }

    private func checkedOutput(_ owned: Slot) throws -> Pin {
        try owned.folder.check()
        let pin = try lease.read(Pin.self, from: owned.folder, name: Self.pinName)
        let file = try ExportFileStamp(owned.output)
        guard pin.owner == owned.owner, pin.bytes == file.bytes, pin.identity == file.identity else {
            throw ExportIssue.result
        }
        return pin
    }

    /// Write a recoverable receipt only after the worker inspected this exact
    /// file and validated the immutable input, canvas and clock. A later journal
    /// failure must not make this file eligible for automatic staging deletion.
    func certify(_ job: ExportJob) throws {
        let owned = try slot(job)
        let pin = try checkedOutput(owned)
        guard job.status == .completed, let file = job.result, let date = job.completed,
              file.identity == pin.identity, file.bytes == pin.bytes, lease.inspected(job.id, file) else {
            throw ExportIssue.result
        }
        try lease.write(Receipt(pin: pin, result: file, completed: date), to: owned.folder, name: Self.receiptName)
        guard verified(job) else { throw ExportIssue.result }
    }

    private func movie(_ owned: Slot) throws -> ExportStorageMovie {
        let receipt = try lease.read(Receipt.self, from: owned.folder, name: Self.receiptName)
        let pin = try checkedOutput(owned)
        guard receipt.pin == pin, receipt.result.identity == pin.identity, receipt.result.bytes == pin.bytes
        else { throw ExportIssue.result }
        return ExportStorageMovie(id: owned.owner.id, url: owned.output,
                                  result: receipt.result, completed: receipt.completed)
    }

    func verified(_ job: ExportJob) -> Bool {
        guard job.status == .completed, let saved = try? movie(slot(job)) else { return false }
        return saved.result == job.result && saved.completed == job.completed
    }

    func recoveredMovies(excluding idsInHistory: Set<UUID>) throws -> [ExportStorageMovie] {
        try ids().compactMap { id -> ExportStorageMovie? in
            try Task.checkCancellation()
            guard !idsInHistory.contains(id) else { return nil }
            return try? movie(slot(id))
        }.sorted { $0.completed > $1.completed }
    }

    func verified(_ saved: ExportStorageMovie) -> Bool {
        (try? movie(slot(saved.id))) == saved
    }

    /// No arbitrary URL accepted. Reconstruct the path from the slot and
    /// repeat the identity check at the user's explicit deletion action.
    func discard(_ saved: ExportStorageMovie) throws {
        let owned = try slot(saved.id)
        guard try movie(owned) == saved else { throw ExportIssue.result }
        try owned.folder.remove(owned.output.lastPathComponent, matching: saved.result.identity)
        try clearMarkers(owned, certified: true)
    }

    private func clearMarkers(_ owned: Slot, certified: Bool) throws {
        let folder = owned.folder
        func clear<T: Decodable>(_ type: T.Type, _ name: String, _ matches: (T) -> Bool) throws {
            let identity = try ExportFileStamp(folder.url.appendingPathComponent(name)).identity
            guard matches(try lease.read(type, from: folder, name: name)) else { throw ExportIssue.archive }
            try folder.remove(name, matching: identity)
        }
        if certified { try clear(Receipt.self, Self.receiptName) { $0.pin.owner == owned.owner } }
        if try folder.info(Self.pinName) != nil {
            try clear(Pin.self, Self.pinName) { $0.owner == owned.owner }
        }
        try clear(Owner.self, Self.ownerName) { $0 == owned.owner }
        try folder.check()
        // Only an empty directory can be removed. Unrelated paths remain.
        _ = Darwin.unlinkat(root.descriptor, owned.owner.id.uuidString, AT_REMOVEDIR)
    }

    func discard(_ job: ExportJob) throws {
        let owned = try slot(job)
        if job.status == .completed {
            guard verified(job) else { throw ExportIssue.result }
            try discard(movie(owned))
            return
        }
        // Never reinterpret a certified result as scratch, even if a damaged
        // journal still describes the job as waiting or cancelled.
        guard try owned.folder.info(Self.receiptName) == nil else { return }
        if try owned.folder.info(owned.output.lastPathComponent) != nil {
            let pin = try checkedOutput(owned)
            try owned.folder.remove(owned.output.lastPathComponent, matching: pin.identity)
        }
        try owned.folder.check()
        for name in try manager.contentsOfDirectory(atPath: owned.folder.url.path) where pipelineScratch(name) {
            if let stamp = try? ExportFileStamp(owned.folder.url.appendingPathComponent(name)) {
                try owned.folder.remove(name, matching: stamp.identity)
            }
        }
        try clearMarkers(owned, certified: false)
    }

    func inspect(_ job: ExportJob, composition: AVAsset) async throws -> ExportFileInfo {
        try pinOutput(job)
        let owned = try slot(job)
        let url = owned.output
        let file = try checkedOutput(owned)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let seconds = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first,
              let format = try await track.load(.formatDescriptions).first else { throw ExportIssue.result }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
        guard let w = Int(exactly: bounds.width.rounded()), let h = Int(exactly: bounds.height.rounded())
        else { throw ExportIssue.result }
        let code = CMFormatDescriptionGetMediaSubType(format)
        let codec = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let expectedTicks = job.snapshot.project.clips.lazy
            .map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
        try await ExportTrackCoverageCheck.verify(original: composition, output: url, expectedTicks: expectedTicks)
        try Task.checkCancellation()
        guard try checkedOutput(slot(job)) == file else { throw ExportIssue.result }
        let result = ExportFileInfo(bytes: file.bytes, seconds: seconds, width: w, height: h,
                                    codec: String(decoding: codec, as: UTF8.self),
                                    hasAudio: !audio.isEmpty, identity: file.identity)
        lease.recordInspection(job.id, result)
        return result
    }
}
