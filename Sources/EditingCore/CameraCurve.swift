// SPDX-License-Identifier: MIT
import Foundation

/// Source-relative camera path. All persisted values are bounded integers:
/// percent zoom and normalized pan in thousandths of the fitted picture.
/// Pan stays inside the overscan rectangle for every interpolated pose.
public struct CameraCurve: Codable, Equatable, Sendable {
    public struct Keyframe: Codable, Equatable, Sendable {
        public let position, zoom, x, y: Int
        public init(position: Int, zoom: Int, x: Int, y: Int) {
            self.position = position; self.zoom = zoom; self.x = x; self.y = y
        }
        public var pose: MotionPath.Pose {
            .init(zoom: Double(zoom)/100, x: Double(x)/1000, y: Double(y)/1000)
        }
    }

    public static let maximumCount = 16
    public let points: [Keyframe]

    public init?(points: [Keyframe]) {
        guard (2...Self.maximumCount).contains(points.count),
              points.first?.position == 0, points.last?.position == 1000,
              points.allSatisfy({ key in
                  guard (0...1000).contains(key.position), (100...250).contains(key.zoom) else { return false }
                  let range = Self.panLimit(zoom: key.zoom)
                  return (-range...range).contains(key.x) && (-range...range).contains(key.y)
              }),
              zip(points, points.dropFirst()).allSatisfy({ $0.0.position < $0.1.position })
        else { return nil }
        self.points = points
    }

    public static var neutral: Self {
        Self(points: [.init(position: 0, zoom: 100, x: 0, y: 0),
                      .init(position: 1000, zoom: 100, x: 0, y: 0)])!
    }

    public static func panLimit(zoom: Int) -> Int { (min(250, max(100, zoom)) - 100) * 5 }

    /// Overflow-safe integer projection, exact at both endpoints.
    static func tick(for position: Int, length: Int64) -> Int64 {
        let p = Int64(position)
        return (length / 1000) * p + (length % 1000) * p / 1000
    }

    public func replacing(at i: Int, position: Int, zoom: Int, x: Int, y: Int) -> Self? {
        guard points.indices.contains(i), (100...250).contains(zoom) else { return nil }
        let limit = Self.panLimit(zoom: zoom)
        var copy = points
        copy[i] = Keyframe(position: position, zoom: zoom,
                           x: max(-limit, min(limit, x)), y: max(-limit, min(limit, y)))
        return Self(points: copy)
    }

    public func removing(at i: Int) -> Self? {
        guard i > 0, i < points.count-1 else { return nil }
        var copy = points
        copy.remove(at: i)
        return Self(points: copy)
    }

    public func inserting(position: Int) -> Self? {
        guard points.count < Self.maximumCount, position > 0, position < 1000,
              let i = points.firstIndex(where: { $0.position >= position }),
              points[i].position != position else { return nil }
        let a = points[i-1], b = points[i]
        let t = Double(position-a.position)/Double(b.position-a.position)
        func mix(_ x: Int, _ y: Int) -> Int { Int((Double(x) + t*Double(y-x)).rounded()) }
        let zoom = mix(a.zoom, b.zoom), limit = Self.panLimit(zoom: zoom)
        var copy = points
        copy.insert(Keyframe(position: position, zoom: zoom,
            x: max(-limit, min(limit, mix(a.x,b.x))), y: max(-limit, min(limit, mix(a.y,b.y)))), at: i)
        return Self(points: copy)
    }

    private enum CodingKeys: String, CodingKey { case points }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Self(points: try c.decode([Keyframe].self, forKey: .points)) else {
            throw DecodingError.dataCorruptedError(forKey: .points, in: c, debugDescription: "Invalid camera curve")
        }
        self = value
    }
}
