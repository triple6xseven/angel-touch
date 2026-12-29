// SPDX-License-Identifier: MIT
import Foundation

/// A bounded source-relative envelope. Position is an integer per mille so
/// ordering and identity are independent of floating-point rounding.
public struct EffectKeyframeCurve: Codable, Equatable, Sendable {
    public struct Keyframe: Codable, Equatable, Sendable {
        public let position: Int
        public let value: Int
        public init(position: Int, value: Int) { self.position = position; self.value = value }
    }

    public static let maximumCount = 16
    public static let extent = 1000
    public let points: [Keyframe]

    public init?(points: [Keyframe]) {
        guard (2...Self.maximumCount).contains(points.count),
              points.first?.position == 0, points.last?.position == Self.extent,
              points.allSatisfy({ (0...Self.extent).contains($0.position) && (0...100).contains($0.value) }),
              zip(points, points.dropFirst()).allSatisfy({ $0.0.position < $0.1.position })
        else { return nil }
        self.points = points
    }

    /// Converts the former five-point envelope without changing its shape.
    public static func fixed(_ values: [Int]) -> Self? {
        guard values.count == 5 else { return nil }
        return Self(points: values.enumerated().map { Keyframe(position: $0.offset * 250, value: $0.element) })
    }

    public func replacing(at index: Int, position: Int, value: Int) -> Self? {
        guard points.indices.contains(index) else { return nil }
        var copy = points
        copy[index] = Keyframe(position: position, value: value)
        return Self(points: copy)
    }

    public func inserting(position: Int) -> Self? {
        guard points.count < Self.maximumCount, position > 0, position < Self.extent,
              let index = points.firstIndex(where: { $0.position >= position }),
              points[index].position != position else { return nil }
        let value = Int((multiplier(progress: Double(position) / Double(Self.extent)) * 100).rounded())
        var copy = points
        copy.insert(Keyframe(position: position, value: value), at: index)
        return Self(points: copy)
    }

    public func removing(at index: Int) -> Self? {
        guard index > 0, index < points.count - 1 else { return nil }
        var copy = points
        copy.remove(at: index)
        return Self(points: copy)
    }

    /// Smoothstep is monotone and has zero slope at keyframes. This bounded
    /// binary search allocates nothing and shares the same evaluator with UI.
    public func multiplier(progress: Double) -> Double {
        guard progress.isFinite, (0...1).contains(progress) else { return 0 }
        let x = progress * Double(Self.extent)
        var lo = 0, hi = points.count - 1
        while hi - lo > 1 {
            let mid = lo + (hi - lo) / 2
            if Double(points[mid].position) <= x { lo = mid } else { hi = mid }
        }
        let a = points[lo], b = points[hi]
        let t = (x - Double(a.position)) / Double(b.position - a.position)
        let eased = t * t * (3 - 2 * t)
        return (Double(a.value) + Double(b.value - a.value) * eased) / 100
    }

    private enum CodingKeys: String, CodingKey { case points }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Self(points: try c.decode([Keyframe].self, forKey: .points)) else {
            throw DecodingError.dataCorruptedError(forKey: .points, in: c, debugDescription: "Invalid effect keyframes")
        }
        self = value
    }
}
