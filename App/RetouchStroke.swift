// SPDX-License-Identifier: MIT
import CoreGraphics

/// A gesture accumulates source-space targets only, never pixels or CI jobs.
/// Interpolation is in original pixel units so a zoomed drag has the same
/// spacing. A bounded stroke becomes one undoable recipe transaction.
struct RetouchStroke: Equatable {
    static let maximum = 8
    private(set) var points: [CGPoint] = []
    private var lastInput: CGPoint?
    private var distanceToNext: CGFloat = 0

    var isFull: Bool { points.count >= Self.maximum }

    /// Leaving the image shouldn't bridge a stroke across the letterbox.
    mutating func breakSegment() {
        lastInput = nil
        distanceToNext = 0
    }

    mutating func append(_ location: CGPoint, pixels: CGSize, radius: Double) {
        guard !isFull, RetouchSpot.radiusRange.contains(radius),
              let snappedTarget = RetouchSpot.snap(location, to: pixels) else { return }
        let target = location // continuous source position, not a pixel staircase
        let spacing = max(2, CGFloat(radius) * min(pixels.width, pixels.height))
        guard var start = lastInput else {
            if !points.contains(snappedTarget) { points.append(snappedTarget) }
            lastInput = target
            distanceToNext = spacing
            return
        }
        // Carry arc-length remainder across touch event splits. Snap emitted
        // centers only, not the continuous integration position, to avoid drift.
        while !isFull {
            let dx = (target.x-start.x)*pixels.width, dy = (target.y-start.y)*pixels.height
            let distance = hypot(dx, dy)
            guard distance > 0 else { break }
            if distance + 1e-8 < distanceToNext {
                distanceToNext -= distance
                break
            }
            let t = min(1, distanceToNext / distance)
            let next = CGPoint(x: start.x+(target.x-start.x)*t, y: start.y+(target.y-start.y)*t)
            guard let snapped = RetouchSpot.snap(next, to: pixels) else { break }
            if !points.contains(snapped) { points.append(snapped) }
            start = next
            distanceToNext = spacing
            if t >= 1 { break }
        }
        lastInput = target
    }
}

/// A bounded brush can hit the recipe capacity before every point has been
/// evaluated. Untried points are not evidence of an ambiguous donor.
struct RetouchBatchOutcome: Sendable {
    let spots: [RetouchSpot]
    let uncertain: Int
    let skippedCapacity: Int
    let remaining: Int

    static func evaluate(targets: [CGPoint], capacity: Int,
                         sample: (CGPoint) throws -> RetouchSpot?) throws -> Self {
        guard !targets.isEmpty, targets.count <= RetouchStroke.maximum,
              (0...RetouchSpot.limit).contains(capacity) else { throw RetouchFailure.limit }
        var spots: [RetouchSpot] = []
        var uncertain = 0
        for target in targets {
            try Task.checkCancellation()
            guard spots.count < capacity else { break }
            if let spot = try sample(target) { spots.append(spot) }
            else { uncertain += 1 }
        }
        try Task.checkCancellation()
        return Self(spots: spots, uncertain: uncertain,
                    skippedCapacity: targets.count - spots.count - uncertain,
                    remaining: capacity - spots.count)
    }

    var notice: String? {
        guard uncertain > 0 || skippedCapacity > 0 else { return nil }
        let total = spots.count + uncertain + skippedCapacity
        var message = "\(spots.count) of \(total) spots applied."
        if uncertain > 0 { message += " \(uncertain) uncertain." }
        if skippedCapacity > 0 { message += " \(skippedCapacity) skipped: 48-spot limit." }
        if remaining == 0 { message += " Undo or delete a spot to continue." }
        else if uncertain > 0 { message += " Use Sample for uncertain texture." }
        return message
    }
}
