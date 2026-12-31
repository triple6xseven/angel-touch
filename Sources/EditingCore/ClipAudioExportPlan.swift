// SPDX-License-Identifier: MIT
import Foundation

/// A one-clip snapshot for the existing native composition builder. Audio
/// occupies 80 stereo frames per edit tick, even at non-unit playback rates.
public struct ClipAudioExportPlan: Equatable, Sendable {
    public enum Issue: Error, Equatable, Sendable {
        case unsupported, tooLarge, noAudio, discontinuity
    }

    public static let sampleRate: Int32 = 48_000
    public static let bytesPerFrame: Int64 = 8
    public let project: Project
    public let durationTicks: Int64
    public let frames: Int64
    public let payload: Int64

    public init(asset: MediaAsset, clip: Clip, gainPercent: Int, fadeIn: Int64,
                fadeOut: Int64, changed: Bool) throws {
        guard asset.kind != .image, asset.id == clip.assetID, !clip.reversed,
              Self.sampleRate.isMultiple(of: Project.timescale) else { throw Issue.unsupported }
        var copy = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        // Validate the original placement too. Moving an invalid clip to zero
        // must never turn a stale or malformed request into a valid render.
        try copy.validate()
        copy.clips[0].timelineStartTicks = 0
        if changed {
            try copy.setAudioEnvelope(clipID: clip.id, gainPercent: gainPercent,
                                      fadeInTicks: fadeIn, fadeOutTicks: fadeOut)
        }
        try copy.validate()
        guard let map = copy.clips[0].timeMap else { throw Issue.unsupported }
        let framesPerTick = Int64(Self.sampleRate / Project.timescale)
        // Reserve room for at least the WAV framing. The finished file is
        // measured separately because the system owns the actual header.
        let capacity = (AudioFilePlan.maximumFileBytes - 44) / Self.bytesPerFrame
        guard map.timelineDuration <= capacity / framesPerTick else { throw Issue.tooLarge }
        project = copy
        durationTicks = map.timelineDuration
        frames = map.timelineDuration * framesPerTick
        payload = frames * Self.bytesPerFrame
    }

    /// The mixed reader may omit a leading delay or trailing empty edit.
    /// Only holes outside every native audio segment are eligible for zeros.
    public struct Coverage: Sendable {
        private let intervals: [Range<Int64>]
        public let frames: Int64

        public init(plan: ClipAudioExportPlan, intervals: [Range<Int64>]) throws {
            guard !intervals.isEmpty else { throw Issue.noAudio }
            guard intervals.count <= 30_000 else { throw Issue.unsupported }
            var joined: [Range<Int64>] = []
            for range in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= plan.frames
                else { throw Issue.discontinuity }
                if let last = joined.last {
                    guard last.upperBound <= range.lowerBound else { throw Issue.discontinuity }
                    if last.upperBound == range.lowerBound {
                        joined[joined.count - 1] = last.lowerBound..<range.upperBound
                        continue
                    }
                }
                joined.append(range)
            }
            self.intervals = joined
            frames = plan.frames
        }

        public func allowsSilence(from start: Int64, to end: Int64) -> Bool {
            guard start >= 0, start <= end, end <= frames else { return false }
            if start == end { return true }
            var lo = 0, hi = intervals.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if intervals[mid].upperBound <= start { lo = mid + 1 } else { hi = mid }
            }
            return lo == intervals.count || intervals[lo].lowerBound >= end
        }

        /// A raw buffer may include decoder priming or a trailing packet.
        /// Return exactly its presented samples inside the half-open clip.
        /// Mixed PCM must arrive monotonically on the 48 kHz clock.
        public func slice(rawStart: Int64, count: Int, outputStart: Int64, outputEnd: Int64,
                          written: Int64) throws -> (start: Int64, samples: Range<Int>)? {
            guard count > 0, count <= Int(ClipAudioExportPlan.sampleRate) * 4,
                  written >= 0, written <= frames,
                  rawStart <= Int64.max - Int64(count), rawStart <= outputStart,
                  outputStart <= outputEnd, outputEnd <= rawStart + Int64(count)
            else { throw Issue.discontinuity }
            let start = max(0, outputStart)
            let end = min(frames, outputEnd)
            guard start < end else { return nil }
            guard allowsSilence(from: written, to: start) else { throw Issue.discontinuity }
            return (start, Int(start - rawStart)..<Int(end - rawStart))
        }
    }
}
