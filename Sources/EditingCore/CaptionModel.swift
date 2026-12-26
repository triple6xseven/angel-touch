// SPDX-License-Identifier: MIT
import Foundation

/// A timed transcript cue in absolute, upright source time at Project.timescale.
/// Its interval is half-open. Project validation checks the cue against its asset.
public struct CaptionCue: Identifiable, Codable, Equatable, Sendable {
    public static let maximumCountPerAsset = 4096
    public static let maximumTextUTF8Bytes = 1024

    public var id: UUID
    public var startTicks: Int64
    public var durationTicks: Int64
    public var text: String

    public init(id: UUID = UUID(), startTicks: Int64, durationTicks: Int64, text: String) {
        self.id = id
        self.startTicks = startTicks
        self.durationTicks = durationTicks
        self.text = text
    }

    func checkedEndTicks() throws -> Int64 {
        guard startTicks >= 0, durationTicks > 0 else { throw TimelineError.invalidRange }
        let (end, overflow) = startTicks.addingReportingOverflow(durationTicks)
        guard !overflow else { throw TimelineError.rangeOverflow }
        return end
    }

    // Shared by full-project validation and replacement-slice validation, without
    // normalizing or guessing at overlapping cues returned by a recognizer.
    static func validate(_ cues: [Self], start: Int64, end: Int64,
                         seen: inout Set<UUID>) throws {
        guard cues.count <= maximumCountPerAsset else { throw TimelineError.captionLimitExceeded }
        var previousEnd = start
        for cue in cues {
            guard cue.text.utf8.count <= maximumTextUTF8Bytes,
                  !cue.text.utf8.contains(0),
                  !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw TimelineError.invalidCaptionText }
            let cueEnd = try cue.checkedEndTicks()
            guard cue.startTicks >= start, cueEnd <= end else { throw TimelineError.captionOutsideRange }
            guard cue.startTicks >= previousEnd else { throw TimelineError.unsortedOrOverlappingCaptions }
            guard seen.insert(cue.id).inserted else { throw TimelineError.duplicateCaptionID }
            previousEnd = cueEnd
        }
    }
}
