// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreTransferable
import Darwin
import UniformTypeIdentifiers
import EditingCore

enum AudioFileIssue: LocalizedError {
    case unsupported, noTrack, writeFailed, verification, tooLarge, invalidSource, busy
    var errorDescription: String? {
        switch self {
        case .unsupported: proText("This track cannot be copied in the selected format. Choose another available format or track.")
        case .noTrack: proText("No audio track was found in the original video.")
        case .writeFailed: proText("The file could not be written. Check available storage and try again.")
        case .verification: proText("The audio did not match the source. No file was published.")
        case .tooLarge: proText("This audio file exceeds the 2 GiB limit.")
        case .invalidSource: proText("The local video is missing or has changed. Reopen the original.")
        case .busy: proText("Another audio file is being prepared. Try again when it finishes.")
        }
    }
}

struct AudioFileSource: Sendable {
    struct Choice: Identifiable, Sendable {
        let id: CMPersistentTrackID
        let ordinal: Int
        let language: String?
        let plan: AudioFilePlan?
    }
    let url: URL
    let identity: EvidenceCache.Key
    let tracks: [Choice]

    var isCurrent: Bool {
        EvidenceCache.key(for: url, assetID: identity.assetID, startTicks: 0, durationTicks: 1) == identity
    }

    static func read(_ original: MediaAsset) async throws -> Self {
        guard original.kind == .video, let url = try? await MediaPipeline.mediaURL(for: original),
              let stamp = EvidenceCache.key(for: url, assetID: original.id, startTicks: 0, durationTicks: 1),
              let attributes = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]),
              attributes.isUbiquitousItem != true else { throw AudioFileIssue.invalidSource }
        try Task.checkCancellation()
        let media = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let protected = try await media.load(.hasProtectedContent)
        let video = try await media.loadTracks(withMediaType: .video)
        guard !protected, !video.isEmpty else { throw AudioFileIssue.unsupported }
        let audio = try await media.loadTracks(withMediaType: .audio)
        guard !audio.isEmpty else { throw AudioFileIssue.noTrack }
        guard audio.count <= AudioFilePlan.maximumTracks else { throw AudioFileIssue.unsupported }
        var seen = Set<CMPersistentTrackID>()
        var choices: [Choice] = []
        for (index, track) in audio.enumerated() {
            try Task.checkCancellation()
            let id = track.trackID
            guard id != kCMPersistentTrackID_Invalid, seen.insert(id).inserted else { throw AudioFileIssue.invalidSource }
            let language = try? await track.load(.extendedLanguageTag)
            let plan = try? await describe(track, source: original.id, ordinal: index + 1)
            choices.append(Choice(id: id, ordinal: index + 1, language: language, plan: plan))
        }
        try Task.checkCancellation()
        let result = AudioFileSource(url: url, identity: stamp, tracks: choices)
        guard result.isCurrent else { throw AudioFileIssue.invalidSource }
        return result
    }

    private static func describe(_ track: AVAssetTrack, source: UUID, ordinal: Int) async throws -> AudioFilePlan? {
        let descriptions = try await track.load(.formatDescriptions)
        let range = try await track.load(.timeRange)
        guard descriptions.count == 1, let description = descriptions.first,
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              range.isValid, range.duration.isNumeric else { return nil }
        let codec: AudioFilePlan.Codec
        switch format.mFormatID {
        case kAudioFormatMPEG4AAC where format.mFormatFlags == 0 || format.mFormatFlags == 2: codec = .aac
        case kAudioFormatAppleLossless: codec = .alac
        default: codec = .other
        }
        return AudioFilePlan(sourceID: source, trackID: track.trackID, ordinal: ordinal,
                             codec: codec, channels: format.mChannelsPerFrame,
                             sampleRate: format.mSampleRate, seconds: range.duration.seconds,
                             floatCompatible: AudioWaveCopy.supportsFloat(format))
    }
}

/// A checked, immutable share result. Only the generated audio can ever be
/// transferred. A file provider receives a copy, never write access to it.
struct SharedAudioFile: Transferable, Sendable {
    let url: URL
    // Only source copies have a track plan. A rendered clip is derived
    // from the canonical composition and carries its own actual duration.
    let plan: AudioFilePlan?
    let format: AudioFilePlan.Format
    let payload: Int64?
    let seconds: Double
    fileprivate let lease: Lease
    var bytes: Int64 { lease.stamp.size }
    var isCurrent: Bool { lease.directory.matches && Stamp(url) == lease.stamp }

    /// A conversion has no source track packet-copy claim. This value only
    /// provides the already checked container to Files, drag and ShareLink.
    static func converted(_ result: SoundConversionPlan.Output, url: URL,
                          owner: AudioShareDirectory) throws -> SharedAudioFile {
        guard owner.matches, url.deletingLastPathComponent().path == owner.url.path,
              url.pathExtension == result.format.fileExtension, let stamp = Stamp(url),
              result.bytes == stamp.size, result.bytes <= SoundConversionPlan.maximumFileBytes,
              result.duration.isFinite, result.duration > 0 else { throw SoundConversionPlan.Issue.verification }
        return SharedAudioFile(url: url, plan: nil, format: result.format.fileExtension == "wav" ? .wave : .packets,
                               payload: nil, seconds: result.duration, lease: Lease(owner, url, stamp))
    }

    /// The preview, transfer, library import and any other window can retain
    /// the same checked output. Only retire it after the last owner releases it.
    fileprivate final class Lease: Sendable {
        let directory: AudioShareDirectory
        let url: URL
        let stamp: Stamp

        init(_ directory: AudioShareDirectory, _ url: URL, _ stamp: Stamp) {
            self.directory = directory
            self.url = url
            self.stamp = stamp
        }

        deinit {
            // Give an already handed-off provider time to open its copy.
            // Never scan tmp, remove a replacement or follow a linked file.
            let (folder, file, expected) = (directory, url, stamp)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60) {
                guard folder.matches, Stamp(file) == expected else { return }
                folder.discardUnpublished(file)
            }
        }
    }
    private static let waveType = UTType(filenameExtension: "wav", conformingTo: .audio) ?? .audio
    var contentType: UTType { format == .wave ? Self.waveType : .mpeg4Audio }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Audio) { (item: SharedAudioFile) in
            try item.transfer(.packets)
        }
        .exportingCondition { $0.format == .packets }
        .suggestedFileName { $0.url.lastPathComponent }
        FileRepresentation(exportedContentType: Self.waveType) { (item: SharedAudioFile) in
            try item.transfer(.wave)
        }
        .exportingCondition { $0.format == .wave }
        .suggestedFileName { $0.url.lastPathComponent }
    }

    fileprivate func transfer(_ requested: AudioFilePlan.Format) throws -> SentTransferredFile {
        guard requested == format, isCurrent else { throw AudioFileIssue.verification }
        return SentTransferredFile(url, allowAccessingOriginalFile: false)
    }

    fileprivate struct Stamp: Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let size, seconds, nanos, changedSeconds, changedNanos: Int64
        init?(_ url: URL) {
            var info = stat()
            guard url.isFileURL, url.resolvingSymlinksInPath().path == url.path,
                  Darwin.lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_nlink == 1, info.st_size > 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = Int64(info.st_mtimespec.tv_sec)
            nanos = Int64(info.st_mtimespec.tv_nsec)
            changedSeconds = Int64(info.st_ctimespec.tv_sec)
            changedNanos = Int64(info.st_ctimespec.tv_nsec)
        }
    }
}

struct ClipMixFile: Identifiable, Sendable {
    let id = UUID()
    let asset: MediaAsset
    let clip: Clip
    let gainPercent: Int
    let fadeIn: Int64
    let fadeOut: Int64
    let changed: Bool
}

/// Serialize expensive work across windows, including cancellation cleanup.
/// No decoder, project or captured player is kept after a request.
actor AudioFileService {
    static let shared = AudioFileService()
    private var running = false
    private var recent: [(EvidenceCache.Key, SharedAudioFile)] = []

    func render(_ request: ClipMixFile, progress: @escaping @Sendable (Double) -> Void) async throws -> SharedAudioFile {
        try Task.checkCancellation()
        guard !running else { throw AudioFileIssue.busy }
        running = true
        defer { running = false }
        let directory = try AudioShareDirectory()
        let url = directory.url.appendingPathComponent("Angel-Clip.wav")
        var published = false
        defer { if !published { directory.discardUnpublished(url) } }
        let payload = try await ClipAudioRender.write(
            asset: request.asset, clip: request.clip, gainPercent: request.gainPercent,
            fadeIn: request.fadeIn, fadeOut: request.fadeOut, changed: request.changed,
            destination: url, progress: progress
        )
        try Task.checkCancellation()
        let audio = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let actual = try await audio.load(.duration)
        guard actual.isNumeric, actual > .zero, actual.seconds.isFinite,
              CMTimeCompare(actual, CMTime(value: request.clip.timelineDurationTicks,
                                           timescale: Project.timescale)) == 0,
              directory.matches, let stamp = SharedAudioFile.Stamp(url),
              payload > 0, payload < stamp.size, stamp.size <= AudioFilePlan.maximumFileBytes
        else { throw ClipAudioIssue.verification }
        let item = SharedAudioFile(url: url, plan: nil, format: .wave, payload: payload,
                                   seconds: actual.seconds, lease: .init(directory, url, stamp))
        try Task.checkCancellation()
        published = true
        return item
    }

    func make(_ plan: AudioFilePlan, from source: AudioFileSource, as format: AudioFilePlan.Format,
              progress: @escaping @Sendable (Double) -> Void) async throws -> SharedAudioFile {
        try Task.checkCancellation()
        guard source.identity.assetID == plan.sourceID, source.isCurrent,
              source.tracks.contains(where: { $0.plan == plan }) else { throw AudioFileIssue.invalidSource }
        guard plan.formats.contains(format) else { throw AudioFileIssue.unsupported }
        if let (_, result) = recent.first(where: { key, output in
            key == source.identity && output.plan == plan && output.format == format && output.isCurrent
        }) { return result }
        guard !running else { throw AudioFileIssue.busy }
        running = true
        defer { running = false }

        let directory = try AudioShareDirectory()
        let url = directory.url.appendingPathComponent(plan.filename(for: format))
        var published = false
        defer { if !published { directory.discardUnpublished(url) } }
        let payload: Int64
        switch format {
        case .packets:
            payload = try await AudioPacketCopy.write(source: source.url, trackID: plan.trackID,
                                                      destination: url, progress: progress)
        case .wave:
            payload = try await AudioWaveCopy.write(source: source.url, trackID: plan.trackID,
                                                    destination: url, progress: progress)
        }
        try Task.checkCancellation()
        guard source.isCurrent else { throw AudioFileIssue.invalidSource }
        guard directory.matches, let stamp = SharedAudioFile.Stamp(url) else { throw AudioFileIssue.verification }
        guard stamp.size <= AudioFilePlan.maximumFileBytes else { throw AudioFileIssue.tooLarge }
        guard plan.permits(format, payload: payload, fileBytes: stamp.size) else { throw AudioFileIssue.verification }
        let audio = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let actual = try await audio.load(.duration)
        guard actual.isNumeric, actual > .zero, actual.seconds.isFinite,
              source.isCurrent, SharedAudioFile.Stamp(url) == stamp else { throw AudioFileIssue.verification }
        let output = SharedAudioFile(url: url, plan: plan, format: format, payload: payload,
                                     seconds: actual.seconds, lease: .init(directory, url, stamp))
        try Task.checkCancellation()
        published = true
        // Bound both the entry count and retained file bytes. Large outputs
        // live only while a sheet/provider owns them, like rendered WAV files.
        let limit: Int64 = 64 * 1_024 * 1_024
        recent.removeAll { !$0.1.isCurrent }
        if output.bytes <= limit {
            recent.insert((source.identity, output), at: 0)
            while recent.count > 16 || recent.reduce(Int64.zero, { $0 + $1.1.bytes }) > limit {
                recent.removeLast()
            }
        }
        return output
    }
}

/// A unique private child under the system temporary directory. Pin its
/// descriptor so error cleanup can never traverse a replacement directory.
final class AudioShareDirectory: @unchecked Sendable {
    let url: URL
    private let fd: Int32

    init() throws {
        let root = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let child = root.appendingPathComponent("Angel-Audio-" + UUID().uuidString, isDirectory: true)
        guard Darwin.mkdir(child.path, 0o700) == 0 else { throw AudioFileIssue.writeFailed }
        let descriptor = Darwin.open(child.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw AudioFileIssue.writeFailed }
        fd = descriptor
        url = child
    }

    deinit { Darwin.close(fd) }

    var matches: Bool {
        var pinned = stat(), path = stat()
        return Darwin.fstat(fd, &pinned) == 0 && Darwin.lstat(url.path, &path) == 0
            && pinned.st_ino == path.st_ino && pinned.st_dev == path.st_dev
    }

    func discardEmptyFolder() {
        if matches { _ = Darwin.rmdir(url.path) }
    }

    func discardUnpublished(_ file: URL) {
        guard file.deletingLastPathComponent().path == url.path, matches else { return }
        _ = Darwin.unlinkat(fd, file.lastPathComponent, 0)
        if matches { _ = Darwin.rmdir(url.path) }
    }
}
