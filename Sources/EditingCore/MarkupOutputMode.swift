import Foundation

/// Preference only. The Photos transaction still requires a separate explicit
/// confirmation, current asset identity and verified rendered content.
public enum MarkupOutputMode: String, CaseIterable, Sendable {
    case copies, editOriginal
    public static let storageKey = "angel.fastMarkup.outputMode.v1"
    public static func read(_ value: String?) -> Self { value.flatMap(Self.init(rawValue:)) ?? .copies }
}


/// The batch action is derived from the exact recipes being saved, not the
/// photo currently open in the review rail. Mixed cutout batches explicitly
/// create copies: no original is silently changed.
public enum QuickPhotoReviewStatus: Sendable, Equatable {
    case untouched, pending, saved

    public static func read(document: MarkupDocument, saved: MarkupDocument?, editedOriginal: Bool) -> Self {
        if editedOriginal { return .saved }
        guard document.hasEdits else { return .untouched }
        return saved?.sameOutput(as: document) == true ? .saved : .pending
    }
}

public extension MarkupOutputMode {
    static func batch(for preference: Self, allowsOriginals: Bool, documents: [MarkupDocument]) -> Self {
        guard preference == .editOriginal, allowsOriginals, !documents.isEmpty,
              documents.allSatisfy({ $0.cutout == nil }) else { return .copies }
        return .editOriginal
    }
}

/// Snapshot-based copy publication. The owner captures source handles and
/// these value recipes synchronously at the Save gesture. Only one in-flight
/// item can be acknowledged; a stop request drains that Photos transaction
/// instead of cancelling an uncertain commit or admitting another item.
public struct QuickPhotoCopyBatch: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public let index: Int
        public let document: MarkupDocument
        public init(index: Int, document: MarkupDocument) {
            self.index=index;self.document=document
        }
    }

    public let items: [Item]
    public private(set) var completed=0
    public private(set) var inFlight: Item?
    public private(set) var stopRequested=false
    public private(set) var failed=false

    public init?(items: [Item]) {
        guard (1...10).contains(items.count),items.allSatisfy({ (0..<10).contains($0.index) && $0.document.hasEdits }),
              Set(items.map(\.index)).count==items.count else {return nil}
        self.items=items
    }

    public var total: Int { items.count }
    public var canStartNext: Bool { !stopRequested && !failed && inFlight==nil && completed<total }

    public mutating func beginNext() -> Item? {
        guard canStartNext else {return nil}
        let item=items[completed]
        inFlight=item
        return item
    }

    public mutating func requestStop() {stopRequested=true}

    /// Must be called after a successful publication receipt, even when
    /// the user requested stop while the current item was being committed.
    public mutating func accepted(index: Int) -> Item? {
        guard let item=inFlight,item.index==index else {return nil}
        completed+=1;inFlight=nil
        return item
    }

    public mutating func fail(index: Int) {
        guard inFlight?.index==index else {return}
        inFlight=nil;failed=true
    }
}
