// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import Darwin
import CryptoKit
@preconcurrency import AVFoundation
import EditingCore

/// A private, disposable shelf and a single uncommitted MediaPipeline import.
/// This fixture never opens the user's shelf or a saved project.
@MainActor
enum DebugSoundShelfSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        init(_ message: String) { detail = message }
        var errorDescription: String? { detail }
    }

    static func run() async throws -> String {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("Angel-Shelf-Check-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let source = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: source) }
        let bytes = try Data(contentsOf: source)
        guard bytes.count == 192_044 else { throw Failure("Expected a six-second diagnostic WAV, got \(bytes.count) bytes.") }
        let root = scratch.appendingPathComponent("Library", isDirectory: true)
        let store = SoundShelfStore(root: root)
        var step = "pre-cancelled import"
        do {
            try await cancellation(store, source: source)
            step = "same-size output replacement"
            try await guardedCopies(store, bytes: bytes)
            step = "staging the generated WAV"
            let first = try await store.add(source, title: "  Удар 🎙️  ")
            let file = try await store.url(for: first)
            guard first.title == "Удар 🎙️", !first.favorite, first.tags.isEmpty,
                  first.bytes == Int64(bytes.count), first.digest == Data(SHA256.hash(data: bytes)),
                  abs(first.duration - 6) <= 1.0 / 16_000,
                  first.filename == first.id.uuidString + ".wav", file.lastPathComponent == first.filename,
                  try Data(contentsOf: file) == bytes, try independent(source, file)
            else { throw Failure("Invalid shelf copy, duration \(first.duration), bytes \(first.bytes).") }

            step = "duplicate and invalid sound controls"
            let duplicate = scratch.appendingPathComponent("Different-name.wav")
            try bytes.write(to: duplicate, options: .withoutOverwriting)
            try await reject(.duplicate, "renamed copy") { _ = try await store.add(duplicate, title: "Other") }
            let bad = scratch.appendingPathComponent("Invalid.wav")
            try Data("No audio here".utf8).write(to: bad, options: .withoutOverwriting)
            try await reject(.unsupported, "invalid container") { _ = try await store.add(bad) }

            step = "reopen and metadata exchange"
            let reopened = SoundShelfStore(root: root)
            guard try await reopened.list() == [first], try await reopened.url(for: first) == file
            else { throw Failure("Restart did not preserve exactly one sound at its original path.") }
            let edited = try await reopened.update(first, title: "  Kick  ", tags: [" FX ", "fx", "Удар"], favorite: true)
            let current = SoundShelfStore(root: root)
            guard edited.id == first.id, edited.revision != first.revision, edited.digest == first.digest,
                  edited.favorite, edited.title == "Kick", edited.tags == ["FX", "Удар"],
                  try await current.list() == [edited], try await current.url(for: edited) == file
            else { throw Failure("Tags, favorite, revision or identity were lost after reopening.") }

            step = "stale window controls"
            try await reject(.stale, "old edit") {
                _ = try await store.update(first, title: "Stale", tags: [], favorite: false)
            }
            try await reject(.stale, "old removal") { try await store.remove(first) }
            try await reject(.stale, "old playback") { _ = try await store.url(for: first) }
            guard try await store.list() == [edited] else { throw Failure("A stale action changed the newer item.") }

            step = "independent project import and shelf removal"
            try await reuse(current, item: edited, bytes: bytes, root: root)
            step = "link and corruption controls"
            try await tamper(store, source: source, bytes: bytes, scratch: scratch, root: root)
            guard try Data(contentsOf: source) == bytes, try Data(contentsOf: duplicate) == bytes,
                  try await SoundShelfStore(root: root).list().isEmpty
            else { throw Failure("A selected original was changed, or a test item survived removal.") }
            try Task.checkCancellation()
            return "Shelf verified · \(bytes.count) WAV bytes · 3 stale copies blocked · restart · duplicate · stale edit and removal · links · corruption · cancellation · independent project copy"
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let symptom = (error as? Failure)?.detail ?? String(describing: error)
            throw Failure("Sound shelf failed during \(step): \(symptom)")
        }
    }

    private static func reject(_ reason: SoundShelf.Issue, _ name: String,
                               action: () async throws -> Void) async throws {
        do { try await action() }
        catch let issue as SoundShelf.Issue {
            guard issue == reason else { throw Failure("\(name) returned \(issue), expected \(reason).") }
            return
        }
        throw Failure("Unexpected success for \(name).")
    }

    /// A valid WAV with identical bytes can replace the temporary result
    /// after the button was shown. Test admission, staged read and final move.
    private final class Swap: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private let checkpoint: Int
        private let file: SharedAudioFile
        private let data: Data

        init(_ file: SharedAudioFile, data: Data, checkpoint: Int) {
            self.file = file
            self.data = data
            self.checkpoint = checkpoint
        }

        func check() -> Bool {
            lock.withLock {
                count += 1
                if count == checkpoint {
                    do { try data.write(to: file.url, options: .atomic) }
                    catch { return false }
                }
                return file.isCurrent
            }
        }
    }

    private static func guardedCopies(_ store: SoundShelfStore, bytes: Data) async throws {
        let size = Int64(bytes.count)
        let plan = try SoundConversionPlan(sampleRate: 16_000, channels: 1, frames: 96_000,
                                           sourceBytes: size, supported: [.wav16])
        let result = try plan.output(format: .wav16, sampleRate: 16_000, channels: 1,
                                     frames: 96_000, bytes: size)
        for checkpoint in 1...3 {
            let folder = try AudioShareDirectory()
            let url = folder.url.appendingPathComponent("Synthetic.wav")
            defer { folder.discardUnpublished(url) }
            try bytes.write(to: url, options: .withoutOverwriting)
            let file = try SharedAudioFile.converted(result, url: url, owner: folder)
            guard file.isCurrent else { throw Failure("Newly staged sound was unavailable.") }
            let swap = Swap(file, data: bytes, checkpoint: checkpoint)
            try await reject(.unavailable, "temporary WAV replacement \(checkpoint)") {
                _ = try await store.add(url, title: "Copy", validating: { swap.check() })
            }
            guard !file.isCurrent, try Data(contentsOf: url) == bytes, try await store.list().isEmpty else {
                throw Failure("Temporary WAV replacement \(checkpoint) changed the library or its source.")
            }
        }
    }

    private static func cancellation(_ store: SoundShelfStore, source: URL) async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.add(source)
        }
        do {
            _ = try await task.value
            throw Failure("A pre-cancelled import completed.")
        } catch is CancellationError {
            guard try await store.list().isEmpty else { throw Failure("Cancellation published a sound.") }
        }
    }

    private static func independent(_ first: URL, _ second: URL) throws -> Bool {
        var a = stat(), b = stat()
        guard Darwin.lstat(first.path, &a) == 0, Darwin.lstat(second.path, &b) == 0,
              a.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), b.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        else { throw Failure("Expected two independent regular files.") }
        return a.st_dev != b.st_dev || a.st_ino != b.st_ino
    }

    private static func reuse(_ store: SoundShelfStore, item: SoundShelf.Item, bytes: Data, root: URL) async throws {
        let url = try await store.url(for: item)
        let imported = try await MediaPipeline.importFile(url)
        var cleanupStarted = false
        defer { if !cleanupStarted { try? MediaPipeline.discardUncommittedImport(imported) } }
        let staged = try MediaPipeline.mediaURL(for: imported)
        let plan = try ImportBatch.append([imported], to: Project())
        guard imported.kind == .audio, imported.durationTicks == 3_600, imported.id != item.id,
              plan.project.assets == [imported], plan.project.clips.count == 1,
              let clip = plan.project.clips.first, clip.track == 1, clip.assetID == imported.id,
              clip.sourceDurationTicks == 3_600, plan.appended == [clip.id], try independent(url, staged)
        else { throw Failure("ImportBatch did not append an independent six-second audio clip to lane 1.") }
        try await store.remove(item)
        guard !FileManager.default.fileExists(atPath: url.path), try await SoundShelfStore(root: root).list().isEmpty,
              try Data(contentsOf: staged) == bytes else { throw Failure("Removing the shelf copy changed project audio.") }
        try await reject(.stale, "already removed sound") { try await store.remove(item) }
        try plan.project.validate()
        try checkPulses(staged)
        cleanupStarted = true
        try MediaPipeline.discardUncommittedImport(imported)
        guard !FileManager.default.fileExists(atPath: staged.path) else {
            throw Failure("Cleanup left the fixture's uncommitted project original on disk.")
        }
    }

    private static func checkPulses(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        guard file.length == 96_000, file.fileFormat.channelCount == 1, file.fileFormat.sampleRate == 16_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000)
        else { throw Failure("The independent WAV lost its frame count or format.") }
        try file.read(into: buffer)
        guard buffer.frameLength == 96_000, let channel = buffer.floatChannelData?[0],
              abs(channel[4_009]) > 0.75, abs(channel[52_009]) < 0.001 else {
            throw Failure("Decoded pulses or the deliberate gap changed after removing the shelf copy.")
        }
    }

    private static func tamper(_ store: SoundShelfStore, source: URL, bytes: Data,
                               scratch: URL, root: URL) async throws {
        let fm = FileManager.default
        let foreign = scratch.appendingPathComponent("Foreign", isDirectory: true)
        try fm.createDirectory(at: foreign, withIntermediateDirectories: false)
        let sentinel = foreign.appendingPathComponent("Other.wav")
        var changed = bytes
        changed[changed.count - 1] ^= 0x7f
        try changed.write(to: sentinel, options: .withoutOverwriting)
        let link = scratch.appendingPathComponent("Alias", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: foreign)
        try await reject(.corrupt, "linked shelf root") { _ = try await SoundShelfStore(root: link).list() }
        guard try fm.contentsOfDirectory(atPath: foreign.path) == ["Other.wav"] else {
            throw Failure("A shelf lock or data was written through the linked root.")
        }

        let item = try await store.add(source)
        let file = try await store.url(for: item)
        let package = file.deletingLastPathComponent()
        let held = scratch.appendingPathComponent("Held.wav")
        try fm.moveItem(at: file, to: held)
        try fm.createSymbolicLink(at: file, withDestinationURL: sentinel)
        try await reject(.corrupt, "linked playback") { _ = try await store.url(for: item) }
        try await reject(.corrupt, "linked removal") { try await store.remove(item) }
        guard try Data(contentsOf: sentinel) == changed, Darwin.unlink(file.path) == 0 else {
            throw Failure("A linked target was changed, or its link disappeared.")
        }
        try fm.moveItem(at: held, to: file)

        let unexpected = package.appendingPathComponent("Unrelated")
        try changed.write(to: unexpected, options: .withoutOverwriting)
        try await reject(.corrupt, "package with unrelated data") { try await store.remove(item) }
        guard try Data(contentsOf: unexpected) == changed, try Data(contentsOf: file) == bytes else {
            throw Failure("Removal touched an unrelated file in the package.")
        }
        try fm.removeItem(at: unexpected)

        try changed.write(to: file, options: .atomic)
        try await reject(.corrupt, "same-size byte substitution") { _ = try await store.url(for: item) }
        try await reject(.corrupt, "unverified file removal") { try await store.remove(item) }
        guard try Data(contentsOf: file) == changed else { throw Failure("An unverified replacement was altered.") }
        try bytes.write(to: file, options: .atomic)

        let record = package.appendingPathComponent("item.v1")
        let valid = try Data(contentsOf: record)
        guard valid.count > 32 else { throw Failure("The shelf metadata was unexpectedly short.") }
        var invalid = valid
        invalid[0] ^= 0xff
        try invalid.write(to: record, options: .atomic)
        try await reject(.corrupt, "damaged record on restart") { _ = try await SoundShelfStore(root: root).list() }
        try await reject(.corrupt, "damaged record removal") { try await store.remove(item) }
        guard try Data(contentsOf: record) == invalid, try Data(contentsOf: file) == bytes else {
            throw Failure("The damaged record or local file was silently changed.")
        }
        try valid.write(to: record, options: .atomic)
        try await store.remove(item)
    }
}
#endif
