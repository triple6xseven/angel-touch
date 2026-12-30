// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

/// Retry an independently admitted short PCM-only graph, not the failed
/// composition reader's partial samples. Unsupported sources, variable gain,
/// ambiguous time mappings and missing source frames are never synthesized.
enum NativeExactWAVRetry {
    private struct NativeSource {
        let id: UUID
        let trackID: CMPersistentTrackID
        let file: AVAudioFile
    }

    private static func exactFrame(_ value: CMTime, rate: Int32) -> Int64? {
        guard value.isNumeric, value.epoch == 0 else { return nil }
        let converted = CMTimeConvertScale(value, timescale:rate, method:.roundHalfAwayFromZero)
        guard converted.isNumeric, CMTimeCompare(converted,value) == 0, converted.value >= 0 else { return nil }
        return converted.value
    }

    /// Return false only for unsupported admission, before making an output.
    /// Once the graph is admitted, an incomplete physical read or encode is
    /// a failed retry. The native error must not turn into a silent render.
    static func render(asset: AVAsset, mix: AVAudioMix?, pitch: AVAudioTimePitchAlgorithm,
                       duration: CMTime, to destination: URL) async throws -> Bool {
        guard mix == nil, pitch == .spectral || pitch == .varispeed,
              let frames = exactFrame(duration,rate:48_000),
              (1...ExactWAVTimeline.maximumFrames).contains(frames),
              !FileManager.default.fileExists(atPath:destination.path) else { return false }
        let tracks = try await asset.loadTracks(withMediaType:.audio)
        var sources: [URL: NativeSource] = [:]
        var lengths: [UUID: Int64] = [:]
        var graph: [ExactWAVTimeline.Segment] = []
        for track in tracks {
            try Task.checkCancellation()
            guard let lane = track as? AVCompositionTrack else { return false }
            for segment in lane.segments where !segment.isEmpty {
                try Task.checkCancellation()
                guard graph.count < ExactWAVTimeline.maximumSegments,
                      let url = segment.sourceURL, url.isFileURL,
                      url.pathExtension.lowercased() == "wav" else { return false }
                let map = segment.timeMapping
                guard let sl = exactFrame(map.source.start,rate:16_000),
                      let sh = exactFrame(CMTimeRangeGetEnd(map.source),rate:16_000), sh > sl,
                      let tl = exactFrame(map.target.start,rate:48_000),
                      let th = exactFrame(CMTimeRangeGetEnd(map.target),rate:48_000), th > tl
                else { return false }
                let source: NativeSource
                if let existing = sources[url] {
                    guard existing.trackID == segment.sourceTrackID else { return false }
                    source = existing
                } else {
                    let native = AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
                    let audio = try await native.loadTracks(withMediaType:.audio)
                    guard audio.count == 1, let original = audio.first,
                          original.trackID == segment.sourceTrackID else { return false }
                    let extent = try await original.load(.timeRange)
                    guard CMTimeCompare(extent.start,.zero) == 0,
                          let nativeLength = exactFrame(extent.duration,rate:16_000) else { return false }
                    let file = try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
                    let f = file.fileFormat.streamDescription.pointee, p = file.processingFormat
                    guard f.mFormatID == kAudioFormatLinearPCM, f.mSampleRate == 16_000,
                          f.mChannelsPerFrame == 1, f.mBitsPerChannel == 16, f.mBytesPerFrame == 2,
                          f.mFramesPerPacket == 1, f.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                          f.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian) == 0,
                          p.sampleRate == 16_000, p.channelCount == 1, !p.isInterleaved,
                          file.length == nativeLength, nativeLength > 0 else { return false }
                    source = NativeSource(id:UUID(),trackID:original.trackID,file:file)
                    sources[url] = source
                    lengths[source.id] = nativeLength
                }
                graph.append(.init(sourceID:source.id,lane:lane.trackID,source:sl..<sh,target:tl..<th))
            }
        }
        guard let plan = ExactWAVTimeline(duration:frames,segments:graph,sourceLengths:lengths)
        else { return false }
        var stream: ExactWAVTimelineStream
        do { stream = try ExactWAVTimelineStream(graph:plan,preserve:pitch == .spectral) }
        catch PitchPreservingPCMStream.Failure.shortIsland { return false }
        let files = Dictionary(uniqueKeysWithValues:sources.values.map { ($0.id,$0.file) })
        try await TimelinePCMExport.encodeExactPCM(frameCount:frames,to:destination) { range in
            try Task.checkCancellation()
            return try stream.render(range) { id, span in
                guard let file = files[id], let buffer = AVAudioPCMBuffer(pcmFormat:file.processingFormat,
                    frameCapacity:AVAudioFrameCount(span.count)) else {
                    throw PitchPreservingPCMStream.Failure.incompleteSource
                }
                file.framePosition = span.lowerBound
                try file.read(into:buffer,frameCount:AVAudioFrameCount(span.count))
                guard Int(buffer.frameLength) == span.count, file.framePosition == span.upperBound,
                      let plane = buffer.floatChannelData?[0] else {
                    throw PitchPreservingPCMStream.Failure.incompleteSource
                }
                return Array(UnsafeBufferPointer(start:plane,count:span.count))
            }
        }
        guard stream.cursor == frames else {
            try? FileManager.default.removeItem(at:destination)
            throw PitchPreservingPCMStream.Failure.invalidState
        }
        return true
    }
}
