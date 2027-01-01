// SPDX-License-Identifier: MIT

/// Per-listen state in the original file's seconds. This does not trim media
/// or write project time, so moving a marker never quantizes the source.
public struct SoundAudition: Equatable, Sendable {
    public let duration: Double
    public private(set) var pointA: Double?
    public private(set) var region: Range<Double>?
    public private(set) var isRepeating = false

    public init?(duration: Double) {
        guard duration.isFinite, duration > 0 else { return nil }
        self.duration = duration
    }

    public var repeatsWholeSound: Bool { isRepeating && region == nil }
    public var repeatedRegion: Range<Double>? { isRepeating ? region : nil }

    public mutating func toggleRepeat() { isRepeating.toggle() }

    public mutating func clear() {
        pointA = nil
        region = nil
        isRepeating = false
    }

    /// Recording a new A always starts a fresh interval. Reject accidentally
    /// tiny regions rather than spinning the playback cursor near the end.
    public mutating func markA(at time: Double) -> Bool {
        guard time.isFinite, time >= 0, time < duration, time + 0.1 <= duration else { return false }
        clear()
        pointA = time
        return true
    }

    public mutating func markB(at time: Double) -> Bool {
        guard let start = pointA, time.isFinite, time > start,
              time >= start + 0.1, time <= duration else { return false }
        region = start..<time
        isRepeating = true
        return true
    }

    /// An explicit outside seek leaves both marks available for later use.
    public mutating func seek(to time: Double) -> Double? {
        guard time.isFinite else { return nil }
        let target = min(duration, max(0, time))
        if let region = repeatedRegion, !region.contains(target) {
            isRepeating = false
        }
        return target
    }

    public func startPosition(from time: Double) -> Double {
        let span = repeatedRegion ?? (0..<duration)
        return span.contains(time) ? time : span.lowerBound
    }
}
