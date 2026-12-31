// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import Darwin
import CryptoKit
import EditingCore

/// The fixture uses fresh synthetic files and its own temporary catalogues.
/// No project import or access to the user's sound library is required.
@MainActor
enum SoundTagProof {
    private typealias Failure = MediaDetailsProof.Failure

    static func run() async throws -> String {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("Sound-Tags-Test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let wav = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: wav) }
        let m4a = scratch.appendingPathComponent("Source.m4a")
        guard let aac = Data(base64Encoded: MediaDetailsSamples.m4a, options: .ignoreUnknownCharacters) else {
            throw Failure("Invalid synthetic M4A")
        }
        try aac.write(to: m4a, options: .withoutOverwriting)
        var step = "WAV"
        do {
            try await roundTrip(wav, format: .wave, root: scratch.appendingPathComponent("Wave", isDirectory: true))
            step = "M4A"
            try await roundTrip(m4a, format: .movie, root: scratch.appendingPathComponent("Movie", isDirectory: true))
            step = "read-only WAV"
            try await readOnly(wav, in: scratch)
            try Task.checkCancellation()
            return "Sound tags verified · WAV + M4A · SHA-256 and decoded PCM · restart · stale edits · read-only WAV"
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure("Sound tags \(step) — \(error.localizedDescription) [\(String(reflecting: error))]")
        }
    }

    private static func digest(_ url: URL) throws -> Data {
        Data(SHA256.hash(data: try Data(contentsOf: url)))
    }

    private static func roundTrip(_ url: URL, format: MediaTagFormat, root: URL) async throws {
        let service = MediaDetailsService.shared
        let store = SoundShelfStore(root: root)
        let hash = try digest(url)
        let pcm = try await MediaDetailsProof.streams(url)
        let imported = try await store.add(url, title: "Библиотека")
        let source = try await store.update(imported, title: imported.title, tags: ["FX", "Тест"], favorite: true)
        let original = try await service.inspect(.library(source, store))
        guard source.title == "Библиотека", source.tags == ["FX", "Тест"], source.favorite,
              original.url != url, original.current, original.format == format, let old = original.fields,
              old.title == (format == .wave ? "" : "TITLE"), source.digest == hash,
              try digest(original.url) == hash, pcm.count == 1, try await MediaDetailsProof.streams(original.url) == pcm
        else { throw Failure("The original, its labels or its decoded samples changed on import") }

        let fields = MediaTagFields(title: "Дубль 2", artist: "Лина", album: "Сцена 1", genre: "FX",
                                    date: "2026", comment: "日本語", copyright: "")
        let copy = try await service.makeCopy(of: original, fields: fields)
        let revisedHash = try digest(copy.url)
        guard copy.current, copy.url != original.url, copy.url.pathExtension == url.pathExtension,
              revisedHash != hash, try await MediaDetailsProof.streams(copy.url) == pcm
        else { throw Failure("Missing tag edit or changed PCM") }
        let saved = try await store.add(copy.url, title: "Моя копия", validating: { copy.current })
        guard saved.id != source.id, saved.title == "Моя копия", saved.tags.isEmpty, !saved.favorite,
              saved.digest == revisedHash, saved.bytes == copy.bytes, copy.current else {
            throw Failure("Embedded metadata and library labels were mixed up")
        }
        do {
            _ = try await store.add(copy.url, title: "Duplicate", validating: { copy.current })
            throw Failure("A duplicate recording was published")
        } catch SoundShelf.Issue.duplicate {}

        let second = SoundShelfStore(root: root)
        let entries = try await second.list()
        let reopened = try await service.inspect(.library(saved, second))
        let untouched = try await service.inspect(.library(source, second))
        guard entries.count == 2, entries.contains(source), entries.contains(saved), reopened.current,
              reopened.fields == fields, reopened.url != copy.url, reopened.url != original.url,
              try digest(reopened.url) == revisedHash, try await MediaDetailsProof.streams(reopened.url) == pcm,
              untouched.fields == old, untouched.current, try digest(untouched.url) == hash else {
            throw Failure("Reopening lost a sound, its original bytes or its embedded tags")
        }

        // A different window changes a shelf label, then restores it. A file
        // fingerprint alone cannot distinguish the two catalogue revisions.
        let renamed = try await second.update(source, title: "Other", tags: source.tags, favorite: source.favorite)
        let restored = try await second.update(renamed, title: source.title, tags: source.tags, favorite: source.favorite)
        guard restored.revision != source.revision, restored.digest == hash else { throw Failure("Revision lost") }
        try await rejectStale(original, fields: fields, name: "rename back")
        try await store.remove(saved)
        try await rejectStale(reopened, fields: old, name: "removal")
        let active = try await service.inspect(.library(restored, store))
        try await replacement(active, fields: fields, store: store)
        guard try await second.list() == [restored], active.current, active.fields == old,
              try digest(active.url) == hash, try digest(url) == hash, try digest(copy.url) == revisedHash
        else { throw Failure("Stale edits changed the catalogue or an original") }
    }

    private static func rejectStale(_ source: MediaDetailsSource, fields: MediaTagFields, name: String) async throws {
        do {
            _ = try await MediaDetailsService.shared.makeCopy(of: source, fields: fields)
            throw Failure("Accepted stale tags after \(name)")
        } catch MediaDetailsIssue.changed {}
    }

    /// Swap only the fixture's unpublished file after staging. Even identical
    /// valid media with a new inode must invalidate the pending receipt.
    private final class Swap: @unchecked Sendable {
        private let lock = NSLock()
        private var checks = 0

        func valid(_ file: TaggedMediaFile, bytes: Data) -> Bool {
            lock.withLock {
                checks += 1
                if checks == 3 {
                    do { try bytes.write(to: file.url, options: .atomic) }
                    catch { return false }
                }
                return file.current
            }
        }
    }

    private static func replacement(_ source: MediaDetailsSource, fields: MediaTagFields,
                                    store: SoundShelfStore) async throws {
        let file = try await MediaDetailsService.shared.makeCopy(of: source, fields: fields)
        let bytes = try Data(contentsOf: file.url)
        let swap = Swap()
        do {
            _ = try await store.add(file.url, title: "Race", validating: { swap.valid(file, bytes: bytes) })
            throw Failure("A replaced file was admitted")
        } catch SoundShelf.Issue.unavailable {}
        guard !file.current, try Data(contentsOf: file.url) == bytes else {
            throw Failure("Replacement did not invalidate the verified file")
        }
        try FileManager.default.removeItem(at: file.url)
        // Only remove the now empty folder. Other files are never part of this fixture.
        guard Darwin.rmdir(file.url.deletingLastPathComponent().path) == 0 else {
            throw Failure("Could not retire the temporary fixture folder")
        }
    }

    private static func readOnly(_ wav: URL, in scratch: URL) async throws {
        // A valid WAV explicitly declaring Windows-1252 in CSET is readable,
        // but writing a UTF-8 INFO value into that namespace would be unsafe.
        var data = try Data(contentsOf: wav)
        guard data.count == 192_044 else { throw Failure("Unexpected WAV fixture") }
        data.append(contentsOf: "CSET".utf8)
        data.append(contentsOf: [8, 0, 0, 0, 0xE4, 4, 0, 0, 0, 0, 0, 0])
        data.append(contentsOf: "LIST".utf8)
        data.append(contentsOf: [20, 0, 0, 0])
        data.append(contentsOf: "INFOINAM".utf8)
        data.append(contentsOf: [7, 0, 0, 0])
        data.append(contentsOf: "Legacy".utf8)
        data.append(contentsOf: [0, 0])
        var size = UInt32(data.count - 8).littleEndian
        withUnsafeBytes(of: &size) { data.replaceSubrange(4..<8, with: $0) }
        let url = scratch.appendingPathComponent("Legacy.wav")
        try data.write(to: url, options: .withoutOverwriting)
        let store = SoundShelfStore(root: scratch.appendingPathComponent("ReadOnly", isDirectory: true))
        let item = try await store.add(url)
        let original = try await MediaDetailsService.shared.inspect(.library(item, store))
        let pcm = try await MediaDetailsProof.streams(wav)
        guard original.current, original.format == .wave, original.fields == nil, try digest(url) == item.digest,
              try await MediaDetailsProof.streams(original.url) == pcm else { throw Failure("Read-only WAV probe") }
        do {
            _ = try await MediaDetailsService.shared.makeCopy(of: original, fields: .init(title: "Updated"))
            throw Failure("A read-only WAV was edited")
        } catch MediaDetailsIssue.unsupported {}
        guard try await store.list() == [item], try digest(original.url) == item.digest,
              try Data(contentsOf: url) == data else { throw Failure("Read-only files changed") }
    }
}
#endif
