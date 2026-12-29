// SPDX-License-Identifier: MIT
import Foundation

/// A local acceleration transition. Native composition still consumes exact
/// rational pieces; the curve is a bounded, frame-sized approximation, not
/// optical flow or continuous time warping. Source coverage and total output
/// duration are unchanged, including every clip beyond this boundary.
public struct VelocitySmoothing: Equatable, Sendable {
    public let pieces: [VelocityPiece]
    public let sourceWindow: Int64
    public let outputWindow: Int64
    public let transitionSteps: Int

    /// Replace the end of one section and the start of the next. Equal
    /// source lengths on either side let a symmetric eased time-density
    /// blend preserve the original integral. Round cumulative output ticks,
    /// not individual pieces, so rounding cannot change total duration.
    public static func join(_ left: VelocityPiece, _ right: VelocityPiece,
                            maximumWindow: Int64) -> Self? {
        guard maximumWindow >= 240, maximumWindow <= 2400,
              left.sourceUnit != right.sourceUnit || left.timelineUnit != right.timelineUnit
        else { return nil }

        let limit = min(maximumWindow / 2, min(left.sourceTicks, right.sourceTicks))
        // Small bounded search: no large LCM product or unbounded allocation.
        // Prefer wider transitions, then finer steps. Retained outer spans
        // must stay on the original exact rational source grid.
        guard limit >= 120 else { return nil }
        for half in stride(from: limit, through: 120, by: -1) {
            guard half.isMultiple(of: left.sourceUnit), half.isMultiple(of: right.sourceUnit),
                  let leftOutput = left.timelineOffset(forExactSourceOffset: half),
                  let rightOutput = right.timelineOffset(forExactSourceOffset: half),
                  leftOutput != rightOutput else { continue }
            let leftRest = left.sourceTicks - half, rightRest = right.sourceTicks - half
            let leftTime = left.timelineTicks - leftOutput, rightTime = right.timelineTicks - rightOutput
            guard (leftRest == 0 || (leftRest >= 60 && leftTime >= 20)),
                  (rightRest == 0 || (rightRest >= 60 && rightTime >= 20)) else { continue }

            for count in [8, 6, 4] {
                let total = 2 * half, n = Int64(count)
                guard total.isMultiple(of: n) else { continue }
                let length = total / n
                guard length >= 60 else { continue }
                // Desired output/source density varies monotonically. A
                // symmetric midpoint blend integrates exactly in real
                // arithmetic; explicit integer final boundary preserves it.
                let a = Double(leftOutput) / Double(half)
                let b = Double(rightOutput) / Double(half)
                let target = leftOutput + rightOutput
                var consumed: Int64 = 0, ideal = 0.0
                var middle: [VelocityPiece] = []
                for i in 0..<count {
                    let t = (Double(i) + 0.5) / Double(count)
                    let eased = t*t*(3-2*t)
                    ideal += Double(length) * (a + (b-a)*eased)
                    let end = i == count-1 ? target : Int64(ideal.rounded())
                    let duration = end - consumed
                    guard duration >= 20,
                          let piece = VelocityPiece(sourceTicks: length, timelineTicks: duration) else { break }
                    middle.append(piece)
                    consumed = end
                }
                guard middle.count == count, consumed == target else { continue }
                // Reject quantization reversals and no-op/overshoot. Bound
                // the maximum logarithmic speed jump by a strict improvement.
                let rates = [Double(left.sourceTicks)/Double(left.timelineTicks)]
                    + middle.map { Double($0.sourceTicks)/Double($0.timelineTicks) }
                    + [Double(right.sourceTicks)/Double(right.timelineTicks)]
                let ascending = rates.first! < rates.last!
                guard zip(rates,rates.dropFirst()).allSatisfy({ ascending ? $0.0 <= $0.1 : $0.0 >= $0.1 }) else { continue }
                let before = abs(log2(rates.last! / rates.first!))
                let after = zip(rates,rates.dropFirst()).map { abs(log2($0.1/$0.0)) }.max() ?? before
                guard after < before * 0.8 else { continue }

                var pieces: [VelocityPiece] = []
                if leftRest > 0 {
                    guard let rest = VelocityPiece(sourceTicks: leftRest, timelineTicks: leftTime) else { continue }
                    pieces.append(rest)
                }
                pieces += middle
                if rightRest > 0 {
                    guard let rest = VelocityPiece(sourceTicks: rightRest, timelineTicks: rightTime) else { continue }
                    pieces.append(rest)
                }
                guard pieces.allSatisfy({ $0.sourceUnit <= Int64(Int32.max) && $0.timelineUnit <= Int64(Int32.max) }) else { continue }
                return Self(pieces: pieces, sourceWindow: total, outputWindow: target, transitionSteps: count)
            }
        }
        return nil
    }
}
