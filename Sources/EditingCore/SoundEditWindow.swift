// SPDX-License-Identifier: MIT
import Foundation

/// Frame coordinates over a fixed-size overview. The file may be many hours
/// long, so no frame-indexed view or array is created.
public struct SoundEditWindow: Equatable, Sendable {
    public enum Point: String, CaseIterable, Identifiable, Sendable {
        case start, end, fadeIn, fadeOut
        public var id: String { rawValue }

        public func position(_ settings: SoundEditSettings) -> Int64 {
            switch self {
            case .start: settings.selection.lowerBound
            case .end: settings.selection.upperBound
            case .fadeIn: settings.fadeIn
            case .fadeOut: settings.fadeOut
            }
        }

        public func limits(_ settings: SoundEditSettings, frames: Int64) -> ClosedRange<Int64>? {
            let span = settings.selection
            guard frames > 0, span.lowerBound >= 0, span.upperBound <= frames, !span.isEmpty
            else { return nil }
            switch self {
            case .start: return 0...(span.upperBound - 1)
            case .end: return (span.lowerBound + 1)...frames
            case .fadeIn, .fadeOut:
                let count = span.upperBound - span.lowerBound
                let output: Int64
                switch settings.mode {
                case .keep: output = count
                case .cut: output = frames - count
                case .mute: output = frames
                }
                let other = self == .fadeIn ? settings.fadeOut : settings.fadeIn
                guard other >= 0 else { return nil }
                return 0...max(0, output - other)
            }
        }

        public func setting(_ frame: Int64, in previous: SoundEditSettings, frames: Int64) -> SoundEditSettings? {
            guard let limits = limits(previous, frames: frames), limits.contains(frame) else { return nil }
            var value = previous
            switch self {
            case .start: value.selection = frame..<previous.selection.upperBound
            case .end: value.selection = previous.selection.lowerBound..<frame
            case .fadeIn: value.fadeIn = frame
            case .fadeOut: value.fadeOut = frame
            }
            return value
        }
    }

    public let frames: Int64
    public private(set) var zoom = 1
    public private(set) var visible: Range<Int64>

    public init(input: SoundConversionPlan) {
        frames = input.frames
        visible = 0..<input.frames
    }

    public var maximumZoom: Int { min(64, Int(frames)) }
    public var maxOffset: Int64 { frames - Int64(visible.count) }

    public mutating func setZoom(_ amount: Int, around anchor: Int64) {
        zoom = min(maximumZoom, max(1, amount))
        let width = (frames + Int64(zoom - 1)) / Int64(zoom)
        let center = max(0, min(frames, anchor))
        let start = min(frames - width, max(0, center - width / 2))
        visible = start..<(start + width)
    }

    public mutating func pan(to offset: Int64) {
        let start = min(maxOffset, max(0, offset))
        visible = start..<(start + Int64(visible.count))
    }

    public func fraction(_ position: Int64) -> Double {
        Double(max(visible.lowerBound, min(visible.upperBound, position)) - visible.lowerBound) / Double(visible.count)
    }

    public func frame(at fraction: Double) -> Int64? {
        guard fraction.isFinite else { return nil }
        return visible.lowerBound + Int64((Double(visible.count) * min(1, max(0, fraction))).rounded())
    }

    /// The left and right handles can coincide at low zoom. An exact tie
    /// prefers the active handle so both remain reachable via the controls.
    public func closest(to position: Int64, in selection: Range<Int64>, preferred: Point) -> Point {
        let first = min(frames, max(0, selection.lowerBound))
        let last = min(frames, max(0, selection.upperBound))
        let cursor = min(frames, max(0, position))
        let left = abs(cursor - first), right = abs(cursor - last)
        if left == right { return preferred == .end ? .end : .start }
        return left < right ? .start : .end
    }
}
