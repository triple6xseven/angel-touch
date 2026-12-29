// SPDX-License-Identifier: MIT
import Foundation
import Darwin
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

extension SoundShelfStorage {
    struct Receipt {
        let bytes: Int64
        let digest: Data
    }

    /// Keep a security scope and coordinated read only while obtaining the
    /// independent copy. Never keep a bookmark to the user's original.
    static func importFile(_ source: URL, to output: FileHandle, remaining: Int64) async throws -> Receipt {
        try Task.checkCancellation()
        guard local(source) else { throw Issue.unavailable }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let properties = try source.resourceValues(forKeys: [
            .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ])
        guard properties.isSymbolicLink != true else { throw Issue.unavailable }
        if properties.isUbiquitousItem == true {
            guard properties.ubiquitousItemDownloadingStatus == .current ||
                    properties.ubiquitousItemDownloadingStatus == .downloaded else { throw Issue.unavailable }
        }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            var failure: NSError?
            var result: Result<Receipt, Error>?
            coordinator.coordinate(readingItemAt: source, options: [], error: &failure) { url in
                result = Result {
                    try Task.checkCancellation()
                    var initial = stat()
                    guard local(url), Darwin.lstat(url.path, &initial) == 0,
                          regular(initial), initial.st_size > 0 else { throw Issue.unavailable }
                    guard initial.st_size <= SoundShelf.maximumFileBytes else { throw Issue.tooLarge }
                    guard initial.st_size <= remaining else { throw Issue.full }
                    let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
                    guard fd >= 0 else { throw Issue.unavailable }
                    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    defer { try? input.close() }
                    var opened = stat(), current = stat()
                    guard Darwin.fstat(fd, &opened) == 0, same(opened, initial), regular(opened)
                    else { throw Issue.unavailable }
                    let digest = try hash(input, size: opened.st_size, copyingTo: output)
                    guard Darwin.lstat(url.path, &current) == 0, same(initial, current), regular(current)
                    else { throw Issue.unavailable }
                    do { try output.synchronize() } catch { throw Issue.writeFailed }
                    return Receipt(bytes: opened.st_size, digest: digest)
                }
            }
            try Task.checkCancellation()
            guard failure == nil, let result else { throw Issue.unavailable }
            return try result.get()
        }, onCancel: { coordinator.cancel() })
    }

    /// The decoder has access only to the staged file. Reject external media
    /// references and containers with a movie or multiple soundtracks.
    static func validateAudio(_ url: URL) async throws -> Double {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        do {
            return try await withTaskCancellationHandler(operation: {
                let protected = try await asset.load(.hasProtectedContent)
                guard !protected, try await asset.load(.isReadable) else { throw Issue.unsupported }
                let tracks = try await asset.load(.tracks)
                let audio = tracks.filter { $0.mediaType == .audio }
                guard audio.count == 1, let track = audio.first, !tracks.contains(where: { $0.mediaType == .video })
                else { throw Issue.unsupported }
                let duration = try await track.load(.timeRange).duration
                let formats = try await track.load(.formatDescriptions)
                guard duration.isNumeric, duration > .zero, duration.seconds <= 7 * 86_400,
                      formats.count == 1, let format = formats.first,
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      (1...8).contains(asbd.mChannelsPerFrame),
                      (1...384_000).contains(asbd.mSampleRate) else { throw Issue.unsupported }
                let budget = Int64(ceil(duration.seconds * asbd.mSampleRate)) + 131_072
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
                guard reader.canAdd(output) else { throw Issue.unsupported }
                reader.add(output)
                try await withTaskCancellationHandler(operation: {
                    try Task.checkCancellation()
                    guard reader.startReading() else { throw Issue.unsupported }
                    defer { if reader.status == .reading { reader.cancelReading() } }
                    // Decode to EOF without retaining PCM. This is validation
                    // only. Playback and reuse get the original encoded bytes.
                    var frames: Int64 = 0
                    var empty = 0
                    while true {
                        try Task.checkCancellation()
                        let more = try autoreleasepool {
                            guard let sample = output.copyNextSampleBuffer() else { return false }
                            let count = CMSampleBufferGetNumSamples(sample)
                            if count == 0 {
                                empty += 1
                                guard empty <= 64 else { throw Issue.unsupported }
                                return true
                            }
                            guard (1...4_194_304).contains(count), Int64(count) <= budget - frames,
                                  CMSampleBufferDataIsReady(sample),
                                  let block = CMSampleBufferGetDataBuffer(sample),
                                  CMBlockBufferGetDataLength(block) >= count * 2,
                                  let description = CMSampleBufferGetFormatDescription(sample),
                                  let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                                  pcm.mFormatID == kAudioFormatLinearPCM, pcm.mBitsPerChannel == 16,
                                  (1...8).contains(pcm.mChannelsPerFrame),
                                  CMBlockBufferGetDataLength(block) >= count * 2 * Int(pcm.mChannelsPerFrame)
                            else { throw Issue.unsupported }
                            frames += Int64(count)
                            return true
                        }
                        if !more { break }
                    }
                    // EOF may arrive before the reader posts completion.
                    for _ in 0..<200 {
                        if reader.status != .reading { break }
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    try Task.checkCancellation()
                    guard frames > 0, reader.status == .completed else { throw Issue.unsupported }
                }, onCancel: {
                    if reader.status == .reading { reader.cancelReading() }
                })
                return duration.seconds
            }, onCancel: { asset.cancelLoading() })
        } catch {
            try Task.checkCancellation()
            throw Issue.unsupported
        }
    }
}
