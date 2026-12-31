// SPDX-License-Identifier: MIT
import CoreTransferable
import Darwin
import Foundation
import UniformTypeIdentifiers
import EditingCore

func tagText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "MediaDetails", bundle: .main, value: key, comment: "")
}

func tagFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: tagText(key), locale: Locale.current, arguments: arguments)
}

enum MediaDetailsIssue: LocalizedError {
    case unavailable, changed, unsupported, busy, verification, storage
    var errorDescription: String? {
        switch self {
        case .unavailable: tagText("This local original could not be read.")
        case .changed: tagText("The original changed. Reopen media details.")
        case .unsupported: tagText("These tags cannot be written to this file.")
        case .busy: tagText("Another copy is being checked. Try again shortly.")
        case .verification: tagText("Could not verify the new copy. No file was shared.")
        case .storage: tagText("Could not create a copy. Check storage and file compatibility.")
        }
    }
}

/// Keep library revisions separate from immutable project-original identities.
enum MediaDetailsOrigin: Sendable {
    case project(MediaAsset)
    case library(SoundShelf.Item, SoundShelfStore)

    var kind: MediaAsset.Kind {
        switch self {
        case .project(let asset): asset.kind
        case .library: .audio
        }
    }

    var name: String {
        switch self {
        case .project(let asset): asset.filename
        case .library(let item, _): item.title
        }
    }

    var libraryLabel: String {
        switch self {
        case .project(let asset): (asset.filename as NSString).deletingPathExtension
        case .library(let item, _): item.title
        }
    }
}

struct MediaDetailsSource: Sendable {
    enum Identity: Sendable {
        case project(EvidenceCache.Key)
        case library(SoundConversionFile)

        var bytes: Int64 {
            switch self {
            case .project(let stamp): stamp.bytes
            case .library(let file): file.bytes
            }
        }
    }

    let url: URL
    let origin: MediaDetailsOrigin
    let identity: Identity
    let probe: MediaDetailsProbe
    let format: MediaTagFormat?
    let fields: MediaTagFields?

    /// Synchronous file check. Library record identity is checked separately
    /// after every asynchronous probe and before a result leaves the service.
    var current: Bool {
        switch (origin, identity) {
        case (.project(let asset), .project(let key)):
            return EvidenceCache.key(for: url, assetID: asset.id, startTicks: 0, durationTicks: 1) == key
        case (.library, .library(let file)):
            do { try file.check(); return file.url == url }
            catch { return false }
        default: return false
        }
    }

    func validate() async throws {
        try Task.checkCancellation()
        if case .library(let item, let store) = origin {
            do {
                guard try await store.conversionSource(item) == url else { throw MediaDetailsIssue.changed }
            } catch SoundShelf.Issue.busy {
                throw MediaDetailsIssue.busy
            } catch {
                try Task.checkCancellation()
                throw MediaDetailsIssue.changed
            }
        }
        try Task.checkCancellation()
        guard current else { throw MediaDetailsIssue.changed }
    }
}

extension MediaTagFormat {
    var namespace: String {
        switch self {
        case .jpeg: "IPTC · IIM"
        case .movie: "MP4 · ilst"
        case .wave: "WAVE · INFO"
        }
    }

    fileprivate func read(_ url: URL) throws -> MediaTagFields {
        switch self {
        case .jpeg: try JPEGInfoTags.read(from: url)
        case .movie: try MovieInfoTags.read(from: url)
        case .wave: try WaveInfoTags.read(from: url)
        }
    }

    fileprivate func copy(_ source: URL, to url: URL, fields: MediaTagFields) throws {
        switch self {
        case .jpeg: try JPEGInfoTags.copy(from: source, to: url, applying: fields)
        case .movie: try MovieInfoTags.copy(from: source, to: url, applying: fields)
        case .wave: try WaveInfoTags.copy(from: source, to: url, applying: fields)
        }
    }
}

/// Reads staged originals and independently verified library recordings.
/// No provider, network fallback, or edits to the source file.
actor MediaDetailsService {
    static let shared = MediaDetailsService()
    private var running = false

    func inspect(_ original: MediaAsset) async throws -> MediaDetailsSource {
        try await inspect(.project(original))
    }

    func inspect(_ origin: MediaDetailsOrigin) async throws -> MediaDetailsSource {
        try Task.checkCancellation()
        let url: URL
        let identity: MediaDetailsSource.Identity
        switch origin {
        case .project(let original):
            guard let local = try? await MediaPipeline.mediaURL(for: original),
                  let stamp = EvidenceCache.key(for: local, assetID: original.id, startTicks: 0, durationTicks: 1),
                  let attributes = try? local.resourceValues(forKeys: [.isUbiquitousItemKey]),
                  attributes.isUbiquitousItem != true else { throw MediaDetailsIssue.unavailable }
            url = local
            identity = .project(stamp)
        case .library(let item, let store):
            do {
                url = try await store.conversionSource(item)
                let file = try SoundConversionFile(url, failure: .invalidSource)
                try file.checkSource(item)
                identity = .library(file)
            } catch SoundShelf.Issue.busy {
                throw MediaDetailsIssue.busy
            } catch {
                try Task.checkCancellation()
                throw MediaDetailsIssue.changed
            }
        }
        try Task.checkCancellation()
        let info = try await MediaDetailsProbe.read(url: url, kind: origin.kind)
        try Task.checkCancellation()
        let format = MediaTagFormat(filename: url.lastPathComponent, kind: origin.kind)
        let fields = format.flatMap { try? $0.read(url) }
        let item = MediaDetailsSource(url: url, origin: origin, identity: identity, probe: info,
                                      format: format, fields: fields)
        try await item.validate()
        return item
    }

    func makeCopy(of item: MediaDetailsSource, fields: MediaTagFields) async throws -> TaggedMediaFile {
        try Task.checkCancellation()
        guard !running else { throw MediaDetailsIssue.busy }
        running = true
        defer { running = false }
        guard let format = item.format, let old = item.fields, old != fields,
              fields.invalidFields(in: format).isEmpty else { throw MediaDetailsIssue.unsupported }
        try await item.validate()
        guard try format.read(item.url) == old else { throw MediaDetailsIssue.changed }
        let directory = try AudioShareDirectory()
        let kind: TaggedMediaFile.Kind
        switch format {
        case .jpeg: kind = .photo
        case .movie: kind = item.origin.kind == .video ? .movie : .audio
        case .wave: kind = .wave
        }
        let url = directory.url.appendingPathComponent("Angel-Tags." + kind.rawValue)
        var published = false
        var output: TaggedMediaFile.Stamp?
        defer {
            if !published, directory.matches {
                if let output, TaggedMediaFile.Stamp(url) == output { directory.discardUnpublished(url) }
                else { _ = Darwin.rmdir(directory.url.path) }
            }
        }
        try format.copy(item.url, to: url, fields: fields)
        guard directory.matches, let check = TaggedMediaFile.Stamp(url) else { throw MediaDetailsIssue.verification }
        output = check
        try Task.checkCancellation()
        let updated = try await MediaDetailsProbe.read(url: url, kind: item.origin.kind)
        guard updated.identity == item.probe.identity,
              try format.read(url) == fields, check == TaggedMediaFile.Stamp(url), directory.matches
        else { throw MediaDetailsIssue.verification }
        try await item.validate()
        guard directory.matches, check == TaggedMediaFile.Stamp(url) else { throw MediaDetailsIssue.verification }
        let receipt = TaggedMediaFile(kind: kind, url: url, lease: .init(directory, url, check))
        published = true
        return receipt
    }
}

/// Transfer only a verified temporary result. Share extensions receive a copy.
struct TaggedMediaFile: Transferable, Sendable {
    enum Kind: String, Sendable {
        case photo = "jpg", movie = "mp4", audio = "m4a", wave = "wav"
    }

    fileprivate struct Stamp: Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let size, seconds, nanos, change, changeNanos: Int64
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
            change = Int64(info.st_ctimespec.tv_sec)
            changeNanos = Int64(info.st_ctimespec.tv_nsec)
        }
    }

    fileprivate final class Lease: Sendable {
        let directory: AudioShareDirectory
        let file: URL
        let stamp: Stamp

        init(_ directory: AudioShareDirectory, _ file: URL, _ stamp: Stamp) {
            self.directory = directory
            self.file = file
            self.stamp = stamp
        }

        deinit {
            let (folder, url, initial) = (directory, file, stamp)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60) {
                guard folder.matches, Stamp(url) == initial else { return }
                folder.discardUnpublished(url)
            }
        }
    }

    let kind: Kind
    let url: URL
    fileprivate let lease: Lease
    var current: Bool { lease.directory.matches && Stamp(url) == lease.stamp }
    var bytes: Int64 { lease.stamp.size }
    private static let waveType = UTType(filenameExtension: "wav", conformingTo: .audio) ?? .audio

    var contentType: UTType {
        switch kind {
        case .photo: .jpeg
        case .movie: .mpeg4Movie
        case .audio: .mpeg4Audio
        case .wave: Self.waveType
        }
    }

    private func transfer(_ requested: Kind) throws -> SentTransferredFile {
        guard requested == kind, current else { throw MediaDetailsIssue.verification }
        return SentTransferredFile(url, allowAccessingOriginalFile: false)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .jpeg) { (item: Self) in try item.transfer(.photo) }
            .exportingCondition { $0.kind == .photo }.suggestedFileName { $0.url.lastPathComponent }
        FileRepresentation(exportedContentType: .mpeg4Movie) { (item: Self) in try item.transfer(.movie) }
            .exportingCondition { $0.kind == .movie }.suggestedFileName { $0.url.lastPathComponent }
        FileRepresentation(exportedContentType: .mpeg4Audio) { (item: Self) in try item.transfer(.audio) }
            .exportingCondition { $0.kind == .audio }.suggestedFileName { $0.url.lastPathComponent }
        FileRepresentation(exportedContentType: Self.waveType) { (item: Self) in try item.transfer(.wave) }
            .exportingCondition { $0.kind == .wave }.suggestedFileName { $0.url.lastPathComponent }
    }
}
