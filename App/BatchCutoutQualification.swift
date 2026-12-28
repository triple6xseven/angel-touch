// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Native ImageIO and actual file-store witness. The 50 authored fixtures
/// use known synthetic *coverage*, not an inference stub presented as Vision.
@MainActor
enum BatchCutoutQualification {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Batch cutout qualification: " + detail }
    }
    private nonisolated static func require(_ value: Bool, _ detail: String) throws {
        if !value { throw Failure(detail: detail) }
    }
    private nonisolated static var rgb: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB)! }
    private nonisolated static let rgba = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

    /// A red 3×3 subject touches the left edge, with a transparent hole and
    /// one half-alpha pixel. Green background makes leakage observable.
    private nonisolated static func fixture(_ url: URL, width: Int, height: Int,
                                            orientation: Int = 1, type: UTType = .png) throws {
        var bytes = Data(count: width*height*4)
        bytes.withUnsafeMutableBytes { base in
            let p = base.bindMemory(to: UInt8.self)
            for y in 0..<height { for x in 0..<width {
                let i = (y*width+x)*4
                let subject = x < 3 && (1...3).contains(y)
                let transparent = subject && x == 1 && y == 2
                let soft = subject && x == 1 && y == 1
                let a: UInt8 = transparent ? 0 : soft ? 128 : 255
                p[i] = subject ? a : 0; p[i+1] = subject ? 0 : a; p[i+2] = 0; p[i+3] = a
            } }
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width*4, space: rgb, bitmapInfo: CGBitmapInfo(rawValue: rgba), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let writer = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw Failure(detail: "fixture creation") }
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        try require(CGImageDestinationFinalize(writer), "fixture encoding")
    }
    private nonisolated static func matte(width: Int, height: Int, orientation: BatchCutoutEXIFOrientation = .up) throws -> CIImage {
        let rawWidth = orientation.swapsAxes ? height : width, rawHeight = orientation.swapsAxes ? width : height
        var bytes = Data(count: width*height)
        try bytes.withUnsafeMutableBytes { base in
            let p = base.bindMemory(to: UInt8.self)
            for y in 0..<rawHeight { for x in 0..<rawWidth where x < 3 && (1...3).contains(y) {
                guard let index = orientation.destinationIndex(x: x, y: y, width: rawWidth, height: rawHeight) else { throw Failure(detail: "fixture orientation") }
                p[index] = x == 1 && y == 1 ? 128 : 255
            } }
        }
        guard let provider = CGDataProvider(data: bytes as CFData), let image = CGImage(width: width, height: height, bitsPerComponent: 8,
            bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw Failure(detail: "matte creation") }
        return CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    }
    private nonisolated static func pixel(_ file: URL, x: Int, y: Int) throws -> BatchCutoutPixelMath.Pixel {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              x >= 0, x < image.width, y >= 0, y < image.height,
              let sample = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { throw Failure(detail: "decoded probe") }
        var values = [UInt8](repeating: 0, count: 4)
        try values.withUnsafeMutableBytes { p in
            guard let context = CGContext(data: p.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: rgb, bitmapInfo: rgba) else { throw Failure(detail: "probe context") }
            context.setBlendMode(.copy); context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return .init(red: values[0], green: values[1], blue: values[2], alpha: values[3])
    }
    private nonisolated static func validatePlain(_ file: URL, width: Int, height: Int) throws {
        let inside = try pixel(file, x: 0, y: 2), clear = try pixel(file, x: width-1, y: height-1)
        let hole = try pixel(file, x: 1, y: 2), soft = try pixel(file, x: 1, y: 1)
        try require(inside.red >= 253 && inside.green <= 2 && inside.alpha == 255, "opaque source RGB lost")
        try require(clear.alpha == 0 && hole.alpha == 0, "background or transparent source hole leaked")
        try require(abs(Int(soft.alpha)-64) <= 1 && abs(Int(soft.red)-64) <= 2, "fractional matte/alpha or mask orientation incorrect")
    }

    /// Optional user-authorized real-photo witness in a disposable test
    /// container; regular CI never reads a user's Photos library. The fixed
    /// fixture is only used when the explicit DEBUG argument is provided.
    static func actualVisionIfRequested(in parent: URL) async throws -> String {
        guard ProcessInfo.processInfo.arguments.contains("--angel-batch-cutout-actual") else {
            return "BATCH_CUTOUT_VISION_V1 SKIPPED: no explicit real-photo test argument; synthetic renderer receipt is not Vision accuracy."
        }
        let fm = FileManager.default
        let documents = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let source = documents.appendingPathComponent("BatchCutoutVisionFixture.png")
        guard fm.fileExists(atPath: source.path) else { return "BATCH_CUTOUT_VISION_V1 SKIPPED: authorized diagnostic photo missing." }
        let receipt = try BatchCutoutImageVerifier.inspectInput(source, batchID: UUID(), itemID: UUID())
        let folder = parent.appendingPathComponent("vision-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("result.png")
        let result = try await BatchCutoutRenderer.render(source: source, destination: destination, input: receipt,
            options: .init(style: .transparentPNG)!, byteBudget: BatchCutoutJournal.maximumItemBytes)
        try require(result.output == receipt.upright && result.transparentPixels > 0 && result.nonzeroAlphaPixels > 0 &&
                    (try BatchCutoutImageVerifier.identity(source)) == receipt.file, "actual Vision result/source invalid")
        return "BATCH_CUTOUT_VISION_V1: actual local foreground request and decoded valid PNG; source geometry/bytes retained, no synthetic fallback. No annotated ground-truth or physical-device performance claim."
    }

    /// Independent real ImageIO controller witness, using a synthetic matte
    /// and an intentionally late renderer. Not a Vision model receipt.
    private actor ControllerGate {
        private var calls = 0
        private var continuation: CheckedContinuation<Void, Never>?
        func arrive() async {
            calls += 1
            if calls == 2 { await withCheckedContinuation { continuation = $0 } }
        }
        func waitForHold() async throws {
            let clock = ProcessInfo.processInfo
            let deadline = clock.systemUptime + 15
            while continuation == nil {
                if clock.systemUptime >= deadline { throw Failure(detail: "controller fixture did not enter renderer") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        func release() { continuation?.resume(); continuation = nil }
        func count() -> Int { calls }
    }

    static func controllerWitness(in parent: URL) async throws -> String {
        let root = parent.appendingPathComponent("batch-controller-" + UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let roots = BatchCutoutRoots(jobs: root.appendingPathComponent("jobs"),
                                     provider: root.appendingPathComponent("provider"),
                                     share: root.appendingPathComponent("share"))
        let source = root.appendingPathComponent("owned-original.png")
        try fixture(source, width: 7, height: 5)
        let original = try BatchCutoutImageVerifier.identity(source)
        let gate = ControllerGate()
        let renderer: BatchCutoutDiskStore.Renderer = { source, destination, input, options, budget in
            let result = try BatchCutoutRenderer.diagnosticRender(source: source, destination: destination,
                input: input, options: options, byteBudget: budget,
                mask: matte(width: input.upright.width, height: input.upright.height))
            // The second complete verified image returns late after pause.
            // That cancelled attempt must never appear in ready outputs.
            await gate.arrive()
            return result
        }
        let options = BatchCutoutOptions(style: .transparentPNG)!
        var allowed = false, firstLoads = 0, secondLoads = 0
        let first: BatchCutoutController.Provider = {
            firstLoads += 1
            return try BatchCutoutProviderLease.copy(source, root: roots.provider)
        }
        let second: BatchCutoutController.Provider = {
            secondLoads += 1
            // An injected data-protection failure tests the controller's
            // handling, not a claim about actual locked-device behavior.
            if secondLoads == 1 { throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError) }
            return try BatchCutoutProviderLease.copy(source, root: roots.provider)
        }
        do {
            let controller = BatchCutoutController(roots: roots, mayStartWork: { allowed }, renderer: renderer)
            controller.restore()
            try require(!controller.restored && !controller.isBusy && firstLoads == 0, "denied host admitted background work")
            allowed = true
            controller.restore()
            await controller.awaitCurrentWork()
            try require(controller.restored && controller.canStart, "controller restore did not reach idle")
            controller.submit(Array(repeating: first, count: 51), options: options)
            try require(!controller.isBusy && controller.journal == nil && firstLoads == 0, "51-item selection entered provider")
            controller.submit([first, second], options: options)
            await controller.awaitCurrentWork()
            let rendersBeforeResume = await gate.count()
            try require(controller.pauseReason == .access && !controller.isBusy &&
                        controller.journal?.items.map(\.phase) == [.staged,.awaitingSource] &&
                        firstLoads == 1 && secondLoads == 1 && rendersBeforeResume == 0,
                        "protected provider failure discarded staged input or ran early inference")
            controller.resume()
            do {
                try await gate.waitForHold()
                try require(controller.isBusy && firstLoads == 1 && secondLoads == 2 && controller.readyCount == 1,
                            "sources were reloaded or not staged before inference")
                controller.pause()
                controller.resume()
                controller.shareReady()
                controller.clearConfirmed()
                try require(controller.isBusy && controller.share == nil,
                            "another worker admitted while cancelled renderer held slot")
            } catch {
                controller.pause(); await gate.release(); await controller.awaitCurrentWork()
                throw error
            }
            await gate.release()
            await controller.awaitCurrentWork()
            try require(!controller.isBusy && controller.readyCount == 1 &&
                        controller.journal?.items.map(\.phase) == [.ready,.staged] &&
                        controller.pauseReason == .user, "late cancelled renderer published or lost staged input")
        }
        // New store instance only after the former controller/work drains.
        let restored = BatchCutoutController(roots: roots, mayStartWork: { true }, renderer: renderer)
        restored.restore()
        await restored.awaitCurrentWork()
        let rendersAfterRestore = await gate.count()
        try require(!restored.finished && restored.readyCount == 1 && restored.pauseReason == .user &&
                    rendersAfterRestore == 2 && restored.canResume, "partial reopen repeated work or lost ready result")
        restored.shareReady()
        await restored.awaitCurrentWork()
        guard let partialFiles = restored.share?.lease.files, let partialID = restored.share?.id else {
            throw Failure(detail: "partial share lease missing")
        }
        try require(partialFiles.count == 1, "partial share included incomplete result")
        try validatePlain(partialFiles[0], width: 7, height: 5)
        restored.shareCompleted(UUID())
        try require(restored.share?.id == partialID, "stale share completion released lease")
        restored.resume(); restored.clearConfirmed()
        try require(!restored.isBusy && restored.journal != nil, "resume or clear admitted during live share")
        restored.shareCompleted(partialID)
        try require(restored.share == nil, "share completion retained lease")
        restored.resume()
        await restored.awaitCurrentWork()
        let renders = await gate.count()
        try require(restored.finished && restored.readyCount == 2 && firstLoads == 1 && secondLoads == 2 && renders == 3,
                    "resume did not reuse staged bytes or render exactly once per completed item")
        restored.shareReady()
        await restored.awaitCurrentWork()
        guard let files = restored.share?.lease.files, let shareID = restored.share?.id else {
            throw Failure(detail: "verified share lease missing")
        }
        try require(files.count == 2 && Set(files.map(\.lastPathComponent)).count == 2,
                    "shared PNG basenames collided")
        for file in files { try validatePlain(file, width: 7, height: 5) }
        restored.shareCompleted(shareID)
        restored.clearConfirmed()
        await restored.awaitCurrentWork()
        try require(restored.journal == nil && (try BatchCutoutImageVerifier.identity(source)) == original,
                    "clear did not preserve the provider original")
        return "BATCH_CUTOUT_CONTROLLER_V1: actual native controller/PNG fixture; host denial and 51 rejected before load, injected permission failure preserves staged input, two bounded providers staged, late cancelled second result refused, no second worker before drain, partial reopen ready1/staged1, partial and complete unique verified shared PNGs, clear/resume denied during share, stale completion refused, resume reuses staged sources, 3 attempts/2 completions, original bytes retained. Synthetic matte; OS background grace and physical PhotoKit/Vision accuracy not asserted."
    }

    static func run(in parent: URL) async throws -> String {
        let root = parent.appendingPathComponent("BatchCutout-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ProcessInfo.processInfo, start = clock.systemUptime
        let store = try BatchCutoutDiskStore.create(root: root.appendingPathComponent("jobs"), count: 50,
            options: .init(style: .transparentPNG)!, verifier: BatchCutoutImageVerifier.disk)
        let batch = await store.snapshot()
        var originals: [(URL, BatchCutoutFileIdentity)] = []
        for (index, item) in batch.items.enumerated() {
            // One exact 4032×3024 photo-sized synthetic fixture; other rows
            // use varied odd sizes. Nothing is silently scaled to a proxy.
            let w = index == 49 ? 4032 : 7 + index % 5
            let h = index == 49 ? 3024 : 5 + index % 3
            let url = root.appendingPathComponent("source-\(index).png")
            try fixture(url, width: w, height: h)
            let input = try BatchCutoutImageVerifier.inspectInput(url, batchID: batch.id, itemID: item.id)
            try require(input.upright.width == w && input.upright.height == h, "incorrect source geometry")
            originals.append((url, input.file))
            try await store.stage(source: url, receipt: input)
            try await store.render(item.id) { source, destination, input, options, budget in
                let authored = try matte(width: input.upright.width, height: input.upright.height)
                return try BatchCutoutRenderer.diagnosticRender(source: source, destination: destination,
                    input: input, options: options, byteBudget: budget, mask: authored)
            }
        }
        let restored = try await BatchCutoutDiskStore.open(root: root.appendingPathComponent("jobs"), batchID: batch.id, verifier: BatchCutoutImageVerifier.disk)
        let files = try await restored.publicFiles(), state = await restored.snapshot()
        try require(files.count == 50 && Set(files.values).count == 50 && state.readyIDs.count == 50, "50 results missing or duplicated")
        for (index, item) in state.items.enumerated() {
            guard let receipt = item.result, let file = files[item.id] else { throw Failure(detail: "missing verified output") }
            try require(receipt.output == receipt.input.upright, "source resolution changed")
            try validatePlain(file, width: receipt.output.width, height: receipt.output.height)
            try require(try BatchCutoutImageVerifier.identity(originals[index].0) == originals[index].1, "original bytes changed")
        }
        // Independent edge sticker: x=0 subject, pad=radius1+margin2.
        let source = root.appendingPathComponent("edge.png"), output = root.appendingPathComponent("sticker.png")
        try fixture(source, width: 7, height: 5)
        let input = try BatchCutoutImageVerifier.inspectInput(source, batchID: UUID(), itemID: UUID())
        let sticker = try BatchCutoutRenderer.diagnosticRender(source: source, destination: output, input: input,
            options: .init(style: .sticker, radius: 1, margin: 2)!, byteBudget: 1_000_000, mask: matte(width: 7, height: 5))
        try require(sticker.output.width == 9 && sticker.output.height == 9, "edge outline cropped or subject scaled")
        let edge = try pixel(output, x: 2, y: 4), corner = try pixel(output, x: 0, y: 0)
        try require(edge.alpha >= 250 && edge.red >= 250 && edge.green >= 250 && edge.blue >= 250 && corner.alpha == 0,
                    "edge halo or transparent outer margin incorrect")
        try require(try BatchCutoutImageVerifier.identity(source) == input.file, "sticker source changed")
        // A non-square mirror/transverse TIFF is a lossless EXIF witness.
        let transposed = root.appendingPathComponent("mirror.tiff"), transposedPNG = root.appendingPathComponent("mirror.png")
        try fixture(transposed, width: 7, height: 5, orientation: 7, type: .tiff)
        let oriented = try BatchCutoutImageVerifier.inspectInput(transposed, batchID: UUID(), itemID: UUID())
        try require(oriented.upright.width == 5 && oriented.upright.height == 7, "EXIF 7 dimensions not upright")
        let mirroredResult = try BatchCutoutRenderer.diagnosticRender(source: transposed, destination: transposedPNG, input: oriented,
            options: .init(style: .transparentPNG)!, byteBudget: 1_000_000, mask: matte(width: 5, height: 7, orientation: .rightMirrored))
        try require(mirroredResult.output == oriented.upright, "EXIF 7 result size")
        let reflected = try pixel(transposedPNG, x: 2, y: 6), reflectedHole = try pixel(transposedPNG, x: 2, y: 5)
        try require(reflected.red >= 253 && reflected.alpha == 255 && reflectedHole.alpha == 0, "mirror/transverse pixel mapping failed")
        return "BATCH_CUTOUT_RENDER_V1: actual ImageIO 50/50 synthetic-matte PNG encode/decode and durable reopen (including 4032×3024); alpha, opaque RGB, exact source geometry, EXIF7 mirror, edge sticker, input digest verified; Vision invocations=0. \(Int(((clock.systemUptime-start)*1000).rounded()))ms total, Simulator diagnostic, not XS Max performance."
    }
}
#endif
