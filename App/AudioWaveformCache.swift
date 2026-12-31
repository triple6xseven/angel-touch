// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

/// Disposable in-memory cache for staged originals only. No raw samples,
/// project state, provider URLs or decoder surfaces are retained in entries.
actor AudioWaveformCache {
    static let shared = AudioWaveformCache()

    struct Source: Equatable, Sendable {
        fileprivate let url: URL
        fileprivate let identity: EvidenceCache.Key
        fileprivate let duration: Int64

        fileprivate func isCurrent() -> Bool {
            !Task.isCancelled && EvidenceCache.key(for: url, assetID: identity.assetID,
                                                  startTicks: 0, durationTicks: 1) == identity
        }
    }

    private struct Key: Hashable {
        let version = 1
        let identity: EvidenceCache.Key
        let tile: WaveformEnvelope.Tile
    }

    enum Result: Sendable {
        case measured(WaveformEnvelope, cacheHit: Bool)
        case noAudio, unavailable
    }

    /// Decoder attachments describe the source buffer itself. A clip's
    /// separate retiming is applied later by ClipTimeMap. A non-unit or
    /// reversed buffer cannot be indexed using the native PCM rate.
    static func hasNativeTiming(speed: CFTypeRef?, reverse: CFTypeRef?) -> Bool {
        if let speed, (speed as? NSNumber)?.doubleValue != 1 { return false }
        if let reverse, (reverse as? NSNumber)?.boolValue != false { return false }
        return true
    }

    private struct Entry {
        let key: Key
        let result: Result
    }

    // At most 128 × 256 optional peak/RMS pairs resident in the LRU.
    private var entries: [Entry] = []
    private var active = Set<Key>()

    func source(for asset: MediaAsset) async -> Source? {
        guard !Task.isCancelled, asset.durationTicks > 0, asset.kind != .image,
              let url = try? await MediaPipeline.mediaURL(for: asset), !Task.isCancelled,
              let identity = EvidenceCache.key(for: url, assetID: asset.id, startTicks: 0, durationTicks: 1),
              let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]),
              values.isUbiquitousItem != true else { return nil }
        entries.removeAll { $0.key.identity.assetID == asset.id && $0.key.identity != identity }
        return Source(url: url, identity: identity, duration: asset.durationTicks)
    }

    #if DEBUG
    /// Read-only UI test probe. Never schedules decoding or touches LRU order.
    func cachedMeasurement(for source: Source, tile: WaveformEnvelope.Tile) -> WaveformEnvelope? {
        let key = Key(identity: source.identity, tile: tile)
        guard source.isCurrent(), let match = entries.first(where: { $0.key == key }),
              case .measured(let result, _) = match.result else { return nil }
        return result
    }
    #endif

    /// A busy decoder is not a permanent gap. Only the requesting view
    /// waits, with bounded backoff and automatic cancellation on scroll.
    /// No pending work or additional readers are retained by the cache.
    func load(source: Source, tile: WaveformEnvelope.Tile) async -> Result {
        guard tile.source.upperBound <= source.duration else { return .unavailable }
        var delay: UInt64 = 80_000_000
        while !Task.isCancelled {
            if let result = await attempt(source: source, tile: tile) {
                return Task.isCancelled ? .unavailable : result
            }
            do { try await Task.sleep(nanoseconds: delay) } catch { break }
            delay = min(1_000_000_000, delay * 2)
        }
        return .unavailable
    }

    /// nil means either a duplicate is in flight or both slots are busy.
    private func attempt(source: Source, tile: WaveformEnvelope.Tile) async -> Result? {
        let key = Key(identity: source.identity, tile: tile)
        let position = entries.firstIndex { entry in
            if entry.key == key { return true }
            // Lack of an audio track applies to the whole file.
            if case .noAudio = entry.result { return entry.key.identity == source.identity }
            return false
        }
        // Avoid repeated filesystem checks while both workers are busy.
        guard position != nil || (active.count < 2 && !active.contains(key)) else { return nil }
        guard source.isCurrent() else { return .unavailable }
        if let position {
            let hit = entries.remove(at: position)
            entries.insert(hit, at: 0)
            if case .measured(let result, _) = hit.result {
                return .measured(result, cacheHit: true)
            }
            return hit.result
        }
        // No suspension between admission and acquiring a slot. Keep it
        // through cancellation until the native worker has actually exited.
        active.insert(key)
        defer { active.remove(key) }
        let worker = Task.detached(priority: .utility) {
            try await WaveformReader.decode(source.url, tile: tile)
        }
        do {
            let decoded = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            guard source.isCurrent() else { return .unavailable }
            let result: Result = decoded.map { .measured($0, cacheHit: false) } ?? .noAudio
            entries.insert(Entry(key: key, result: result), at: 0)
            if entries.count > 128 { entries.removeLast() }
            return result
        } catch { return .unavailable }
    }
}

private enum WaveformReader {
    private enum Failure: Error { case invalid, cannotDecode }

    static func decode(_ url: URL, tile: WaveformEnvelope.Tile) async throws -> WaveformEnvelope? {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        return try await withTaskCancellationHandler(operation: {
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
            let trackRange = try await track.load(.timeRange)
            let origin = CMTime(value: tile.source.lowerBound, timescale: Project.timescale)
            let end = CMTime(value: tile.source.upperBound, timescale: Project.timescale)
            let requested = CMTimeRange(start: origin, end: end)
            let selected = CMTimeRangeGetIntersection(requested, otherRange: trackRange)
            var bins = WaveformEnvelope.Accumulator(tile: tile)
            guard selected.isValid, selected.start.isNumeric, selected.duration.isNumeric,
                  selected.duration > .zero else { return bins.finish() }
            let lower = max(0, (selected.start - origin).seconds)
            let upper = min(requested.duration.seconds, (CMTimeRangeGetEnd(selected) - origin).seconds)
            guard lower.isFinite, upper.isFinite, lower < upper else { throw Failure.invalid }
            bins.markMissing(0..<lower)
            bins.markMissing(upper..<requested.duration.seconds)
            try Task.checkCancellation()
            let segments = try await track.load(.segments)
            guard segments.count <= 30_000 else { throw Failure.invalid }
            if !segments.isEmpty {
                // Coverage is the union of real edit mappings. Empty segments
                // can be returned as padded silent PCM by an asset reader.
                var covered: [Range<Double>] = []
                for segment in segments {
                    try Task.checkCancellation()
                    let part = CMTimeRangeGetIntersection(selected, otherRange: segment.timeMapping.target)
                    guard part.isValid, part.start.isNumeric, part.duration.isNumeric,
                          part.duration > .zero else { continue }
                    let a = max(lower, (part.start - origin).seconds)
                    let b = min(upper, (CMTimeRangeGetEnd(part) - origin).seconds)
                    guard a < b else { continue }
                    if segment.isEmpty { bins.markMissing(a..<b) }
                    else { covered.append(a..<b) }
                }
                var cursor = lower
                for span in covered.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                    if cursor < span.lowerBound { bins.markMissing(cursor..<span.lowerBound) }
                    cursor = max(cursor, span.upperBound)
                }
                if cursor < upper { bins.markMissing(cursor..<upper) }
            }
            try Task.checkCancellation()
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw Failure.cannotDecode }
            reader.add(output)
            // Keep the reporting window exactly half-open. Decode context
            // outside it only to protect fractional sample boundaries.
            let context = CMTimeRange(
                start: CMTime(value: tile.readRange.lowerBound, timescale: Project.timescale),
                end: CMTime(value: tile.readRange.upperBound, timescale: Project.timescale))
            let read = CMTimeRangeGetIntersection(context, otherRange: trackRange)
            guard read.isValid, read.start.isNumeric, read.duration.isNumeric,
                  read.duration > .zero else { throw Failure.invalid }
            reader.timeRange = read
            return try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                guard reader.startReading() else { throw Failure.cannotDecode }
                defer { if reader.status == .reading { reader.cancelReading() } }
                var remainingBuffers = 65_536
                // The tile spans at most 30 seconds. Reserve up to two
                // additional maximal buffers for decoder pre-roll and trim.
                var remainingFrames = Int(ceil((upper - lower) * 384_000)) + 2 * 4_194_304
                while true {
                    try Task.checkCancellation()
                    let more = try autoreleasepool {
                        guard let sample = output.copyNextSampleBuffer() else { return false }
                        let count = CMSampleBufferGetNumSamples(sample)
                        guard remainingBuffers > 0, count >= 0, count <= remainingFrames else { throw Failure.invalid }
                        remainingBuffers -= 1
                        remainingFrames -= count
                        try consume(sample, origin: origin, window: lower..<upper, bins: &bins)
                        return true
                    }
                    if !more { break }
                }
                guard reader.status == .completed else { throw Failure.cannotDecode }
                return bins.finish()
            }, onCancel: { reader.cancelReading() })
        }, onCancel: { asset.cancelLoading() })
    }

    private static func consume(_ sample: CMSampleBuffer, origin: CMTime, window: Range<Double>,
                                bins: inout WaveformEnvelope.Accumulator) throws {
        let frames = CMSampleBufferGetNumSamples(sample)
        if frames == 0 { return }
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
            throw Failure.invalid
        }
        let channels = Int(pcm.mChannelsPerFrame)
        guard AudioWaveformCache.hasNativeTiming(
                speed: CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_SpeedMultiplier, attachmentModeOut: nil),
                reverse: CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_Reverse, attachmentModeOut: nil)
              ),
              pcm.mFormatID == kAudioFormatLinearPCM, (1...8).contains(channels),
              frames > 0, frames <= 4_194_304 / channels,
              (600...384_000).contains(pcm.mSampleRate),
              pcm.mBitsPerChannel == 16, pcm.mBytesPerFrame == UInt32(channels * 2),
              pcm.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              pcm.mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsFloat) == 0,
              channels == 1 || pcm.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        else { throw Failure.invalid }

        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        let duration = CMSampleBufferGetOutputDuration(sample)
        var last = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        guard pts.isNumeric, start.isNumeric, duration.isNumeric, duration >= .zero,
              CMSampleBufferGetSampleTimingInfo(sample, at: frames - 1, timingInfoOut: &last) == 0,
              last.presentationTimeStamp.isNumeric,
              abs((last.presentationTimeStamp - pts).seconds * pcm.mSampleRate - Double(frames - 1)) <= 0.5
        else { throw Failure.invalid }
        let first = (pts - origin).seconds
        let outputStart = (start - origin).seconds
        let outputEnd = (start + duration - origin).seconds
        guard first.isFinite, outputStart.isFinite, outputEnd.isFinite else { throw Failure.invalid }
        let lower = max(window.lowerBound, outputStart)
        let upper = min(window.upperBound, outputEnd)
        guard lower < upper else { return }
        try sample.withAudioBufferList(blockBufferMemoryAllocator: nil,
                                       flags: .audioBufferListAssure16ByteAlignment) { list, _ in
            guard list.count == 1, list[0].mNumberChannels == UInt32(channels),
                  Int(list[0].mDataByteSize) >= frames * channels * 2,
                  let data = list[0].mData else { throw Failure.invalid }
            let values = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self),
                                             count: frames * channels)
            try bins.append(values, channels: channels, sampleRate: pcm.mSampleRate,
                            first: first, output: lower..<upper)
        }
    }
}
