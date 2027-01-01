// SPDX-License-Identifier: MIT
import Foundation

/// A full source track. Neither a clip nor a composition range belongs here.
/// An ordinal is for display only. The reader always receives the native ID.
public struct AudioFilePlan: Equatable, Sendable {
    public enum Codec: Sendable { case aac, alac, other }
    public enum Format: String, Sendable, CaseIterable {
        case packets = "m4a"
        case wave = "wav"
    }

    public static let maximumFileBytes: Int64 = 2 * 1_024 * 1_024 * 1_024
    public static let maximumTracks = 64
    public let sourceID: UUID
    public let trackID: Int32
    public let ordinal: Int
    public let codec: Codec
    public let sampleRate: Int
    public let channels: Int
    public let seconds: Double
    public let floatCompatible: Bool

    public init?(sourceID: UUID, trackID: Int32, ordinal: Int, codec: Codec, channels: UInt32,
                 sampleRate: Double, seconds: Double, floatCompatible: Bool = true) {
        guard trackID != 0, (1...Self.maximumTracks).contains(ordinal),
              (1...8).contains(channels), (8_000...192_000).contains(sampleRate),
              sampleRate.rounded() == sampleRate, seconds > 0, seconds <= 7 * 86_400 else { return nil }
        self.sourceID = sourceID
        self.trackID = trackID
        self.ordinal = ordinal
        self.codec = codec
        self.channels = Int(channels)
        self.sampleRate = Int(sampleRate)
        self.seconds = seconds
        self.floatCompatible = floatCompatible
    }

    // Display and admission estimate only. Receipts use the verified file size.
    public var estimatedWaveBytes: Int64 {
        58 + Int64((seconds * Double(sampleRate)).rounded(.up)) * Int64(channels) * 4
    }

    public var formats: [Format] {
        var result: [Format] = []
        if codec == .aac || codec == .alac { result.append(.packets) }
        if floatCompatible && channels <= 2 && estimatedWaveBytes <= Self.maximumFileBytes { result.append(.wave) }
        return result
    }

    /// Avoid exposing the original filename or project title to share targets.
    public func filename(for format: Format) -> String {
        "Angel-Track-\(ordinal)." + format.rawValue
    }

    /// This is a final envelope check after the native reader verified the data.
    public func permits(_ format: Format, payload: Int64, fileBytes: Int64) -> Bool {
        guard formats.contains(format), payload > 0, payload < fileBytes, fileBytes <= Self.maximumFileBytes
        else { return false }
        switch format {
        case .packets: return true
        case .wave: return fileBytes - payload == 58 && payload.isMultiple(of: Int64(channels) * 4)
        }
    }

    public struct Progress: Equatable, Sendable {
        public let id: UUID
        public private(set) var fraction: Double = 0

        public init(id: UUID) { self.id = id }

        @discardableResult
        public mutating func accept(_ next: Double, for request: UUID) -> Bool {
            guard request == id, next > fraction, next <= 1 else { return false }
            fraction = next
            return true
        }
    }
}
