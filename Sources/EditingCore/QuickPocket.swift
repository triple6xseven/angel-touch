import Foundation

/// A workspace preference, not part of the project's media or undo history.
/// Values are stable IDs, independent of display language and tool labels.
public enum QuickTool: String, CaseIterable, Hashable, Sendable {
    case trimDuration, split, duplicate, smartCrop, framing, colorGrade, photoStudio
    case audioMix, beats, highlights, gameEvents, privacyMask, videoEffects, subjectCutout
}

public struct QuickPocket: Equatable, Sendable {
    public static let capacity = 8
    public static let defaults: [QuickTool] = [.trimDuration, .split, .smartCrop, .framing, .colorGrade, .audioMix]
    public private(set) var tools: [QuickTool]
    public init(stored: String?) {
        guard let stored else { tools = Self.defaults; return }
        var seen = Set<QuickTool>()
        tools = stored.split(separator: ",").compactMap { QuickTool(rawValue: String($0)) }
            .filter { seen.insert($0).inserted }.prefix(Self.capacity).map { $0 }
    }
    public var stored: String { tools.map(\.rawValue).joined(separator: ",") }
    public mutating func toggle(_ tool: QuickTool) {
        if let index = tools.firstIndex(of: tool) { tools.remove(at: index) }
        else if tools.count < Self.capacity { tools.append(tool) }
    }
    /// Reorder a pinned tool to the target's original position. Hidden or
    /// temporarily unavailable tools remain pinned; only this preference changes.
    public mutating func move(_ tool: QuickTool, to target: QuickTool) {
        guard tool != target, let from = tools.firstIndex(of: tool),
              let destination = tools.firstIndex(of: target) else { return }
        tools.remove(at: from)
        tools.insert(tool, at: destination)
    }
    public mutating func move(_ tool: QuickTool, by offset: Int) {
        guard let current = tools.firstIndex(of: tool), offset == -1 || offset == 1,
              tools.indices.contains(current + offset) else { return }
        tools.swapAt(current, current + offset)
    }
}
