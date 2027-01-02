// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// Work from the already approved PNG. A JPEG never replaces the master,
/// changes the user's recipe, or becomes input to another compression pass.
actor StudioJPEG {
    fileprivate struct Output: Sendable {
        let url: URL
        let width: Int
        let height: Int
        let bytes: Int64

        // Only discard an unpublished job (or a test fixture). ShareLink may
        // read a successful export after the sheet has closed.
        func discard() {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    private enum Failure: Error { case conversion }

    fileprivate func encode(_ source: StudioResult, longestEdge: Int, quality: Int) throws -> Output {
        try Task.checkCancellation()
        guard source.url.isFileURL, (60...100).contains(quality), longestEdge > 0,
              min(source.width, source.height) > 0, max(source.width, source.height) <= 4096
        else { throw Failure.conversion }

        let limit = min(longestEdge, max(source.width, source.height))
        let opaque = try autoreleasepool {
            let image = try PhotoRenderer().load(source.url, maxPixelSize: limit)
            try Task.checkCancellation()
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: image.width, height: image.height,
                                         bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Failure.conversion }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            bitmap.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            bitmap.fill(bounds)
            bitmap.draw(image, in: bounds)
            guard let composite = bitmap.makeImage() else { throw Failure.conversion }
            return composite
        }
        try Task.checkCancellation()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Angel-Photo-" + UUID().uuidString,
                                                                  isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("Angel-Photo.jpg")
        do {
            guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString,
                                                              1, nil) else { throw Failure.conversion }
            let options = [kCGImageDestinationLossyCompressionQuality: Double(quality) / 100]
            CGImageDestinationAddImage(writer, opaque, options as CFDictionary)
            try Task.checkCancellation()
            guard CGImageDestinationFinalize(writer),
                  let count = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, count > 0
            else { throw Failure.conversion }
            try Task.checkCancellation()
            return Output(url: url, width: opaque.width, height: opaque.height, bytes: Int64(count))
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }
}

struct StudioJPEGSection: View {
    let result: StudioResult
    @State private var edge = 0
    @State private var quality = 85.0
    @State private var output: StudioJPEG.Output?
    @State private var job: Task<Void, Never>?
    @State private var failed = false

    private var fullSize: Int { max(result.width, result.height) }

    var body: some View {
        Section {
            Text("Transparent areas turn white in JPEG. Choose PNG to keep transparency.")
                .font(.footnote).foregroundStyle(.secondary)
            if fullSize > 1080 {
                Picker("Longest edge", selection: $edge) {
                    Text("Full size").tag(0)
                    if fullSize > 2048 { Text(verbatim: "2048").tag(2048) }
                    Text(verbatim: "1080").tag(1080)
                }
                .disabled(job != nil)
                .onChange(of: edge) { _, _ in reset() }
            }
            VStack(spacing: 4) {
                HStack {
                    Text("Quality")
                    Spacer()
                    Text(quality / 100, format: .percent).monospacedDigit()
                }
                AdjustmentRuler(value: $quality, range: 60...100, step: 1, label: "Quality")
                    .accessibilityLabel("Quality")
                    .accessibilityValue(Text(quality / 100, format: .percent))
            }
            .disabled(job != nil)
            .onChange(of: quality) { _, _ in reset() }

            if let job {
                HStack {
                    ProgressView()
                    Text("Preparing JPEG…")
                    Spacer()
                    Button("Cancel") { job.cancel() }.buttonStyle(.borderless)
                }
                .onDisappear { job.cancel() }
            } else if let output {
                if result.omitsTimelinePrivacyMask {
                    StudioOriginalFrameNotice(identifier: "photo.export.jpegPrivacyNotice")
                }
                ShareLink(item: output.url) {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Share JPEG", systemImage: "square.and.arrow.up")
                        Text(verbatim: "\(output.width) × \(output.height)  •  " +
                             ByteCountFormatter.string(fromByteCount: output.bytes, countStyle: .file))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else if failed {
                Text("Couldn’t create the JPEG. Check storage or try a smaller size.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Retry", systemImage: "arrow.clockwise", action: prepare)
            } else {
                Button("Prepare JPEG", systemImage: "photo", action: prepare)
            }
        } header: {
            Text("JPEG copy")
        }
    }

    private func reset() {
        output = nil
        failed = false
    }

    private func prepare() {
        guard job == nil else { return }
        let limit = edge == 0 ? fullSize : edge
        let percent = Int(quality.rounded())
        failed = false
        job = Task {
            defer { job = nil }
            do {
                let file = try await StudioJPEG().encode(result, longestEdge: limit, quality: percent)
                if Task.isCancelled { file.discard() }
                else { output = file }
            } catch {
                failed = !Task.isCancelled
            }
        }
    }
}

#if DEBUG
extension StudioJPEG {
    static func qualify() async throws -> String {
        let w = 2160, h = 240
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info) else { throw Failure.conversion }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        guard let image = ctx.makeImage() else { throw Failure.conversion }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try PhotoRenderer().writePNG(image, to: url)
        let master = StudioResult(url: url, width: w, height: h)
        let original = try Data(contentsOf: url)
        let file = try await StudioJPEG().encode(master, longestEdge: 1080, quality: 85)
        defer { file.discard() }
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil),
              let type = CGImageSourceGetType(source), type as String == UTType.jpeg.identifier,
              let jpeg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              jpeg.width == 1080, jpeg.height == 120,
              try Data(contentsOf: url) == original,
              let pixels = CGContext(data: nil, width: 1080, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: space, bitmapInfo: info), let base = pixels.data
        else { throw Failure.conversion }
        pixels.draw(jpeg, in: CGRect(x: 0, y: 0, width: 1080, height: 120))
        defer { withExtendedLifetime(pixels) {} }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let red = 60 * pixels.bytesPerRow + 270 * 4
        let white = 60 * pixels.bytesPerRow + 810 * 4
        guard bytes[red] > 220, bytes[red + 1] < 30, bytes[red + 2] < 30,
              bytes[white] > 240, bytes[white + 1] > 240, bytes[white + 2] > 240
        else { throw Failure.conversion }
        return "JPEG: 1080 × 120, preserved red subject, white matte and unchanged PNG."
    }
}
#endif
