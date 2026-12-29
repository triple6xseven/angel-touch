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
