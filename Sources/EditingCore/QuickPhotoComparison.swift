// SPDX-License-Identifier: MIT
import Foundation

/// A temporary read-only view of the current immutable input. The source
/// generation prevents a delayed toggle from showing a previous photo after
/// navigation or a retry. The editable recipe and viewport stay independent.
public struct QuickPhotoComparison: Equatable, Sendable {
    private var originalSource: UUID?
    public init() {}

    public func isShowingOriginal(for source: UUID) -> Bool {
        originalSource == source
    }

    @discardableResult
    public mutating func toggle(source: UUID, hasEdits: Bool) -> Bool {
        if isShowingOriginal(for: source) {
            originalSource = nil
        } else if hasEdits {
            originalSource = source
        } else {
            originalSource = nil
        }
        return isShowingOriginal(for: source)
    }

    public mutating func end() { originalSource = nil }

    /// The original never inherits crop, ink, rotation or a selected matte.
    /// This recipe is exclusively for display, not for Save.
    public func originalRecipe(for source: UUID) -> MarkupDocument? {
        isShowingOriginal(for: source) ? MarkupDocument() : nil
    }
}
