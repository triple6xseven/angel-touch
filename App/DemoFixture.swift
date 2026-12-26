#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import UIKit

/// Fresh, generated media for the simulator smoke test. No bundled footage,
/// persons, music, Photos access or network dependency. Never ships in Release.
@MainActor
enum DemoFixture {
    private enum Failure: LocalizedError {
        case encoding
        var errorDescription: String? { "Could not generate the synthetic demo clip." }
    }

    private static let width = 640
    private static let height = 360
    private static let fps = 12
    private static let frameCount = 72

    /// Six seconds of generated diagnostic pulses at two attacks/second.
    /// This is measurement audio, not music. A unique disposable directory
    /// allows a stable, legible filename to reach the ordinary import flow.
    static func makeAudio() throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(
            "ZXC-Demo-Audio-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        var complete = false
        defer { if !complete { try? fm.removeItem(at: folder) } }
        let output = folder.appendingPathComponent("Diagnostic-Pulses.wav")
        let rate = 16_000, seconds = 6, count = rate * seconds
        let period = rate / 2, startingOffset = rate * 24 / 100
        let pulseWidth = rate * 60 / 1_000
        var data = Data()
        data.reserveCapacity(44 + count * 2)
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        func u32(_ v: UInt32) {
            var n = v.littleEndian
            withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        }
        func u16(_ v: UInt16) {
            var n = v.littleEndian
            withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        }
        text("RIFF"); u32(UInt32(36 + count * 2)); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        text("data"); u32(UInt32(count * 2))
        for i in 0..<count {
            if i.isMultiple(of: rate) { try Task.checkCancellation() }
            let relative = i - startingOffset
            // One omitted attack creates a genuine measured gap at 3.24s;
            // otherwise every pulse has a 60ms duration and real silence.
            let active = relative >= 0 && relative / period != 6 && relative % period < pulseWidth
            let sample = active ? Int16((sin(Double(i) / Double(rate) * 2 * .pi * 440)
                * 0.82 * Double(Int16.max)).rounded()) : 0
            u16(UInt16(bitPattern: sample))
        }
        try data.write(to: output, options: .atomic)
        try Task.checkCancellation()
        complete = true
        return output
    }

    /// The caller imports a copy, then discards only this generated temp
    /// directory. Do not remove any other media based on an arbitrary URL.
    static func discardAudio(at url: URL) {
        let folder = url.deletingLastPathComponent().standardizedFileURL
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL
        guard url.isFileURL, url.lastPathComponent == "Diagnostic-Pulses.wav",
              folder.deletingLastPathComponent().path == temp.path,
              folder.lastPathComponent.hasPrefix("ZXC-Demo-Audio-") else { return }
        let id = String(folder.lastPathComponent.dropFirst("ZXC-Demo-Audio-".count))
        guard UUID(uuidString: id) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Produces a six-second, silent H.264 recording-like asset in temporary
    /// local storage. The ordinary editor import flow copies it to the project.
    static func make() async throws -> URL {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("Synthetic-Arcade-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        var complete = false
        defer {
            if !complete {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: output)
            }
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 900_000,
                AVVideoExpectedSourceFrameRateKey: fps
            ]
        ])
        input.expectsMediaDataInRealTime = false
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ])
        guard writer.canAdd(input) else { throw Failure.encoding }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure.encoding }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adapter.pixelBufferPool else { throw Failure.encoding }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(45))
        for frame in 0..<frameCount {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, clock.now < deadline else {
                    throw writer.error ?? Failure.encoding
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let buffer = try makeFrame(pool: pool, frame: frame)
            let time = CMTime(value: Int64(frame), timescale: Int32(fps))
            guard adapter.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? Failure.encoding
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: Int32(fps)))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.encoding }
        complete = true
        return output
    }

    private static func makeFrame(pool: CVPixelBufferPool, frame: Int) throws -> CVPixelBuffer {
        var slot: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &slot) == kCVReturnSuccess,
              let buffer = slot,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw Failure.encoding
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: base, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else {
            throw Failure.encoding
        }
        // Top-left layout, so the inset stays in the upper-right of the recording.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setAllowsAntialiasing(true)

        let ink = UIColor(red: 0.035, green: 0.055, blue: 0.090, alpha: 1)
        let sky = UIColor(red: 0.075, green: 0.125, blue: 0.230, alpha: 1)
        let mint = UIColor(red: 0.30, green: 0.95, blue: 0.76, alpha: 1)
        let violet = UIColor(red: 0.62, green: 0.52, blue: 1.0, alpha: 1)
        let amber = UIColor(red: 1.0, green: 0.62, blue: 0.26, alpha: 1)
        func rect(_ color: UIColor, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            ctx.setFillColor(color.cgColor)
            ctx.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        func polygon(_ color: UIColor, _ points: [CGPoint]) {
            guard let first = points.first else { return }
            ctx.setFillColor(color.cgColor)
            ctx.beginPath()
            ctx.move(to: first)
            for point in points.dropFirst() { ctx.addLine(to: point) }
            ctx.closePath()
            ctx.fillPath()
        }
        func line(_ color: UIColor, _ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ w: CGFloat = 1) {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(w)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.strokePath()
        }
        func label(_ value: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: UIColor) {
            UIGraphicsPushContext(ctx)
            defer { UIGraphicsPopContext() }
            (value as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                .font: UIFont.monospacedSystemFont(ofSize: size, weight: .semibold),
                .foregroundColor: color
            ])
        }

        // Deliberate black letterbox and thin white matte for edge-magnet demos.
        rect(.black, 0, 0, 640, 360)
        rect(.white, 10, 10, 620, 340)
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 15, y: 15, width: 610, height: 330))
        rect(sky, 15, 15, 610, 330)
        rect(ink, 15, 165, 610, 180)
        let horizon = CGPoint(x: 318, y: 158)
        polygon(UIColor(red: 0.10, green: 0.16, blue: 0.27, alpha: 1), [
            horizon, CGPoint(x: 160, y: 345), CGPoint(x: 480, y: 345)
        ])
        // Low-poly arcade arena, receding lines and moving pickups.
        for column in 0..<9 {
            let x = CGFloat(column * 80)
            line(violet.withAlphaComponent(0.35), horizon.x, horizon.y, x, 345)
        }
        for band in 1...8 {
            let p = CGFloat(band) / 8
            let y = 158 + 190 * p * p
            line(mint.withAlphaComponent(0.24), 15, y, 625, y)
        }
        for tower in 0..<7 {
            let x = CGFloat(37 + tower * 86)
            let h = CGFloat(30 + ((tower * 29) % 70))
            rect(ink.withAlphaComponent(0.85), x, 158 - h, 42, h)
            rect(violet.withAlphaComponent(0.65), x + 7, 158 - h + 8, 2, h - 12)
        }
        let phase = Double(frame) / Double(frameCount) * 2 * Double.pi
        let offset = CGFloat(sin(phase) * 40)
        let ship = CGPoint(x: 310 + offset, y: 270)
        polygon(mint, [CGPoint(x: ship.x, y: ship.y - 20), CGPoint(x: ship.x - 26, y: ship.y + 16),
                       CGPoint(x: ship.x, y: ship.y + 8), CGPoint(x: ship.x + 26, y: ship.y + 16)])
        for pickup in 0..<3 {
            let progress = CGFloat((frame + pickup * 24) % frameCount) / CGFloat(frameCount)
            let y = 170 + progress * 130
            let x = 318 + CGFloat(pickup - 1) * (22 + progress * 80)
            let r = 5 + progress * 10
            polygon(amber, [CGPoint(x: x, y: y - r), CGPoint(x: x + r, y: y),
                            CGPoint(x: x, y: y + r), CGPoint(x: x - r, y: y)])
        }
        rect(ink.withAlphaComponent(0.92), 26, 26, 176, 48)
        rect(amber, 34, 32, 15, 15)
        label("ARCADE / LAB", 57, 30, 13, mint)
        label(String(format: "RUN  %04d", frame * 25), 34, 50, 12, .white)
        label("SYNTHETIC FOOTAGE", 26, 315, 12, .white)
        rect(mint, 597, 317, 19, 19)

        // Graphical inset imitates a streaming overlay without depicting a real person.
        rect(mint, 470, 27, 139, 102)
        rect(ink, 473, 30, 133, 96)
        rect(violet.withAlphaComponent(0.32), 479, 36, 121, 62)
        rect(mint.withAlphaComponent(0.70), 515, 47, 49, 38)
        rect(ink, 520, 52, 39, 19)
        rect(.white, 526, 57, 7, 8)
        rect(.white, 545, 57, 7, 8)
        line(amber, 539, 44, 539, 38, 2)
        rect(amber, 536, 35, 7, 5)
        label("DEMO CAM", 481, 104, 13, mint)
        ctx.restoreGState()
        return buffer
    }
}
#endif
