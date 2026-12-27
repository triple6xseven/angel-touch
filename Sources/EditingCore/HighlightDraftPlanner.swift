// SPDX-License-Identifier: MIT
import Foundation

/// Select a first-draft montage from already reviewed, disjoint highlights.
/// No media decoding, new detections, truncation, time stretching or filler.
/// The caller keeps the original edit intact and orders the chosen source
/// intervals chronologically when constructing the montage.
public enum HighlightDraftPlanner {
    private static let maximumCandidates = 64
    private static let maximumBudgetTicks = Int64(Project.timescale) * 60

    /// Reserve one explicit source interval before ranking the detected ones.
    /// No detector score is assigned to the required shot. Half-open source
    /// intervals that overlap it are excluded rather than shortened. A nil
    /// result denotes an invalid selection or a pin that cannot fit.
    public static func selectKeeping(starts: [Int64], durations: [Int64],
                                     scores: [Double], requiredIndex: Int,
                                     budgetTicks: Int64) -> [Int]? {
        guard starts.count == durations.count, durations.count == scores.count,
              durations.count <= maximumCandidates + 1,
              starts.indices.contains(requiredIndex),
              budgetTicks > 0, budgetTicks <= maximumBudgetTicks,
              durations.allSatisfy({ $0 > 0 }),
              scores.allSatisfy({ $0.isFinite && (0...1).contains($0) })
        else { return nil }
        var ends: [Int64] = []
        for i in starts.indices {
            let (end, overflow) = starts[i].addingReportingOverflow(durations[i])
            guard starts[i] >= 0, !overflow else { return nil }
            ends.append(end)
        }
        let required = durations[requiredIndex]
        guard required <= budgetTicks else { return nil }
        let eligible = starts.indices.filter { i in
            i != requiredIndex &&
                (ends[i] <= starts[requiredIndex] || starts[i] >= ends[requiredIndex])
        }
        // Detected candidates have always been disjoint. Fail closed if a
        // caller supplies incompatible intervals rather than repeating footage.
        let sorted = eligible.sorted { starts[$0] < starts[$1] }
        guard zip(sorted, sorted.dropFirst()).allSatisfy({ ends[$0.0] <= starts[$0.1] })
        else { return nil }
        let remaining = budgetTicks - required
        guard remaining > 0, !eligible.isEmpty else { return [requiredIndex] }
        let selected = select(durations: eligible.map { durations[$0] },
                              scores: eligible.map { scores[$0] }, budgetTicks: remaining)
        return ([requiredIndex] + selected.map { eligible[$0] }).sorted()
    }

    /// Maximize the sum of ranking scores under an exact tick budget.
    /// Scores are rounded to millionths for deterministic integer arithmetic.
    /// If utility ties, prefer more covered time, then earlier input ranks.
    /// Output indices preserve input order (normally highest-ranked first).
    /// Invalid inputs fail closed; a window longer than the budget is skipped,
    /// never shortened. A short source can produce a draft below its target.
    public static func select(durations: [Int64], scores: [Double],
                              budgetTicks: Int64) -> [Int] {
        guard durations.count == scores.count, durations.count <= maximumCandidates,
              budgetTicks > 0, budgetTicks <= maximumBudgetTicks,
              durations.allSatisfy({ $0 > 0 }),
              scores.allSatisfy({ $0.isFinite && (0...1).contains($0) })
        else { return [] }
        let eligible = durations.indices.filter { durations[$0] <= budgetTicks }
        guard !eligible.isEmpty else { return [] }
        // Common short montage: avoid allocating the dynamic-programming table.
        // Each candidate is bounded by the budget before this sum.
        if eligible.reduce(Int64.zero, { $0 + durations[$1] }) <= budgetTicks {
            return eligible
        }
        let budget = Int(budgetTicks)
        var utility = [Int](repeating: -1, count: budget + 1)
        var selection = [UInt64](repeating: 0, count: budget + 1)
        utility[0] = 0

        for i in eligible {
            let weight = Int(durations[i])
            let value = Int((scores[i] * 1_000_000).rounded())
            // More significant bits represent earlier input ranks. A larger
            // mask wins equal-utility/equal-duration ties lexicographically.
            let bit = UInt64(1) << (63 - i)
            for capacity in stride(from: budget, through: weight, by: -1) {
                let prior = capacity - weight
                guard utility[prior] >= 0 else { continue }
                let candidateValue = utility[prior] + value
                let candidateMask = selection[prior] | bit
                if candidateValue > utility[capacity] ||
                    (candidateValue == utility[capacity] && candidateMask > selection[capacity]) {
                    utility[capacity] = candidateValue
                    selection[capacity] = candidateMask
                }
            }
        }
        var best = 0
        for capacity in 1...budget {
            if utility[capacity] > utility[best] ||
                (utility[capacity] == utility[best] && capacity > best) {
                best = capacity
            }
        }
        let mask = selection[best]
        return durations.indices.filter { (mask & (UInt64(1) << (63 - $0))) != 0 }
    }
}
