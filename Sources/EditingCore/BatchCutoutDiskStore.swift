// SPDX-License-Identifier: MIT
import Foundation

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
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try persist(journal, in: folder)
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

    public func snapshot() -> BatchCutoutJournal { journal }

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
        do {
            let receipt = try await renderer(sourceDir.appendingPathComponent(Self.sourceName),
                                             scratch.appendingPathComponent(Self.pngName), input, journal.options, outputBudget)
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
                else { ok = failed.fail(itemID, attempt: attempt, reason: (error as? BatchCutoutRenderFailure)?.reason ?? .writeFailed) }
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
        guard active == nil else { throw BatchCutoutDiskIssue.busy }
        try Self.requireDirectory(folder)
        let known = Set(journal.items.map(\.id))
        // A pending directory never represents a committed output. Clean only
        // generated names belonging to this batch, not arbitrary directories.
        for path in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let parts = path.lastPathComponent.split(separator: ".")
            if parts.count == 3, let id = UUID(uuidString: String(parts[0])), known.contains(id),
               ["input", "result"].contains(String(parts[1])), parts[2].hasPrefix("pending-"),
               UUID(uuidString: String(parts[2].dropFirst("pending-".count))) != nil {
                try Self.removeOwnedPending(path)
            }
        }
        var candidate = journal
        for item in journal.items {
            if item.phase == .failed { continue }
            let source = try checkedInput(at: directory(item.id, input: true))
            let validSource = source.map { $0.batchID == candidate.id && $0.itemID == item.id &&
                (item.input == nil || item.input == $0) } ?? false
            if !validSource {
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
            let parts = dir.lastPathComponent.split(separator: ".")
            guard (parts.count == 2 || parts.count == 3), let id = UUID(uuidString: String(parts[0])), known.contains(id),
                  parts[1] == "input" || parts[1] == "result" else { throw BatchCutoutDiskIssue.unsafePath }
            if parts.count == 3 {
                guard parts[2].hasPrefix("pending-"), UUID(uuidString: String(parts[2].dropFirst("pending-".count))) != nil
                else { throw BatchCutoutDiskIssue.unsafePath }
            }
            try Self.requireDirectory(dir)
            let isInput = parts[1] == "input"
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
        try data.write(to: folder.appendingPathComponent(receiptName), options: .atomic)
    }
    private static func persist(_ journal: BatchCutoutJournal, in folder: URL) throws {
        guard journal.isValid else { throw BatchCutoutDiskIssue.invalidJournal }
        try requireDirectory(folder)
        let data = try JSONEncoder().encode(journal)
        guard data.count <= BatchCutoutJournal.maximumJournalBytes else { throw BatchCutoutDiskIssue.invalidJournal }
        let path = folder.appendingPathComponent(journalName)
        if try present(path) { _ = try fileSize(path) }
        try data.write(to: path, options: .atomic)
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
