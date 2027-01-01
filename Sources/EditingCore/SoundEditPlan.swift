// SPDX-License-Identifier: MIT
import Foundation

/// A temporary editing session on a verified library file. No project clock,
/// installation-wide defaults or live player state enters the render recipe.
public struct SoundEditSettings: Equatable, Sendable {
    public var selection: Range<Int64>
    public var mode: SoundRegion.Mode = .keep
    public var gainPercent = 100
    public var levels = [Int](repeating: 0, count: SoundEqualizer.bands.count)
    public var fadeIn: Int64 = 0
    public var fadeOut: Int64 = 0
    public var limitPeaks = false

    public init(frames: Int64) { selection = 0..<max(0, frames) }
}

/// Commit only at a gesture boundary, numeric confirmation or a button press.
public struct SoundEditHistory: Equatable, Sendable {
    public private(set) var current: SoundEditSettings
    private var previous: [SoundEditSettings] = []
    private var next: [SoundEditSettings] = []
    public var canUndo: Bool { !previous.isEmpty }
    public var canRedo: Bool { !next.isEmpty }

    public init(_ value: SoundEditSettings) { current = value }

    public mutating func commit(_ settings: SoundEditSettings) {
        guard settings != current else { return }
        previous.append(current)
        if previous.count > 40 { previous.removeFirst() }
        current = settings
        next.removeAll()
    }

    public mutating func undo() {
        guard let value = previous.popLast() else { return }
        next.append(current)
        current = value
    }

    public mutating func redo() {
        guard let value = next.popLast() else { return }
        previous.append(current)
        current = value
    }
}

public struct SoundEditPlan: Equatable, Sendable {
    public let input: SoundConversionPlan
    public let output: SoundConversionPlan
    public let settings: SoundEditSettings
    public let tone: SoundEqualizer
    public var runsLimiter: Bool { !tone.isFlat || settings.limitPeaks }
    // Never feed private samples marked for muting into the filter. Apply
    // mute again after it so an impulse before the selection cannot ring in it.
    fileprivate let before: SoundRegion
    fileprivate let after: SoundRegion

    public init(input: SoundConversionPlan, settings: SoundEditSettings) throws {
        self.input = input
        self.settings = settings
        let tone = try SoundEqualizer(gainPercent: settings.gainPercent, levels: settings.levels)
        guard tone.supported(at: input.sampleRate) else { throw SoundConversionPlan.Issue.unsupported }
        self.tone = tone
        let initial = try SoundRegion(frames: input.frames, selection: settings.selection, mode: settings.mode)
        before = initial
        let mute = settings.mode == .mute
        after = try SoundRegion(frames: initial.outputFrames, selection: mute ? settings.selection : 0..<initial.outputFrames,
                                mode: mute ? .mute : .keep, fadeIn: settings.fadeIn, fadeOut: settings.fadeOut)
        output = try SoundConversionPlan(sampleRate: input.sampleRate, channels: input.channels,
                                         frames: initial.outputFrames, sourceBytes: input.sourceBytes,
                                         supported: [.wavFloat32])
    }

    /// Map an audition cursor at an edit boundary to the right-hand sample.
    /// The end of a selection and the end of a file are legal cursor stops.
    public func sourceFrame(for outputFrame: Int64) -> Int64 {
        let cursor = max(0, min(output.frames, outputFrame))
        let range = settings.selection
        switch settings.mode {
        case .keep: return range.lowerBound + cursor
        case .mute: return cursor
        case .cut:
            return cursor < range.lowerBound ? cursor : cursor + (range.upperBound - range.lowerBound)
        }
    }

    public func outputFrame(for sourceFrame: Int64) -> Int64 {
        let cursor = max(0, min(input.frames, sourceFrame))
        let range = settings.selection
        switch settings.mode {
        case .keep: return max(0, min(output.frames, cursor - range.lowerBound))
        case .mute: return cursor
        case .cut: return min(cursor, range.lowerBound) + max(0, cursor - range.upperBound)
        }
    }

    public struct Measurements: Equatable, Sendable {
        public let input: SoundSignal
        public let beforeTone: SoundSignal
        public let output: SoundSignal
        public let preLimiterPeak: Double
        public let maximumReductionDB: Double
    }
}

/// One synchronous render. The caller must discard its temporary file on
/// any error. Pointers borrowed from the decoder do not outlive append().
public final class SoundEditProcessor {
    private typealias Issue = SoundConversionPlan.Issue
    private let plan: SoundEditPlan
    private var filter: SoundEqualizerFilter?
    private var input = SoundSignal()
    private var beforeTone = SoundSignal()
    private var output = SoundSignal()
    private var closed = false

    public init(plan: SoundEditPlan) throws {
        self.plan = plan
        if plan.runsLimiter {
            filter = try SoundEqualizerFilter(settings: plan.tone, sampleRate: plan.input.sampleRate,
                                              channels: plan.input.channels)
        }
    }

    public func append(_ samples: UnsafeBufferPointer<Float>,
                       emit: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        guard !closed else { throw Issue.verification }
        closed = true
        try Task.checkCancellation()
        let channels = plan.input.channels
        let position = input.samples / Int64(channels)
        guard samples.count <= channels * 16_384 else { throw Issue.verification }
        try input.add(samples)
        try plan.before.process(samples, sourceStart: position, channels: channels) { block in
            try beforeTone.add(block)
            if plan.runsLimiter {
                try filter?.process(block) { shaped in try write(shaped, emit: emit) }
            } else { try write(block, emit: emit) }
        }
        closed = false
    }

    private func write(_ pcm: UnsafeBufferPointer<Float>, emit: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        let position = output.samples / Int64(plan.output.channels)
        try plan.after.process(pcm, sourceStart: position, channels: plan.output.channels) { block in
            try output.add(block)
            try emit(block)
        }
    }

    public func finish(emit: (UnsafeBufferPointer<Float>) throws -> Void) throws -> SoundEditPlan.Measurements {
        guard !closed else { throw Issue.verification }
        closed = true
        try Task.checkCancellation()
        guard input.samples == plan.input.frames * Int64(plan.input.channels),
              beforeTone.samples == plan.output.frames * Int64(plan.output.channels) else { throw Issue.verification }
        try filter?.finish { block in try write(block, emit: emit) }
        try Task.checkCancellation()
        guard output.samples == beforeTone.samples, !plan.runsLimiter || output.peak <= 0.891251
        else { throw Issue.verification }
        return .init(input: input, beforeTone: beforeTone, output: output,
                     preLimiterPeak: filter?.preLimiterPeak ?? beforeTone.peak,
                     maximumReductionDB: filter?.maximumReductionDB ?? 0)
    }
}

/// Fixed memory, all frames, linked absolute peak. No interpolation or
/// invented content. Only a complete overview is available to the editor.
public struct SoundEditOverview: Sendable {
    private let total: Int64
    private let channels: Int
    private var cursor: Int64 = 0
    private var peaks: [Float]

    public init(input: SoundConversionPlan, columns: Int = 4_096) throws {
        guard (1...8_192).contains(columns) else { throw SoundConversionPlan.Issue.unsupported }
        total = input.frames
        channels = input.channels
        peaks = [Float](repeating: 0, count: min(columns, Int(total)))
    }

    public mutating func add(_ samples: UnsafeBufferPointer<Float>) throws {
        try Task.checkCancellation()
        guard !samples.isEmpty, samples.count.isMultiple(of: channels), samples.count <= channels * 16_384,
              Int64(samples.count / channels) <= total - cursor,
              samples.allSatisfy(\.isFinite) else { throw SoundConversionPlan.Issue.verification }
        let count = Int64(peaks.count)
        for i in stride(from: 0, to: samples.count, by: channels) {
            let index = Int((cursor * count) / total)
            let magnitude = channels == 1 ? abs(samples[i]) : max(abs(samples[i]), abs(samples[i + 1]))
            peaks[index] = max(peaks[index], magnitude)
            cursor += 1
        }
    }

    public func complete() throws -> [Float] {
        guard cursor == total else { throw SoundConversionPlan.Issue.verification }
        return peaks
    }
}
