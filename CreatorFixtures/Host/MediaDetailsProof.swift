// SPDX-License-Identifier: MIT
@preconcurrency import AVFoundation
import CryptoKit
import EditingCore
import ImageIO
import UniformTypeIdentifiers

/// The fixture's bundle has its own sandbox and only imports its own inputs.
/// Decode the bounded test copies again with the same system as the editor.
@MainActor
enum MediaDetailsProof {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
        init(_ value: String) { detail = value }
    }

    static func stage(_ ext: String) async throws -> MediaAsset {
        if ext == "wav" {
            let url = try DemoFixture.makeAudio()
            defer { DemoFixture.discardAudio(at: url) }
            return try await MediaPipeline.importFile(url)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Synthetic-" + UUID().uuidString).appendingPathExtension(ext)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw Failure("existing input") }
        defer { try? FileManager.default.removeItem(at: url) }
        switch ext {
        case "mp4", "m4a":
            let encoded = ext == "mp4" ? MediaDetailsSamples.mp4 : MediaDetailsSamples.m4a
            guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
                throw Failure("synthetic bytes")
            }
            try data.write(to: url, options: .withoutOverwriting)
        case "jpg", "png":
            let type = ext == "jpg" ? UTType.jpeg : UTType.png
            guard let context = CGContext(data: nil, width: 96, height: 80, bitsPerComponent: 8, bytesPerRow: 96 * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)
            else { throw Failure("image setup") }
            context.setFillColor(red: 0.1, green: 0.6, blue: 0.4, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 80))
            context.setFillColor(red: 0.9, green: 0.4, blue: 0.0, alpha: 1)
            context.fill(CGRect(x: 20, y: 10, width: 40, height: 30))
            guard let image = context.makeImage() else { throw Failure("image") }
            let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 0.0, kCGImagePropertyGPSLatitudeRef: "N",
                                        kCGImagePropertyGPSLongitude: 0.0, kCGImagePropertyGPSLongitudeRef: "W"]
            let properties: [CFString: Any] = [kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: gps]
            CGImageDestinationAddImage(dest, image, ext == "jpg" ? properties as CFDictionary : nil)
            guard CGImageDestinationFinalize(dest) else { throw Failure("image finish") }
        default: throw Failure("unexpected source type")
        }
        return try await MediaPipeline.importFile(url)
    }

    static func run() async throws -> String {
        for ext in ["wav", "mp4", "jpg", "m4a", "png"] {
            do {
                let staged = try await stage(ext)
                defer { try? MediaPipeline.discardUncommittedImport(staged) }
                let service = MediaDetailsService.shared
                let original = try await service.inspect(staged)
                let bytes = try Data(contentsOf: original.url)
                if ext == "png" {
                    guard original.fields == nil else { throw Failure("PNG was editable") }
                    continue
                }
                guard let format = original.format, let old = original.fields else { throw Failure("read only") }
                if format == .movie && old.title != "TITLE" { throw Failure("input title") }
                if format == .jpeg && !original.probe.locationDetected { throw Failure("missing location warning") }
                let update = MediaTagFields(title: "Сцена 2", artist: "Лина", comment: "日本語", copyright: "2026")
                let copy = try await service.makeCopy(of: original, fields: update)
                guard copy.url != original.url, copy.current else { throw Failure("copy identity") }
                let observed: MediaTagFields
                switch format {
                case .jpeg: observed = try JPEGInfoTags.read(from: copy.url)
                case .movie: observed = try MovieInfoTags.read(from: copy.url)
                case .wave: observed = try WaveInfoTags.read(from: copy.url)
                }
                guard observed == update, try Data(contentsOf: original.url) == bytes else {
                    throw Failure("tags or immutable original")
                }
                if ext == "jpg" {
                    let info = try await MediaDetailsProbe.read(url: copy.url, kind: .image)
                    guard info.locationDetected, try pixels(copy.url) == pixels(original.url) else {
                        throw Failure("photo pixels or location")
                    }
                } else {
                    let baseline = try await streams(original.url)
                    let rewritten = try await streams(copy.url)
                    guard baseline == rewritten, baseline.count == (ext == "mp4" ? 2 : 1)
                    else { throw Failure("decoded pixels or audio") }
                }
                let reopened = try await service.inspect(staged)
                guard reopened.fields == old else { throw Failure("source changed") }
                // Replacement after validation must invalidate a share result.
                try Data([1]).write(to: copy.url, options: .atomic)
                guard !copy.current else { throw Failure("replacement accepted") }
                try FileManager.default.removeItem(at: copy.url)
                try FileManager.default.removeItem(at: copy.url.deletingLastPathComponent())
                let removed = try MediaPipeline.mediaURL(for: staged)
                try FileManager.default.removeItem(at: removed)
                do {
                    _ = try await service.makeCopy(of: original, fields: update)
                    throw Failure("missing original accepted")
                } catch MediaDetailsIssue.changed {}
            } catch {
                throw Failure("\(ext) — \(error.localizedDescription) [\(String(reflecting: error))]")
            }
        }
        return "JPEG + WAV + MP4 + M4A verified, PNG read only, decoded media and originals identical"
    }

    private static func pixels(_ url: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == 96, image.height == 80, let context = CGContext(
                data: nil, width: 96, height: 80, bitsPerComponent: 8, bytesPerRow: 96 * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure("photo decode") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 80))
        guard let data = context.data else { throw Failure("pixels") }
        return Data(bytes: data, count: 96 * 80 * 4)
    }

    static func streams(_ url: URL) async throws -> [Data] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        var result: [Data] = []
        let tracks = try await asset.load(.tracks)
        for track in tracks {
            let reader = try AVAssetReader(asset: asset)
            let video = track.mediaType == .video
            let settings: [String: Any] = video ?
                [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA] :
                [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
                 AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            guard reader.canAdd(output) else { throw Failure("reader output") }
            reader.add(output)
            guard reader.startReading() else { throw Failure("reader start") }
            var hash = SHA256()
            var count = 0
            while let sample = output.copyNextSampleBuffer() {
                if video, let pixel = CMSampleBufferGetImageBuffer(sample) {
                    guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
                        throw Failure("pixel lock")
                    }
                    defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
                    guard let base = CVPixelBufferGetBaseAddress(pixel) else { throw Failure("pixels") }
                    let width = CVPixelBufferGetWidth(pixel) * 4
                    for y in 0..<CVPixelBufferGetHeight(pixel) {
                        hash.update(data: Data(bytes: base.advanced(by: CVPixelBufferGetBytesPerRow(pixel) * y), count: width))
                    }
                } else if !video, let buffer = CMSampleBufferGetDataBuffer(sample) {
                    let size = CMBlockBufferGetDataLength(buffer)
                    var pcm = Data(count: size)
                    guard size > 0, pcm.withUnsafeMutableBytes({ (raw: UnsafeMutableRawBufferPointer) -> OSStatus in
                        guard let dst = raw.baseAddress else { return -1 }
                        return CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: size, destination: dst)
                    }) == noErr else { throw Failure("audio") }
                    hash.update(data: pcm)
                } else { throw Failure("sample") }
                count += 1
            }
            for _ in 0..<200 {
                if reader.status != .reading { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try Task.checkCancellation()
            guard count > 0, reader.status == .completed else { throw Failure("partial media") }
            result.append(Data(hash.finalize()))
        }
        return result
    }
}
