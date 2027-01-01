// SPDX-License-Identifier: MIT

/// Ordered results for one user-selected batch. Each completed entry is an
/// independent atomic copy; cancellation never rolls back a published item.
public struct SoundShelfBatch: Equatable, Sendable {
    public static let maximumCount = 50
    public enum Result: Equatable, Sendable { case added, duplicate, failed }
    public let total: Int
    public private(set) var results: [Result] = []
    public private(set) var failureReasons: [Int: SoundShelf.Issue] = [:]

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

    /// Only show a bounded, safe basename in the transient result details.
    /// A caller must supply lastPathComponent, never a full URL or path.
    public static func safeFailureName(_ basename: String) -> String? {
        guard !basename.contains("/"), !basename.contains("\\"), ![".", ".."].contains(basename) else { return nil }
        return try? SoundShelf.title(String(basename.prefix(SoundShelf.maximumTitleLength)))
    }

    /// Reject a stale or repeated completion rather than advancing twice.
    @discardableResult
    public mutating func record(_ result: Result, index: Int, reason: SoundShelf.Issue? = nil) -> Bool {
        guard index == completed, index < total, reason == nil || result == .failed,
              reason != .duplicate else { return false }
        results.append(result)
        if result == .failed { failureReasons[index] = reason ?? .unavailable }
        return true
    }
}
