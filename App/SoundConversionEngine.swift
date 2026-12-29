// SPDX-License-Identifier: MIT
import Foundation
import AudioToolbox
import CryptoKit
import EditingCore

/// Converts a verified library copy. The caller retains its own share
/// directory. There is no project, playback session or media-library write.
enum SoundConversionEngine {
    private typealias Plan = SoundConversionPlan
    private typealias Issue = SoundConversionPlan.Issue
    private typealias Progress = @Sendable (Double) -> Void
    private static let slot = Slot()

    static func inspect(item: SoundShelf.Item, source: URL) async throws -> SoundConversionPlan {
        try await detached {
            let input = try await Input(item: item, source: source)
            try Task.checkCancellation()
            return input.plan
        }
    }

    static func write(item: SoundShelf.Item, source: URL, format: SoundConversionPlan.Format,
                      destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws
        -> SoundConversionPlan.Output {
        try await slot.run {
            try await convert(item, source: source, format: format, destination: destination, progress: progress)
        }
    }

    /// Keep a second window from starting another encoder while the first
    /// is still checking or tearing down a cancelled conversion.
    private actor Slot {
        private var running = false

        func run(_ operation: @escaping @Sendable () async throws -> Plan.Output) async throws -> Plan.Output {
            try Task.checkCancellation()
            guard !running else { throw Issue.busy }
            running = true
            defer { running = false }
            return try await SoundConversionEngine.detached(operation)
        }
    }

    private static func detached<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value)
        async throws -> Value {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated, operation: operation)
        do {
            // Cancellation during the exclusive rename must not disguise a
            // successful publication. The owner needs the receipt for cleanup.
            return try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw (error as? Issue) ?? Issue.unsupported
        }
    }

    private struct Input {
        let file: SoundConversionFile
        let stream: SoundConversionStream
        let plan: Plan

        init(item: SoundShelf.Item, source: URL) async throws {
            try Task.checkCancellation()
            let file = try SoundConversionFile(source, failure: .invalidSource)
            try file.checkSource(item)
            let stream = try await SoundConversionStream.open(source)
            guard abs(item.duration - stream.duration) * Double(stream.sampleRate) < 0.5
            else { throw Issue.invalidSource }
            self.file = file
            self.stream = stream
            plan = try SoundConversionWriter.plan(for: stream, sourceBytes: item.bytes)
            try file.check()
        }
    }

    private static func convert(_ item: SoundShelf.Item, source: URL, format: Plan.Format,
                                destination: URL, progress: @escaping Progress) async throws -> Plan.Output {
        try Task.checkCancellation()
        progress(0)
        let target = try SoundConversionDestination(destination, format: format)
        let input = try await Input(item: item, source: source)
        try input.plan.check(format)
        try Task.checkCancellation()
        let owner: AudioShareDirectory
        do { owner = try AudioShareDirectory() } catch { throw Issue.writeFailed }
        let url = owner.url.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
        defer { owner.discardUnpublished(url) }
        guard owner.matches else { throw Issue.writeFailed }

        let writer = try SoundConversionWriter(scratch: url, plan: input.plan, format: format)
        progress(0.03)
        var levels = SoundSignal()
        _ = try await input.stream.decode(plan: input.plan, progress: { progress(0.03 + 0.55 * $0) }) { samples in
            try levels.add(samples)
            try writer.append(samples)
        }
        try Task.checkCancellation()
        let digest = try writer.finish()
        try input.file.check()
        guard owner.matches else { throw Issue.writeFailed }
        let stage = try SoundConversionFile(url, failure: .verification)
        progress(0.60)
        let receipt: Plan.Output
        do {
            receipt = try await verify(stage, plan: input.plan, format: format, digest: digest, input: levels,
                                       progress: { progress(0.60 + 0.37 * $0) })
        } catch {
            try Task.checkCancellation()
            throw Issue.verification
        }
        progress(0.98)
        try Task.checkCancellation()
        try input.file.check()
        try target.publish(stage, owner: owner)
        progress(1)
        return receipt
    }

    private static func verify(_ stage: SoundConversionFile, plan: Plan, format: Plan.Format,
                               digest: SHA256.Digest?, input: SoundSignal, progress: Progress) async throws -> Plan.Output {
        let stream = try await SoundConversionStream.open(stage.url)
        try SoundConversionWriter.checkEncoding(stream.description, format: format)
        let aac = format.kbps != nil ? try packetTable(stage.url, stream: stream) : nil
        var actual = SHA256()
        var levels = SoundSignal()
        let frames = try await stream.decode(plan: plan, progress: progress) { samples in
            try levels.add(samples)
            if digest != nil { actual.update(bufferPointer: UnsafeRawBufferPointer(samples)) }
        }
        if let digest, actual.finalize() != digest { throw Issue.verification }
        try stage.check()
        return try plan.output(format: format, sampleRate: stream.sampleRate,
                               channels: stream.channels, frames: frames, bytes: stage.bytes, aac: aac,
                               levels: .init(input: input, output: levels))
    }

    /// M4A may include priming and padding packets. Check valid frames
    /// independently of the presentation timestamps from AVAssetReader.
    /// The encoded bitrate excludes container bytes and includes all packets.
    private static func packetTable(_ url: URL, stream: SoundConversionStream) throws -> Plan.AACPackets {
        var handle: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &handle) == noErr, let handle
        else { throw Issue.verification }
        defer { _ = AudioFileClose(handle) }
        var table = AudioFilePacketTableInfo()
        var size = UInt32(MemoryLayout.size(ofValue: table))
        var packets: UInt64 = 0, bytes: UInt64 = 0
        var packetSize = UInt32(MemoryLayout<UInt64>.size)
        var byteSize = packetSize
        guard AudioFileGetProperty(handle, kAudioFilePropertyPacketTableInfo, &size, &table) == noErr,
              AudioFileGetProperty(handle, kAudioFilePropertyAudioDataPacketCount, &packetSize, &packets) == noErr,
              AudioFileGetProperty(handle, kAudioFilePropertyAudioDataByteCount, &byteSize, &bytes) == noErr,
              size == MemoryLayout<AudioFilePacketTableInfo>.size, packetSize == MemoryLayout<UInt64>.size,
              byteSize == MemoryLayout<UInt64>.size else { throw Issue.verification }
        return Plan.AACPackets(validFrames: table.mNumberValidFrames, priming: table.mPrimingFrames,
                               remainder: table.mRemainderFrames, framesPerPacket: stream.description.mFramesPerPacket,
                               count: packets, bytes: bytes)
    }
}
