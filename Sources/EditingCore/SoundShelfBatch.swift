// SPDX-License-Identifier: MIT

/// Ordered results for one user-selected batch. Each completed entry is an
/// independent atomic copy; cancellation never rolls back a published item.
public struct SoundShelfBatch: Equatable, Sendable {
    public static let maximumCount = 50
    public enum Result: Equatable, Sendable { case added, duplicate, failed }
    public let total: Int
    public private(set) var results: [Result] = []

    public init?(count: Int) {
        guard (1...Self.maximumCount).contains(count) else { return nil }
        total = count
        results.reserveCapacity(count)
    }

    public var completed: Int { results.count }
    public var remaining: Int { total - completed }
    public var added: Int { results.filter { $0 == .added }.count }
    public var duplicates: Int { results.filter { $0 == .duplicate }.count }
    public var failures: Int { results.filter { $0 == .failed }.count }

    /// Reject a stale or repeated completion rather than advancing twice.
    @discardableResult
    public mutating func record(_ result: Result, index: Int) -> Bool {
        guard index == completed, index < total else { return false }
        results.append(result)
        return true
    }
}
