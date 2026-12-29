// SPDX-License-Identifier: MIT
import Foundation

public enum ExportIssue: LocalizedError {
    case canvas, name, presetLimit, capacity, queueFull, archive, state, range, result, source, launch, paused
    public var errorDescription: String? {
        switch self {
        case .source: "The captured original or its photo proxy is missing or changed. Check the source before making a new export."
        case .launch: "Leave room for the next export. Choose fewer formats or remove a waiting or finished entry."
        case .paused: "Resume the paused queue in Background exports before starting another batch."
        case .canvas: "Choose even sides up to 1920 pixels and at most 2,073,600 pixels in total."
        case .name: "Choose a unique preset name with 1–40 characters."
        case .presetLimit: "Remove a saved preset before adding another."
        case .capacity: "Not enough space for this batch. Save and remove older exports or choose a shorter project."
        case .queueFull: "Keep up to six pending exports and twelve entries in total. Remove an entry to make room."
        case .archive: "The local export queue is invalid or too large. Your project is unchanged."
        case .state: "That job is no longer available for this action."
        case .range: "This queue exports full timelines only. No IN/OUT range was exported."
        case .result: "The export is missing or does not match the captured timeline."
        }
    }
}

/// Populated only by re-opening the encoder output.
public struct ExportFileInfo: Codable, Equatable, Sendable {
    public let bytes: Int64
    public let seconds: Double
    public let width: Int
    public let height: Int
    public let codec: String
    public let hasAudio: Bool
    public let identity: Data

    public init(bytes: Int64, seconds: Double, width: Int, height: Int, codec: String, hasAudio: Bool, identity: Data) {
        self.bytes = bytes
        self.seconds = seconds
        self.width = width
        self.height = height
        self.codec = codec
        self.hasAudio = hasAudio
        self.identity = identity
    }
}

public struct ExportJob: Identifiable, Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case waiting, retrying, preparing, rendering, checking, failed, interrupted, cancelled, completed

        public var queued: Bool { self == .waiting || self == .retrying }
        public var active: Bool { self == .preparing || self == .rendering || self == .checking }
        public var retryable: Bool { self == .cancelled || self == .failed || self == .interrupted }
    }

    /// The attempt has its own identity, even when several jobs use one snapshot.
    public let id: UUID
    public let snapshot: BackgroundExportSnapshot
    public let title: String
    /// Local metadata digest for the set of originals and picture proxies.
    public let sourceIdentity: Data
    public let preset: ExportPreset
    public let created: Date
    public internal(set) var status: Status
    public internal(set) var message: String?
    public internal(set) var result: ExportFileInfo?
    public internal(set) var completed: Date?

    init(snapshot: BackgroundExportSnapshot, title: String, sourceIdentity: Data, preset: ExportPreset, retry: Bool = false) {
        self.id = UUID()
        self.snapshot = snapshot
        self.title = title
        self.sourceIdentity = sourceIdentity
        self.preset = preset
        self.created = Date()
        self.status = retry ? .retrying : .waiting
    }

    public func renderProject() throws -> Project { try preset.applying(to: snapshot) }

    private var duration: Double {
        let ticks = snapshot.project.clips.lazy.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
        return Double(ticks) / Double(Project.timescale)
    }

    // Admission headroom, never advertised as a predicted file size.
    var reservation: Int64 {
        Int64(min(Double(ExportQueueStore.outputLimit + 1), duration * 3_000_000)) + 8_388_608
    }

    func validate(_ file: ExportFileInfo) throws {
        let canvas = try renderProject()
        guard file.identity.count == 32, file.bytes > 0, file.bytes <= ExportQueueStore.outputLimit,
              file.seconds.isFinite, file.seconds > 0, abs(file.seconds - duration) <= 0.1,
              file.width == canvas.canvasWidth, file.height == canvas.canvasHeight,
              !file.codec.isEmpty, file.codec.utf8.count <= 64 else { throw ExportIssue.result }
    }
}
