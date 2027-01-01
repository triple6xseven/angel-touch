// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The platform adapter independently reads bytes, SHA256, decoded image
/// geometry/color, and actual output alpha. The disk store does not treat the
/// receipt text, filename, or a PNG header alone as a verified image.
public struct BatchCutoutDiskVerifier: Sendable {
    public let input: @Sendable (URL, BatchCutoutInputReceipt) throws -> Bool
    public let result: @Sendable (URL, BatchCutoutResultReceipt) throws -> Bool
    public init(input: @escaping @Sendable (URL, BatchCutoutInputReceipt) throws -> Bool,
                result: @escaping @Sendable (URL, BatchCutoutResultReceipt) throws -> Bool) {
        self.input = input; self.result = result
    }
}

public enum BatchCutoutDiskIssue: Error, Equatable, Sendable {
    case busy, invalidJournal, unsafePath, invalidReceipt, existingDirectory, missingPayload, quotaExceeded
}

/// A just-committed result for incremental app progress. Its payload was
/// independently verified before atomic publication. Revalidate at explicit
/// export/share or after reopening; do not re-decode all previous results
/// merely to update a progress counter.
public struct BatchCutoutVerifiedResult: Equatable, Sendable {
    public let receipt: BatchCutoutResultReceipt
    public let url: URL
}

/// Temporary verified copies of result PNGs with distinct names. The UI
/// retains this lease until the system share activity completes, not merely
/// until the presenting view disappears. Input files are never shared.
public final class BatchCutoutShareLease: Sendable {
    public let files: [URL]
    private let ownership: BatchCutoutShareDirectoryOwnership
    fileprivate init(files: [URL], ownership: BatchCutoutShareDirectoryOwnership) {
        self.files = files; self.ownership = ownership
    }
    deinit { ownership.retire() }
}

/// Identity of a private share directory, not ownership of its old pathname.
/// Retain the root as well as the child to reject ordinary sequential moves.
/// The host still owns exclusive access; this is not an atomic race guarantee.
fileprivate struct BatchCutoutShareDirectoryOwnership: Sendable {
    struct Identity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64

        init(_ url: URL) throws {
            var metadata = stat()
            guard url.path.withCString({ lstat($0, &metadata) }) == 0,
                  (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                throw BatchCutoutDiskIssue.unsafePath
            }
            device = UInt64(truncatingIfNeeded: metadata.st_dev)
            inode = UInt64(truncatingIfNeeded: metadata.st_ino)
        }
    }

    let root: URL
    let directory: URL
    let rootID: Identity
    let directoryID: Identity

    var isCurrent: Bool {
        (try? Identity(root)) == rootID && (try? Identity(directory)) == directoryID
    }

    func retire() {
        guard isCurrent else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

public struct BatchCutoutRenderFailure: Error, Sendable {
    public let reason: BatchCutoutJournal.Failure
    public init(_ reason: BatchCutoutJournal.Failure) { self.reason = reason }
}

/// One app-owned directory per batch. Only UUID-derived child names are used.
/// Store instances for a given batch must never be opened concurrently; the
/// host maintains one app-scoped controller, and opens a new store after a
/// former process/worker drains. One instance serializes async rendering.
/// Atomic directory rename + independently verified receipts tolerate process
/// interruption, not an unconditional fsync/power-loss durability guarantee.
public actor BatchCutoutDiskStore {
    public typealias Renderer = @Sendable (URL, URL, BatchCutoutInputReceipt, BatchCutoutOptions, Int64) async throws -> BatchCutoutResultReceipt
    public nonisolated let folder: URL
    private let verifier: BatchCutoutDiskVerifier
    private var journal: BatchCutoutJournal
    private var active: UUID?
    private weak var activeShareLease: BatchCutoutShareLease?
    private static let journalName = "journal.json"
    private static let receiptName = "receipt.json"
    private static let sourceName = "source.bin"
    private static let pngName = "result.png"
    private static let maximumReceiptBytes = 8192

    private init(folder: URL, journal: BatchCutoutJournal, verifier: BatchCutoutDiskVerifier) {
        self.folder = folder; self.journal = journal; self.verifier = verifier
    }

    public static func create(root: URL, count: Int, options: BatchCutoutOptions,
                              verifier: BatchCutoutDiskVerifier) throws -> BatchCutoutDiskStore {
        guard root.isFileURL, let journal = BatchCutoutJournal(count: count, options: options)
        else { throw BatchCutoutDiskIssue.invalidJournal }
        let fm = FileManager.default
        if try present(root) { try requireDirectory(root) }
        else { try fm.createDirectory(at: root, withIntermediateDirectories: true); try requireDirectory(root) }
        let folder = root.appendingPathComponent(journal.id.uuidString, isDirectory: true)
        let pending = root.appendingPathComponent(journal.id.uuidString + ".pending-create", isDirectory: true)
        try fm.createDirectory(at: pending, withIntermediateDirectories: false)
        var published = false
        defer { if !published { try? removeUncommittedCreate(pending) } }
        // The entire create directory is private until rename, so writing
        // its known journal directly avoids unrecognized atomic temp names
        // if the process is interrupted mid-write.
        let data = try encodeJournal(journal)
        let journalURL = pending.appendingPathComponent(journalName)
        try data.write(to: journalURL)
        guard BatchCutoutJournal.decodeBounded(try readBounded(journalURL, limit: BatchCutoutJournal.maximumJournalBytes)) == journal
        else { throw BatchCutoutDiskIssue.invalidJournal }
        try fm.moveItem(at: pending, to: folder)
        published = true
        return BatchCutoutDiskStore(folder: folder, journal: journal, verifier: verifier)
    }

    public static func open(root: URL, batchID: UUID, verifier: BatchCutoutDiskVerifier) async throws -> BatchCutoutDiskStore {
        try requireDirectory(root)
        let folder = root.appendingPathComponent(batchID.uuidString, isDirectory: true)
        try requireDirectory(folder)
        let data = try readBounded(folder.appendingPathComponent(journalName), limit: BatchCutoutJournal.maximumJournalBytes)
        guard let journal = BatchCutoutJournal.decodeBounded(data), journal.id == batchID else { throw BatchCutoutDiskIssue.invalidJournal }
        let store = BatchCutoutDiskStore(folder: folder, journal: journal, verifier: verifier)
        try await store.reconcile()
        return store
    }

    /// Discover the single app-owned batch after process restart. A create
    /// that committed the journal before the UI recorded its ID is still
    /// discoverable. Invalid or unexpected entries are not silently ignored.
    public static func discover(root: URL) throws -> [UUID] {
        guard root.isFileURL else { throw BatchCutoutDiskIssue.unsafePath }
        guard try present(root) else { return [] }
        try requireDirectory(root)
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        guard entries.count <= 8 else { throw BatchCutoutDiskIssue.quotaExceeded }
        var ids: [UUID] = []
        for folder in entries {
            let name = folder.lastPathComponent
            if name.hasSuffix(".pending-create"),
               UUID(uuidString: String(name.dropLast(".pending-create".count))) != nil {
                // Staging is impossible before the atomic batch rename. An
                // interrupted uncommitted create contains no provider data.
                try removeUncommittedCreate(folder)
                continue
            }
            guard let id = UUID(uuidString: name), name == id.uuidString else { throw BatchCutoutDiskIssue.unsafePath }
            try requireDirectory(folder)
            // Backward compatibility: the former creator could leave an
            // empty canonical UUID folder before journal creation.
            if try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).isEmpty {
                try FileManager.default.removeItem(at: folder)
                continue
            }
            let data = try readBounded(folder.appendingPathComponent(journalName), limit: BatchCutoutJournal.maximumJournalBytes)
            guard let saved = BatchCutoutJournal.decodeBounded(data), saved.id == id else {
                throw BatchCutoutDiskIssue.invalidJournal
            }
            ids.append(id)
        }
        return ids.sorted { $0.uuidString < $1.uuidString }
    }

    private static func removeUncommittedCreate(_ folder: URL) throws {
        guard try present(folder) else { return }
        let name = folder.lastPathComponent
        guard name.hasSuffix(".pending-create"),
              let id = UUID(uuidString: String(name.dropLast(".pending-create".count))),
              name == id.uuidString + ".pending-create" else { throw BatchCutoutDiskIssue.unsafePath }
        try requireDirectory(folder)
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        if !entries.isEmpty {
            guard entries.count == 1, entries[0].lastPathComponent == journalName else {
                throw BatchCutoutDiskIssue.invalidJournal
            }
            let size = try regularSizeAllowingEmpty(entries[0])
            guard size <= Int64(BatchCutoutJournal.maximumJournalBytes) else { throw BatchCutoutDiskIssue.invalidJournal }
            if size > 0, let journal = BatchCutoutJournal.decodeBounded(
                try readBounded(entries[0], limit: BatchCutoutJournal.maximumJournalBytes)) {
                guard journal.id == id, journal.items.allSatisfy({ $0.phase == .awaitingSource })
                else { throw BatchCutoutDiskIssue.invalidJournal }
            }
            // Partial known journal in uncommitted create contains no
            // source/result data and can safely be discarded.
        }
        try FileManager.default.removeItem(at: folder)
    }

    public func snapshot() -> BatchCutoutJournal { journal }

    /// The provider handle is transient. Record a terminal source failure
    /// only after checking whether staging actually published a valid pair.
    /// A valid rename-before-journal orphan wins over a later provider error.
    @discardableResult
    public func recordProviderFailure(_ itemID: UUID, reason: BatchCutoutJournal.Failure) throws -> BatchCutoutJournal.Phase {
        guard active == nil else { throw BatchCutoutDiskIssue.busy }
        try Task.checkCancellation()
        guard [.providerUnavailable, .unsupportedSource, .writeFailed].contains(reason),
              journal.items.first(where: { $0.id == itemID })?.phase == .awaitingSource else {
            throw BatchCutoutDiskIssue.invalidReceipt
        }
        let source = directory(itemID, input: true)
        var candidate = journal
        if let receipt = try checkedInput(at: source), receipt.batchID == journal.id,
           receipt.itemID == itemID, candidate.admitVerifiedInput(receipt) {
            try save(candidate)
            return .staged
        }
        guard candidate.fail(itemID, attempt: nil, reason: reason) else { throw BatchCutoutDiskIssue.invalidReceipt }
        try save(candidate)
        return .failed
    }

    /// Delete only an explicitly abandoned app-owned batch whose directory
    /// structure is recognized. Never delete an imported provider or share
    /// lease. Refuse unexpected entries or links rather than following them.
    public func discardOwnedBatch() throws {
        guard active == nil, activeShareLease == nil else { throw BatchCutoutDiskIssue.busy }
        guard folder.lastPathComponent == journal.id.uuidString else { throw BatchCutoutDiskIssue.unsafePath }
        try Self.requireDirectory(folder.deletingLastPathComponent())
        try Self.requireDirectory(folder)
        let known = Set(journal.items.map(\.id))
        for child in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            if child.lastPathComponent == Self.journalName {
                _ = try Self.fileSize(child)
                continue
            }
            if Self.isPendingJournal(child) {
                try Self.validatePendingJournal(child)
                continue
            }
            guard let owned = Self.ownedDirectory(child, known: known) else { throw BatchCutoutDiskIssue.unsafePath }
            try Self.requireDirectory(child)
            let payload = owned.input ? Self.sourceName : Self.pngName
            for file in try FileManager.default.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
                guard [payload, Self.receiptName].contains(file.lastPathComponent) else { throw BatchCutoutDiskIssue.unsafePath }
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false else { throw BatchCutoutDiskIssue.unsafePath }
            }
        }
        try FileManager.default.removeItem(at: folder)
    }

    private func directory(_ id: UUID, input: Bool) -> URL {
        folder.appendingPathComponent(id.uuidString + (input ? ".input" : ".result"), isDirectory: true)
    }
    private func pending(_ id: UUID, input: Bool) throws -> URL {
        let path = directory(id, input: input).appendingPathExtension("pending-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        return path
    }
    private func save(_ candidate: BatchCutoutJournal) throws {
        try Self.persist(candidate, in: folder)
        journal = candidate
    }

    /// Copy the provider file in bounded chunks. A provider mutation or a
    /// mismatched decoded source is refused before publishing the directory.
    public func stage(source: URL, receipt: BatchCutoutInputReceipt) throws {
        guard active == nil else { throw BatchCutoutDiskIssue.busy }
        try Task.checkCancellation()
        var candidate = journal
        guard journal.items.first(where: { $0.id == receipt.itemID })?.phase == .awaitingSource,
              candidate.admitVerifiedInput(receipt) else { throw BatchCutoutDiskIssue.invalidReceipt }
        let usage = try ownedByteUsage()
        guard receipt.file.bytes <= BatchCutoutJournal.maximumSourceBytes - usage.input else { throw BatchCutoutDiskIssue.quotaExceeded }
        let final = directory(receipt.itemID, input: true)
        guard try !Self.present(final) else { throw BatchCutoutDiskIssue.existingDirectory }
        let scratch = try pending(receipt.itemID, input: true)
        defer { try? Self.removeOwnedPending(scratch) }
        let copied = scratch.appendingPathComponent(Self.sourceName)
        try Self.copyBounded(source, to: copied, identity: receipt.file)
        try Self.writeReceipt(receipt, in: scratch)
        guard try checkedInput(at: scratch) == receipt else { throw BatchCutoutDiskIssue.invalidReceipt }
        _ = try ownedByteUsage() // includes the actual pending bytes and orphan directories
        try Task.checkCancellation()
        // Both receipt and payload become visible in one directory rename.
        try FileManager.default.moveItem(at: scratch, to: final)
        // If this write fails, leave the independently verified orphan intact.
        try save(candidate)
    }

    /// A completely exhausted batch output allowance cannot be improved by
    /// retrying a staged item. Record that terminal item failure only after
    /// verifying the actual owned output quota (including orphans).
    public func recordOutputLimit(_ itemID: UUID) throws {
        guard active == nil else { throw BatchCutoutDiskIssue.busy }
        try Task.checkCancellation()
        guard journal.items.first(where: { $0.id == itemID })?.phase == .staged,
              try ownedByteUsage().output >= BatchCutoutJournal.maximumOutputBytes else {
            throw BatchCutoutDiskIssue.invalidReceipt
        }
        var candidate = journal
        guard candidate.fail(itemID, attempt: nil, reason: .outputLimit) else { throw BatchCutoutDiskIssue.invalidReceipt }
        try save(candidate)
    }

    /// The caller can cancel its task. Until the renderer *returns*, active
    /// remains occupied, so no second item can enter across actor reentrancy.
    /// Cancellation before publication is retryable; after a valid atomic
    /// directory rename, the completed result wins and can be restored.
    @discardableResult
    public func render(_ itemID: UUID, using renderer: Renderer) async throws -> BatchCutoutVerifiedResult {
        guard active == nil else { throw BatchCutoutDiskIssue.busy }
        try Task.checkCancellation()
        let sourceDir = directory(itemID, input: true)
        guard let input = try checkedInput(at: sourceDir),
              journal.items.first(where: { $0.id == itemID })?.input == input else { throw BatchCutoutDiskIssue.invalidReceipt }
        let usage = try ownedByteUsage()
        let outputBudget = min(BatchCutoutJournal.maximumItemBytes, BatchCutoutJournal.maximumOutputBytes - usage.output)
        guard outputBudget > 0 else { throw BatchCutoutDiskIssue.quotaExceeded }
        let final = directory(itemID, input: false)
        guard try !Self.present(final) else { throw BatchCutoutDiskIssue.existingDirectory }
        var started = journal
        guard let attempt = started.begin(itemID) else { throw BatchCutoutDiskIssue.busy }
        let scratch = try pending(itemID, input: false)
        defer { try? Self.removeOwnedPending(scratch) }
        try save(started)
        active = attempt
        defer { active = nil }
        var published = false
        var rendererRefusedOutputBudget = false
        do {
            let receipt: BatchCutoutResultReceipt
            do {
                receipt = try await renderer(sourceDir.appendingPathComponent(Self.sourceName),
                                             scratch.appendingPathComponent(Self.pngName), input, journal.options, outputBudget)
            } catch BatchCutoutDiskIssue.quotaExceeded {
                // The bounded PNG sink can refuse a chunk even though the
                // starting budget was positive. Preserve the capacity reason,
                // without relabeling unrelated store or filesystem errors.
                rendererRefusedOutputBudget = true
                throw BatchCutoutDiskIssue.quotaExceeded
            }
            try Task.checkCancellation()
            guard active == attempt, receipt.input == input, receipt.file.bytes <= outputBudget,
                  try checkedInput(at: sourceDir) == input else { throw BatchCutoutDiskIssue.invalidReceipt }
            var candidate = journal
            guard candidate.commitVerifiedResult(receipt, attempt: attempt) else { throw BatchCutoutDiskIssue.invalidReceipt }
            try Self.writeReceipt(receipt, in: scratch)
            guard try checkedResult(at: scratch) == receipt else { throw BatchCutoutDiskIssue.invalidReceipt }
            _ = try ownedByteUsage()
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: scratch, to: final)
            published = true
            // No cancellation check between rename and journal commit. If the
            // process dies here, restore adopts the verified directory once.
            try save(candidate)
            return BatchCutoutVerifiedResult(receipt: receipt, url: final.appendingPathComponent(Self.pngName))
        } catch {
            if !published {
                var failed = journal
                let retryable = error is CancellationError || Task.isCancelled || Self.isAccessUnavailable(error)
                let ok: Bool
                if retryable { ok = failed.pause(itemID, attempt: attempt) }
                else {
                    let reason: BatchCutoutJournal.Failure = rendererRefusedOutputBudget ? .outputLimit :
                        (error as? BatchCutoutRenderFailure)?.reason ?? .writeFailed
                    ok = failed.fail(itemID, attempt: attempt, reason: reason)
                }
                if ok { try save(failed) }
            }
            throw error
        }
    }

    /// Restore only after the former worker is gone. Verified final pairs win
    /// after a rename-before-journal interruption. Invalid ready pairs are
    /// demoted, never exposed, and not silently deleted. Permission/data
    /// protection errors propagate and must be treated as temporarily paused.
    public func reconcile() throws {
        try reconcileLive(preservingAwaiting: [])
    }

    /// The running controller still owns selected provider handles. A
    /// missing not-yet-staged input is not a lost provider in that case.
    /// After process death open() always uses the empty set.
    public func reconcileLive(preservingAwaiting: Set<UUID>) throws {
        guard active == nil else { throw BatchCutoutDiskIssue.busy }
        try Self.requireDirectory(folder)
        let known = Set(journal.items.map(\.id))
        guard preservingAwaiting.isSubset(of: known) else { throw BatchCutoutDiskIssue.invalidReceipt }
        // A pending directory never represents a committed output. Clean only
        // generated names belonging to this batch, not arbitrary directories.
        for path in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            if Self.isPendingJournal(path) {
                try Self.validatePendingJournal(path)
                try FileManager.default.removeItem(at: path)
                continue
            }
            if let owned = Self.ownedDirectory(path, known: known), owned.pending {
                try Self.removeOwnedPending(path)
            }
        }
        var candidate = journal
        for item in journal.items {
            try Task.checkCancellation()
            if item.phase == .failed { continue }
            let sourceFolder = directory(item.id, input: true)
            let source = try checkedInput(at: sourceFolder)
            let validSource = source.map { $0.batchID == candidate.id && $0.itemID == item.id &&
                (item.input == nil || item.input == $0) } ?? false
            if !validSource {
                if item.phase == .awaitingSource, preservingAwaiting.contains(item.id),
                   try !Self.present(sourceFolder) { continue }
                if item.phase == .ready { _ = candidate.invalidateReady(item.id) }
                else { _ = candidate.fail(item.id, attempt: item.attempt, reason: .providerUnavailable) }
                continue
            }
            if item.phase == .awaitingSource, let source, !candidate.admitVerifiedInput(source) {
                _ = candidate.fail(item.id, attempt: nil, reason: .unsupportedSource)
                continue
            }
            let final = directory(item.id, input: false)
            if let receipt = try checkedResult(at: final), receipt.input == source,
               candidate.recoverVerifiedResult(receipt) { continue }
            if item.phase == .ready { _ = candidate.invalidateReady(item.id) }
            else if try Self.present(final) {
                // An invalid finalized directory is neither a verified result
                // nor a retryable scratch file. Keep it out of public results.
                let current = candidate.items.first(where: { $0.id == item.id })
                _ = candidate.fail(item.id, attempt: current?.attempt, reason: .corruptResult)
            }
        }
        candidate.resumeInterrupted()
        if candidate != journal { try save(candidate) }
    }

    /// Explicit export/share revalidation. A live provider handle can still
    /// exist for an awaiting item; do NOT run restoration (which treats lost
    /// provider handles as failed) just because the user views ready files.
    public func publicFiles() throws -> [UUID: URL] {
        guard active == nil else { throw BatchCutoutDiskIssue.busy }
        var candidate = journal
        var files: [UUID: URL] = [:]
        for item in journal.items where item.phase == .ready {
            try Task.checkCancellation()
            let input = try checkedInput(at: directory(item.id, input: true))
            let folder = directory(item.id, input: false)
            let result = try checkedResult(at: folder)
            if let input, let result, input == item.input, result == item.result, result.input == input {
                files[item.id] = folder.appendingPathComponent(Self.pngName)
            } else {
                _ = candidate.invalidateReady(item.id)
            }
        }
        if candidate != journal { try save(candidate) }
        return files
    }

    /// Revalidate only explicitly chosen ready results and stream them into
    /// one temporary lease with unique stable filenames. The result is all
    /// or nothing; an invalid, changed or failed item never leaks a partial
    /// share list. The host must keep one lease and block Clear until release.
    public func prepareShare(ids: [UUID], root: URL) throws -> BatchCutoutShareLease {
        guard active == nil, activeShareLease == nil else { throw BatchCutoutDiskIssue.busy }
        try Task.checkCancellation()
        let selected = Set(ids)
        let sharePath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let ownedPath = folder.standardizedFileURL.resolvingSymlinksInPath().path
        guard root.isFileURL, sharePath != ownedPath, !sharePath.hasPrefix(ownedPath + "/"),
              !ids.isEmpty, ids.count <= BatchCutoutJournal.maximumItems,
              selected.count == ids.count, selected.isSubset(of: Set(journal.readyIDs)) else {
            throw BatchCutoutDiskIssue.invalidReceipt
        }
        let fm = FileManager.default
        if try Self.present(root) { try Self.requireDirectory(root) }
        else { try fm.createDirectory(at: root, withIntermediateDirectories: true); try Self.requireDirectory(root) }
        // A recent prior-process share may still be read by a system
        // activity. Retain it and count its actual bytes toward one shared
        // temporary budget; the in-process weak lease still allows only one
        // active presentation. Never recycle a previous transfer's path.
        let rootID = try BatchCutoutShareDirectoryOwnership.Identity(root)
        let prior = try Self.shareDirectories(root: root)
        guard prior.count < 8 else { throw BatchCutoutDiskIssue.quotaExceeded }
        var previousBytes: Int64 = 0
        for entry in prior {
            guard entry.bytes <= BatchCutoutJournal.maximumOutputBytes - previousBytes else {
                throw BatchCutoutDiskIssue.quotaExceeded
            }
            previousBytes += entry.bytes
        }
        let directory = root.appendingPathComponent("share-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let ownership = BatchCutoutShareDirectoryOwnership(root: root, directory: directory,
            rootID: rootID, directoryID: try .init(directory))
        var published = false
        defer { if !published { ownership.retire() } }
        guard ownership.isCurrent else { throw BatchCutoutDiskIssue.unsafePath }
        var files: [URL] = []
        var bytes = previousBytes
        for (index, item) in journal.items.enumerated() where selected.contains(item.id) {
            try Task.checkCancellation()
            let sourceFolder = self.directory(item.id, input: true)
            let resultFolder = self.directory(item.id, input: false)
            guard let input = try checkedInput(at: sourceFolder),
                  let receipt = try checkedResult(at: resultFolder), input == item.input,
                  receipt == item.result, receipt.input == input else {
                var invalid = journal
                _ = invalid.invalidateReady(item.id)
                try save(invalid)
                throw BatchCutoutDiskIssue.invalidReceipt
            }
            guard receipt.file.bytes <= BatchCutoutJournal.maximumOutputBytes - bytes else {
                throw BatchCutoutDiskIssue.quotaExceeded
            }
            let prefix = journal.options.style == .sticker ? "Angel-Sticker" : "Angel-Cutout"
            let name = String(format: "%@-%02d-%@.png", prefix, index + 1, item.id.uuidString)
            let output = directory.appendingPathComponent(name)
            guard ownership.isCurrent else { throw BatchCutoutDiskIssue.unsafePath }
            try Self.copyBounded(resultFolder.appendingPathComponent(Self.pngName), to: output, identity: receipt.file)
            guard try verifier.result(output, receipt) else { throw BatchCutoutDiskIssue.invalidReceipt }
            guard ownership.isCurrent else { throw BatchCutoutDiskIssue.unsafePath }
            bytes += receipt.file.bytes
            files.append(output)
        }
        try Task.checkCancellation()
        guard files.count == selected.count else { throw BatchCutoutDiskIssue.invalidReceipt }
        guard ownership.isCurrent else { throw BatchCutoutDiskIssue.unsafePath }
        let lease = BatchCutoutShareLease(files: files, ownership: ownership)
        activeShareLease = lease
        published = true
        return lease
    }

    /// On process restart the system activity may still be reading a recent
    /// share even though the in-process lease no longer exists. Retain
    /// recent copies conservatively (24 hours), count them toward the
    /// temporary quota, and delete only recognized sufficiently old leases.
    public static func clearAbandonedShareLeases(root: URL, now: Date = Date()) throws {
        guard root.isFileURL else { throw BatchCutoutDiskIssue.unsafePath }
        guard try present(root) else { return }
        let entries = try shareDirectories(root: root)
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        for entry in entries {
            if let date = entry.date, date <= cutoff { try FileManager.default.removeItem(at: entry.directory) }
        }
    }

    private static func shareDirectories(root: URL) throws -> [(directory: URL, bytes: Int64, date: Date?)] {
        try requireDirectory(root)
        let fm = FileManager.default
        let directories = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        guard directories.count <= 8 else { throw BatchCutoutDiskIssue.quotaExceeded }
        // Validate every directory before cleanup or accounting. This root
        // is reserved exclusively for app-created leases.
        var entries: [(directory: URL, bytes: Int64, date: Date?)] = []
        for directory in directories {
            let name = directory.lastPathComponent
            guard name.hasPrefix("share-"), UUID(uuidString: String(name.dropFirst(6))) != nil else {
                throw BatchCutoutDiskIssue.unsafePath
            }
            try requireDirectory(directory)
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            guard files.count <= BatchCutoutJournal.maximumItems else { throw BatchCutoutDiskIssue.unsafePath }
            let folderDates = try directory.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            var latest = [folderDates.creationDate, folderDates.contentModificationDate].compactMap { $0 }.max()
            var bytes: Int64 = 0
            for file in files {
                let name = file.lastPathComponent
                let stem = file.deletingPathExtension().lastPathComponent
                let prefix = stem.hasPrefix("Angel-Cutout-") ? "Angel-Cutout-" : "Angel-Sticker-"
                guard file.pathExtension == "png", name.hasPrefix(prefix) else { throw BatchCutoutDiskIssue.unsafePath }
                let tail = String(stem.dropFirst(prefix.count))
                guard tail.count == 39, tail.dropFirst(2).first == "-",
                      let index = Int(tail.prefix(2)), (1...BatchCutoutJournal.maximumItems).contains(index),
                      UUID(uuidString: String(tail.dropFirst(3))) != nil else { throw BatchCutoutDiskIssue.unsafePath }
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                    .creationDateKey, .contentModificationDateKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize,
                      size >= 0, Int64(size) <= BatchCutoutJournal.maximumItemBytes,
                      Int64(size) <= BatchCutoutJournal.maximumOutputBytes - bytes else { throw BatchCutoutDiskIssue.unsafePath }
                bytes += Int64(size)
                latest = [latest, values.creationDate, values.contentModificationDate].compactMap { $0 }.max()
            }
            entries.append((directory, bytes, latest))
        }
        return entries
    }

    /// Count all physically named payloads, including verified or unverified
    /// orphan directories retained after interruption. Never rely solely on
    /// the journal byte counters to admit a new write. The renderer receives
    /// the remaining byte budget and must enforce it while encoding.
    private func ownedByteUsage() throws -> (input: Int64, output: Int64) {
        try Self.requireDirectory(folder)
        let known = Set(journal.items.map(\.id))
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard entries.count <= 2 * BatchCutoutJournal.maximumItems + 2 else { throw BatchCutoutDiskIssue.quotaExceeded }
        var input: Int64 = 0, output: Int64 = 0
        for dir in entries {
            if dir.lastPathComponent == Self.journalName {
                guard try Self.fileSize(dir) <= Int64(BatchCutoutJournal.maximumJournalBytes) else { throw BatchCutoutDiskIssue.invalidJournal }
                continue
            }
            if Self.isPendingJournal(dir) { try Self.validatePendingJournal(dir); continue }
            guard let owned = Self.ownedDirectory(dir, known: known) else { throw BatchCutoutDiskIssue.unsafePath }
            try Self.requireDirectory(dir)
            let isInput = owned.input
            for child in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                if child.lastPathComponent == Self.receiptName {
                    guard try Self.fileSize(child) <= Int64(Self.maximumReceiptBytes) else { throw BatchCutoutDiskIssue.invalidReceipt }
                } else {
                    guard child.lastPathComponent == (isInput ? Self.sourceName : Self.pngName) else { throw BatchCutoutDiskIssue.unsafePath }
                    let size = try Self.fileSize(child)
                    guard size <= BatchCutoutJournal.maximumItemBytes else { throw BatchCutoutDiskIssue.quotaExceeded }
                    if isInput {
                        guard size <= BatchCutoutJournal.maximumSourceBytes - input else { throw BatchCutoutDiskIssue.quotaExceeded }
                        input += size
                    } else {
                        guard size <= BatchCutoutJournal.maximumOutputBytes - output else { throw BatchCutoutDiskIssue.quotaExceeded }
                        output += size
                    }
                }
            }
        }
        return (input, output)
    }

    private func checkedInput(at folder: URL) throws -> BatchCutoutInputReceipt? {
        guard try Self.present(folder) else { return nil }
        do {
            let source = try Self.requirePair(folder, payload: Self.sourceName)
            let data = try Self.readBounded(folder.appendingPathComponent(Self.receiptName), limit: Self.maximumReceiptBytes)
            guard let receipt = try? JSONDecoder().decode(BatchCutoutInputReceipt.self, from: data), receipt.isValid,
                  try Self.fileSize(source) == receipt.file.bytes, try verifier.input(source, receipt) else { return nil }
            return receipt
        } catch is BatchCutoutDiskIssue { return nil }
    }
    private func checkedResult(at folder: URL) throws -> BatchCutoutResultReceipt? {
        guard try Self.present(folder) else { return nil }
        do {
            let png = try Self.requirePair(folder, payload: Self.pngName)
            let data = try Self.readBounded(folder.appendingPathComponent(Self.receiptName), limit: Self.maximumReceiptBytes)
            guard let receipt = try? JSONDecoder().decode(BatchCutoutResultReceipt.self, from: data), receipt.isValid,
                  try Self.fileSize(png) == receipt.file.bytes, try verifier.result(png, receipt) else { return nil }
            return receipt
        } catch is BatchCutoutDiskIssue { return nil }
    }

    private static func present(_ url: URL) throws -> Bool {
        // attributesOfItem observes even a symbolic link; only absence is
        // treated as missing. Access errors must not demote durable results.
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path); return true }
        catch let e as NSError {
            if e.domain == NSCocoaErrorDomain && (e.code == NSFileNoSuchFileError || e.code == NSFileReadNoSuchFileError) { return false }
            if e.domain == NSPOSIXErrorDomain && e.code == 2 { return false }
            throw e
        }
    }
    private static func isAccessUnavailable(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == NSCocoaErrorDomain && (e.code == NSFileReadNoPermissionError || e.code == NSFileWriteNoPermissionError)) ||
            (e.domain == NSPOSIXErrorDomain && (e.code == 1 || e.code == 13))
    }
    private static func requireDirectory(_ url: URL) throws {
        let v = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard url.isFileURL, v.isDirectory == true, v.isSymbolicLink == false else { throw BatchCutoutDiskIssue.unsafePath }
    }
    private static func regularSizeAllowingEmpty(_ url: URL) throws -> Int64 {
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, v.isRegularFile == true, v.isSymbolicLink == false, let size = v.fileSize, size >= 0
        else { throw BatchCutoutDiskIssue.unsafePath }
        return Int64(size)
    }

    /// Only exact, locally generated names confer ownership. UUID parsing by
    /// itself accepts spelling variants; split also normally omits empty parts.
    private static func ownedDirectory(_ url: URL, known: Set<UUID>) -> (input: Bool, pending: Bool)? {
        let name = url.lastPathComponent
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard (parts.count == 2 || parts.count == 3), let id = UUID(uuidString: String(parts[0])),
              known.contains(id), parts[1] == "input" || parts[1] == "result" else { return nil }
        let input = parts[1] == "input"
        let prefix = id.uuidString + (input ? ".input" : ".result")
        if parts.count == 2 { return name == prefix ? (input, false) : nil }
        guard parts[2].hasPrefix("pending-"),
              let attempt = UUID(uuidString: String(parts[2].dropFirst("pending-".count))),
              name == prefix + ".pending-" + attempt.uuidString else { return nil }
        return (input, true)
    }

    private static func isPendingJournal(_ url: URL) -> Bool {
        let name = url.lastPathComponent, prefix = "journal.pending-"
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return false }
        return name == prefix + id.uuidString
    }

    private static func validatePendingJournal(_ url: URL) throws {
        guard isPendingJournal(url), try regularSizeAllowingEmpty(url) <= Int64(BatchCutoutJournal.maximumJournalBytes)
        else { throw BatchCutoutDiskIssue.invalidJournal }
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, v.isRegularFile == true, v.isSymbolicLink == false, let size = v.fileSize,
              size > 0 else { throw BatchCutoutDiskIssue.unsafePath }
        return Int64(size)
    }
    private static func requirePair(_ folder: URL, payload: String) throws -> URL {
        try requireDirectory(folder)
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard Set(children.map(\.lastPathComponent)) == Set([payload, receiptName]), children.count == 2 else { throw BatchCutoutDiskIssue.missingPayload }
        let file = folder.appendingPathComponent(payload)
        _ = try fileSize(file); _ = try fileSize(folder.appendingPathComponent(receiptName))
        return file
    }
    private static func readBounded(_ url: URL, limit: Int) throws -> Data {
        let size = try fileSize(url)
        guard size <= Int64(limit) else { throw BatchCutoutDiskIssue.invalidReceipt }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: min(32768, limit - bytes.count + 1)), !chunk.isEmpty {
            guard chunk.count <= limit - bytes.count else { throw BatchCutoutDiskIssue.invalidReceipt }
            bytes.append(chunk)
        }
        guard Int64(bytes.count) == size else { throw BatchCutoutDiskIssue.invalidReceipt }
        return bytes
    }
    private static func copyBounded(_ input: URL, to output: URL, identity: BatchCutoutFileIdentity) throws {
        guard identity.isValid, try fileSize(input) == identity.bytes,
              FileManager.default.createFile(atPath: output.path, contents: nil) else { throw BatchCutoutDiskIssue.unsafePath }
        let from = try FileHandle(forReadingFrom: input), to = try FileHandle(forWritingTo: output)
        defer { try? from.close(); try? to.close() }
        var copied: Int64 = 0
        while let chunk = try from.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard Int64(chunk.count) <= identity.bytes - copied else { throw BatchCutoutDiskIssue.invalidReceipt }
            try to.write(contentsOf: chunk); copied += Int64(chunk.count)
        }
        guard copied == identity.bytes, try fileSize(input) == copied else { throw BatchCutoutDiskIssue.invalidReceipt }
    }
    private static func writeReceipt<T: Encodable>(_ value: T, in folder: URL) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= maximumReceiptBytes else { throw BatchCutoutDiskIssue.invalidReceipt }
        // The directory is already private pending state. A known receipt
        // name is recoverable even if a process stops during the write.
        try data.write(to: folder.appendingPathComponent(receiptName))
    }
    private static func encodeJournal(_ journal: BatchCutoutJournal) throws -> Data {
        guard journal.isValid else { throw BatchCutoutDiskIssue.invalidJournal }
        let data = try JSONEncoder().encode(journal)
        guard data.count <= BatchCutoutJournal.maximumJournalBytes else { throw BatchCutoutDiskIssue.invalidJournal }
        return data
    }

    private static func persist(_ journal: BatchCutoutJournal, in folder: URL) throws {
        try requireDirectory(folder)
        let data = try encodeJournal(journal)
        let path = folder.appendingPathComponent(journalName)
        if try present(path) { _ = try fileSize(path) }
        let pending = folder.appendingPathComponent("journal.pending-" + UUID().uuidString)
        guard try !present(pending) else { throw BatchCutoutDiskIssue.unsafePath }
        defer {
            if (try? validatePendingJournal(pending)) != nil { try? FileManager.default.removeItem(at: pending) }
        }
        try data.write(to: pending)
        guard BatchCutoutJournal.decodeBounded(try readBounded(pending, limit: BatchCutoutJournal.maximumJournalBytes)) == journal else {
            throw BatchCutoutDiskIssue.invalidJournal
        }
        // POSIX rename atomically replaces the old same-volume file; a
        // crash before it leaves the old journal and a known scratch name.
        // This is process-interruption recovery, not an fsync guarantee.
        let code = pending.path.withCString { from in path.path.withCString { to in rename(from, to) } }
        if code != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    private static func removeOwnedPending(_ folder: URL) throws {
        guard try present(folder) else { return }
        try requireDirectory(folder)
        for child in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard [sourceName, pngName, receiptName].contains(child.lastPathComponent) else { throw BatchCutoutDiskIssue.unsafePath }
            let v = try child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard v.isRegularFile == true, v.isSymbolicLink == false else { throw BatchCutoutDiskIssue.unsafePath }
        }
        try FileManager.default.removeItem(at: folder)
    }
}
