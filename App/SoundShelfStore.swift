// SPDX-License-Identifier: MIT
import Foundation
import EditingCore

/// Only user-requested copies enter this store. The editor must import a
/// library URL through its normal copy path before inserting it in a project.
actor SoundShelfStore {
    static let shared = SoundShelfStore()
    private let root: URL?
    private var running = false

    private init() { root = nil }
    init(root: URL) { self.root = root }

    func list() async throws -> [SoundShelf.Item] {
        try await run { try $0.snapshot().items }
    }

    /// A temporary export retains its owner while the store validates the
    /// separate copy. User-picked files use the coordinated import alone.
    func add(_ url: URL, title: String? = nil, validating current: (@Sendable () -> Bool)? = nil)
        async throws -> SoundShelf.Item {
        try await run { try await $0.add(url, title: title, validating: current) }
    }

    /// Serialize the whole selection under one library lease. Each source is
    /// validated and committed independently; a cancellation stops admitting
    /// subsequent files and returns the truthful partial result.
    func addBatch(_ urls: [URL], progress: @escaping @MainActor @Sendable (SoundShelfBatch) -> Void = { _ in })
        async throws -> SoundShelfBatch {
        guard let initial = SoundShelfBatch(count: urls.count) else { throw SoundShelf.Issue.full }
        return try await run { storage in
            var batch = initial
            for (index, url) in urls.enumerated() {
                if Task.isCancelled { break }
                let result: SoundShelfBatch.Result
                var reason: SoundShelf.Issue?
                do {
                    _ = try await storage.add(url, title: nil, validating: nil)
                    result = .added
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled { break }
                    let issue = (error as? SoundShelf.Issue) ?? .unavailable
                    result = issue == .duplicate ? .duplicate : .failed
                    if result == .failed { reason = issue }
                }
                // A successfully returned atomic commit counts even if the
                // cancellation arrived immediately after its rename.
                guard batch.record(result, index: index, reason: reason) else { throw SoundShelf.Issue.corrupt }
                await progress(batch)
            }
            return batch
        }
    }

    func update(_ item: SoundShelf.Item, title: String, tags: [String],
                favorite: Bool) async throws -> SoundShelf.Item {
        try await run { try $0.update(item, title: title, tags: tags, favorite: favorite) }
    }

    func remove(_ item: SoundShelf.Item) async throws {
        try await run { try $0.remove(item) }
    }

    /// The converter pins and hashes the source before opening its own
    /// decoder. Validate the shelf revision without a duplicate full read.
    func conversionSource(_ item: SoundShelf.Item) async throws -> URL {
        try await run { try $0.conversionSource(item) }
    }

    func url(for item: SoundShelf.Item) async throws -> URL {
        try await run { try $0.verifiedURL(item) }
    }

    /// All selected files are verified under one lease before project import.
    /// Keep that lease until the independent project copies and one save finish.
    func insertTimelineBatch(_ admission: SoundTimelineAdmission,
                             insert: @escaping @MainActor @Sendable ([URL]) async throws -> Void) async throws {
        try await run { storage in
            defer { withExtendedLifetime(storage) {} }
            try admission.validate(available: storage.snapshot().items)
            var urls: [URL] = []
            for item in admission.items {
                try Task.checkCancellation()
                urls.append(try storage.verifiedURL(item))
            }
            try Task.checkCancellation()
            try await insert(urls)
        }
    }

    /// Keep the library lease across the synchronous main-actor preference
    /// commit, so another window cannot delete a requested sound in the gap.
    func commitPlaylistAddition(_ commit: @escaping @MainActor @Sendable (Set<UUID>) throws -> Data) async throws -> Data {
        try await run { storage in
            defer { withExtendedLifetime(storage) {} }
            let available = Set(try storage.snapshot().items.map(\.id))
            try Task.checkCancellation()
            return try await commit(available)
        }
    }

    private func run<Value: Sendable>(_ operation: @escaping @Sendable (SoundShelfStorage) async throws -> Value)
        async throws -> Value {
        try Task.checkCancellation()
        guard !running else { throw SoundShelf.Issue.busy }
        running = true
        defer { running = false }
        let custom = root
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let folder: URL
            if let custom {
                folder = custom
            } else {
                let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true)
                folder = support.appendingPathComponent("Angel-Sounds-v1", isDirectory: true)
            }
            return try await operation(SoundShelfStorage(root: folder))
        }
        let result = await withTaskCancellationHandler(operation: {
            await work.result
        }, onCancel: { work.cancel() })
        // A completed atomic rename wins an overlapping cancellation. Never
        // encourage the caller to repeat a mutation that already committed.
        switch result {
        case .success(let value): return value
        case .failure(let error):
            try Task.checkCancellation()
            if error is CancellationError { throw CancellationError() }
            throw (error as? SoundShelf.Issue) ?? SoundShelf.Issue.unavailable
        }
    }
}
