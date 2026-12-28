// SPDX-License-Identifier: MIT
import Foundation

/// Cancellation handlers run before their actor cleanup message. Mark
/// cancellation synchronously so a racing native result cannot be cached
/// solely for a caller that has already cancelled.
private final class MaskWaiterCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return marked
    }
    func mark() {
        lock.lock(); defer { lock.unlock() }
        marked = true
    }
}

/// One admitted foreground inference per source. Waiter cancellation is
/// independent: cancel Vision only when no caller needs the result, or when
/// the source is retired. A late completion cannot populate a retired cache.
/// Native cancellation can be cooperative: an abandoned worker might finish
/// after a fresh attempt starts, but cannot publish into that attempt.
actor MaskInference<Value: Sendable> {
    private struct Waiter {
        let continuation: CheckedContinuation<Value, Error>
        let cancellation: MaskWaiterCancellation
    }
    private var cached: Value?
    private var flight: (id: UUID, task: Task<Void, Never>)?
    private var waiters: [UUID: Waiter] = [:]
    private var retired = false

    func value(start: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard !retired else { throw CancellationError() }
        if let cached { return cached }
        let waiter = UUID()
        let cancellation = MaskWaiterCancellation()
        let result = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                guard !Task.isCancelled, !cancellation.isCancelled, !retired else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let cached {
                    continuation.resume(returning: cached)
                    return
                }
                // A new waiter can arrive before an earlier cancellation
                // message. Never adopt an already-unneeded flight.
                for id in waiters.filter({ $0.value.cancellation.isCancelled }).keys {
                    cancel(waiter: id)
                }
                waiters[waiter] = Waiter(continuation: continuation, cancellation: cancellation)
                if flight == nil {
                    let id = UUID()
                    let task = Task { [weak self] in
                        let outcome: Result<Value, Error>
                        do { outcome = .success(try await start()) }
                        catch { outcome = .failure(error) }
                        await self?.complete(id: id, outcome: outcome)
                    }
                    flight = (id, task)
                }
            }
        }, onCancel: {
            cancellation.mark()
            Task { await self.cancel(waiter: waiter) }
        })
        try Task.checkCancellation()
        return result
    }

    private func cancel(waiter: UUID) {
        guard let removed = waiters.removeValue(forKey: waiter) else { return }
        removed.continuation.resume(throwing: CancellationError())
        if waiters.isEmpty {
            flight?.task.cancel()
            flight = nil
        }
    }

    private func complete(id: UUID, outcome: Result<Value, Error>) {
        guard !retired, flight?.id == id else { return }
        flight = nil
        let current = waiters
        waiters.removeAll()
        var delivered = false
        for waiter in current.values {
            if waiter.cancellation.isCancelled {
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                delivered = true
                waiter.continuation.resume(with: outcome)
            }
        }
        if delivered, case let .success(value) = outcome { cached = value }
    }

    func retire() {
        retired = true
        cached = nil
        flight?.task.cancel()
        flight = nil
        let current = waiters
        waiters.removeAll()
        for waiter in current.values { waiter.continuation.resume(throwing: CancellationError()) }
    }
}

#if DEBUG
extension MaskInference {
    fileprivate var pendingCount: Int { waiters.count }
}

extension MaskInference where Value == Int {
    /// Deterministically order the result before the queued actor cleanup,
    /// but after the synchronous cancellation mark. This is the race the
    /// old asynchronous-only onCancel bookkeeping could miss.
    fileprivate func qualifyMarkedCompletion() async throws {
        let id = UUID(), waiter = UUID(), marker = MaskWaiterCancellation()
        do {
            let _: Int = try await withCheckedThrowingContinuation { continuation in
                waiters[waiter] = Waiter(continuation: continuation, cancellation: marker)
                flight = (id, Task {})
                marker.mark()
                complete(id: id, outcome: .success(123))
            }
            throw StudioIssue.mask
        } catch is CancellationError {}
        guard cached == nil, waiters.isEmpty, flight == nil else { throw StudioIssue.mask }
    }
}

private actor SuspendedMaskInference {
    private(set) var starts = 0
    private(set) var cancelledCompletions = 0
    private var pending: [CheckedContinuation<Int, Never>] = []

    func start() async -> Int {
        starts += 1
        let value = await withCheckedContinuation { pending.append($0) }
        if Task.isCancelled { cancelledCompletions += 1 }
        return value
    }

    /// Deliberately ignores task cancellation, as a slow native completion
    /// could, so retirement and generation checks must reject its result.
    func release(_ value: Int) {
        let current = pending
        pending.removeAll()
        for continuation in current { continuation.resume(returning: value) }
    }
}

/// The former check-await-check cache used in StudioLab.select. Suspending
/// the constructor lets a second reentrant caller pass the first check.
private actor PreviousMaskInference {
    private var cached: Int?
    func value(_ fake: SuspendedMaskInference) async -> Int {
        if cached == nil {
            let detected = await fake.start()
            if cached == nil { cached = detected }
        }
        return cached ?? -1
    }
}

enum MaskInferenceQualification {
    private static func waitFor(_ ready: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw StudioIssue.mask
    }

    static func run() async throws -> String {
        try await MaskInference<Int>().qualifyMarkedCompletion()
        let previous = PreviousMaskInference(), baseline = SuspendedMaskInference()
        let baselineA = Task { await previous.value(baseline) }
        try await waitFor { await baseline.starts == 1 }
        let baselineB = Task { await previous.value(baseline) }
        try await waitFor { await baseline.starts == 2 }
        await baseline.release(7)
        guard await baselineA.value == 7, await baselineB.value == 7 else { throw StudioIssue.mask }

        let gate = MaskInference<Int>(), fake = SuspendedMaskInference()
        let first = Task { try await gate.value { await fake.start() } }
        try await waitFor { await fake.starts == 1 }
        let second = Task { try await gate.value { await fake.start() } }
        try await waitFor { await gate.pendingCount == 2 }
        guard await fake.starts == 1 else { throw StudioIssue.mask }
        first.cancel()
        do { _ = try await first.value; throw StudioIssue.mask }
        catch is CancellationError {}
        guard await gate.pendingCount == 1 else { throw StudioIssue.mask }
        await fake.release(7)
        guard try await second.value == 7,
              try await gate.value(start: { await fake.start() }) == 7,
              await fake.starts == 1 else { throw StudioIssue.mask }

        let obsolete = MaskInference<Int>(), slow = SuspendedMaskInference()
        let old = Task { try await obsolete.value { await slow.start() } }
        try await waitFor { await slow.starts == 1 }
        await obsolete.retire()
        do { _ = try await old.value; throw StudioIssue.mask }
        catch is CancellationError {}
        await slow.release(99)
        try await waitFor { await slow.cancelledCompletions == 1 }
        do { _ = try await obsolete.value { 99 }; throw StudioIssue.mask }
        catch is CancellationError {}

        // A sole cancelled caller must stop retaining the flight and allow
        // a new caller to start, rather than caching the cancelled result.
        let retry = MaskInference<Int>(), cancelled = SuspendedMaskInference()
        let only = Task { try await retry.value { await cancelled.start() } }
        try await waitFor { await cancelled.starts == 1 }
        only.cancel()
        do { _ = try await only.value; throw StudioIssue.mask }
        catch is CancellationError {}
        guard await retry.pendingCount == 0 else { throw StudioIssue.mask }
        await cancelled.release(100)
        try await waitFor { await cancelled.cancelledCompletions == 1 }
        guard try await retry.value(start: { 8 }) == 8 else { throw StudioIssue.mask }
        return "MASK_INFERENCE_V1: two suspended starts before, one after for two waiters, independent cancellation, mark/completion race, cache reuse, retired source and cancelled-flight retry."
    }
}
#endif
