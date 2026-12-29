// SPDX-License-Identifier: MIT
import Foundation

/// Non-drop 30 fps composition addresses on the project clock. A signed
/// displacement preserves the playhead's exact tick within its frame.
public enum TimelineTimecode {
    public enum Unit: String, CaseIterable, Sendable {
        case timecode, frames, seconds, ticks
    }

    public enum Issue: Error, Equatable, Sendable {
        case incomplete, malformed, invalidClock, outsideProject
    }

    private static let scale = Int64(Project.timescale)
    private static let step = TimelineNavigationPlan.stepTicks

    /// A timecode names the frame that contains this tick. Exact subframe
    /// offsets are shown separately in the sheet and editable in tick mode.
    public static func format(_ tick: Int64) -> String {
        let value = max(0, tick)
        let whole = value / scale
        return String(format: "%02lld:%02lld:%02lld:%02lld",
                      whole / 3_600, whole / 60 % 60, whole % 60, (value % scale) / step)
    }

    /// Accept absolute addresses, +offsets and -offsets. An exact endpoint
    /// is legal for navigation. Overshoots are errors, never silent clamps.
    public static func resolve(_ input: String, unit: Unit, current: Int64, duration: Int64) throws -> Int64 {
        guard current >= 0, current <= duration else { throw Issue.outsideProject }
        guard input.utf8.count <= 64 else { throw Issue.malformed }
        var body = input.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        let negative = body.first == "-" || body.first == "−"
        let relative = negative || body.first == "+"
        if relative { body = body.dropFirst() }
        guard !body.isEmpty else { throw Issue.incomplete }
        let magnitude: Int64
        switch unit {
        case .timecode: magnitude = try clock(body)
        case .frames: magnitude = try combine(number(body), step)
        case .seconds: magnitude = try seconds(body)
        case .ticks: magnitude = try number(body)
        }
        let result = try combine(relative ? current : 0, 1, negative ? -magnitude : magnitude)
        guard result >= 0, result <= duration else { throw Issue.outsideProject }
        return result
    }

    private static func number(_ digits: Substring) throws -> Int64 {
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { throw Issue.malformed }
        guard let value = Int64(digits) else { throw Issue.outsideProject }
        return value
    }

    private static func combine(_ value: Int64, _ factor: Int64, _ addend: Int64 = 0) throws -> Int64 {
        let (product, tooLarge) = value.multipliedReportingOverflow(by: factor)
        let (result, overflow) = product.addingReportingOverflow(addend)
        guard !tooLarge, !overflow else { throw Issue.outsideProject }
        return result
    }

    /// Digits fill frames, seconds, minutes, hours from right to left.
    /// Colon-separated pastes can omit leading units. Semicolons would
    /// imply a different clock, so only colons are accepted.
    private static func clock(_ body: Substring) throws -> Int64 {
        let fields: [Substring]
        if body.contains(":") {
            let parts = body.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 4 else { throw Issue.invalidClock }
            fields = Array(parts.reversed())
        } else {
            var rest = body
            var parts: [Substring] = []
            while !rest.isEmpty, parts.count < 3 {
                parts.append(rest.suffix(2))
                rest = rest.dropLast(2)
            }
            if !rest.isEmpty { parts.append(rest) }
            fields = parts
        }
        var components: [Int64] = [0, 0, 0, 0]
        for (index, field) in fields.enumerated() {
            if index < 3, field.count > 2 { throw Issue.invalidClock }
            components[index] = try number(field)
        }
        guard components[0] < scale / step, components[1] < 60, components[2] < 60 else {
            throw Issue.invalidClock
        }
        let minutes = try combine(components[3], 60, components[2])
        let seconds = try combine(minutes, 60, components[1])
        return try combine(seconds, scale, components[0] * step)
    }

    private static func seconds(_ body: Substring) throws -> Int64 {
        let parts = body.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard parts.count <= 2 else { throw Issue.malformed }
        var whole: Int64 = 0
        if !parts[0].isEmpty { whole = try number(parts[0]) }
        guard parts.count == 2 else { return try combine(whole, scale) }
        guard (1...3).contains(parts[1].count) else { throw Issue.malformed }
        let decimal = try number(parts[1])
        let divisors: [Int64] = [1, 10, 100, 1_000]
        let divisor = divisors[parts[1].count]
        let fraction = (decimal * scale + divisor / 2) / divisor
        return try combine(whole, scale, fraction)
    }
}
