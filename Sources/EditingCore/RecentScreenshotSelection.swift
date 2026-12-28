import Foundation

/// A temporary, deliberate picker selection, not a Photos query or persisted
/// library record. Keep the provider's newest-first order and at most six.
public struct RecentScreenshotSelection: Equatable, Sendable {
    public static let capacity=6
    public let candidates:[String]
    private var selected:Set<String>

    public init(_ newestFirst:[String]) {
        var seen=Set<String>(), ids:[String]=[]
        for id in newestFirst where !id.isEmpty && id.utf8.count<=1024 {
            guard ids.count<Self.capacity else { break }
            if seen.insert(id).inserted { ids.append(id) }
        }
        candidates=ids
        selected=Set(ids.prefix(1))
    }

    public var orderedIDs:[String] { candidates.filter { selected.contains($0) } }
    public func contains(_ id:String)->Bool { selected.contains(id) }

    public mutating func toggle(_ id:String) {
        guard candidates.contains(id) else { return }
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }
    public mutating func selectLatest() { selected=Set(candidates.prefix(1)) }
    public mutating func includeAll() { selected=Set(candidates) }
    public mutating func clear() { selected=[] }
}
