import Foundation
import CoreImage
import EditingCore

/// Strokes and taps live in the upright source coordinate system, independent
/// of the current crop and preview resolution. No pixel buffers in undo history.
struct MaskStroke: Equatable, Sendable {
    let points: [CGPoint]
    let diameter: CGFloat // fraction of the source's short side
    let restore: Bool
}

/// History retains the provider copy. The lab only caches one decoded
/// background and can re-open an earlier one on Undo.
struct StudioBackground: Equatable, Sendable {
    let file: PickerOwnedFile
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.file.url == rhs.file.url }
}

struct StudioRecipe: Equatable, Sendable {
    var edit = PhotoEdit()
    var background: StudioBackground?
    var subjects: [CGPoint]? // nil = no AI, empty = all instances
    var strokes: [MaskStroke] = []
    var retouches: [RetouchSpot] = []
    var markup: [MarkupStroke] = []

    /// Display the underlying alpha mask, not the chosen fill. This
    /// transient copy never enters history or the exported recipe.
    func maskEditingPreview() -> Self {
        var preview = self
        preview.background = nil
        preview.edit.backdrop = .clear
        preview.edit.outline = 0
        preview.edit.edge = 0
        preview.markup = []
        return preview
    }
    var hasMask: Bool { subjects != nil || !strokes.isEmpty }
}

enum StudioIssue: LocalizedError {
    case mask, input, strokeLimit
    var errorDescription: String? {
        switch self {
        case .mask: return "Couldn’t render the brush mask. Try a smaller photo."
        case .input: return "This image couldn’t be opened. Try a local file from Photos or Files."
        case .strokeLimit: return "This photo has 200 brush strokes. Undo a stroke or clear the mask to continue."
        }
    }
}

struct StudioResult: Identifiable {
    let url: URL
    let width: Int
    let height: Int
    /// Describes the actual source used to encode this immutable output.
    /// This is not a claim that arbitrary photos are anonymized.
    let omitsTimelinePrivacyMask: Bool
    var id: URL { url }
    init(url: URL, width: Int, height: Int, omitsTimelinePrivacyMask: Bool = false) {
        self.url = url; self.width = width; self.height = height
        self.omitsTimelinePrivacyMask = omitsTimelinePrivacyMask
    }
}

/// One serial renderer per session. A slider queue can be cancelled before it
/// reaches Core Image. Vision sees the same bounded upright pixels on every tap.
actor StudioLab {
    private let renderer = PhotoRenderer()
    private var preview: CGImage?
    // One bounded export-resolution decode is admitted on demand for Auto.
    // Released on leaving Retouch or a source change; history stores no image.
    private var retouchDetail: CGImage?
    private var ownedFile: PickerOwnedFile?
    private var sourceURL: URL?
    private var sourceGeneration = UUID()
    private var omitsTimelinePrivacyMask = false
    private var vision = MaskInference<MagneticCutout>()
    private var lastSelection: [CGPoint]?
    private var lastMask: CIImage?
    private var correctedMask: (subjects: [CGPoint]?, strokes: [MaskStroke], mask: CIImage)?
    private var backgroundPreview: (url: URL, image: CGImage)?

    func background(_ source: StudioBackground, export: Bool) throws -> CGImage {
        let url = source.file.url
        if !export, let cached = backgroundPreview, cached.url == url { return cached.image }
        let image = try renderer.load(url, maxPixelSize: export ? 4096 : 1600)
        if !export { backgroundPreview = (url, image) }
        return image
    }

    func open(url: URL, owner: PickerOwnedFile?, omitsTimelinePrivacyMask: Bool = false) throws -> (CGImage, CGSize) {
        try Task.checkCancellation()
        let input = try renderer.load(url, maxPixelSize: 1600)
        try Task.checkCancellation()
        // Cache identity belongs to this source, never to the session alone.
        sourceGeneration = UUID()
        let previousVision = vision
        vision = MaskInference<MagneticCutout>()
        Task { await previousVision.retire() }
        lastSelection = nil; lastMask = nil
        correctedMask = nil; backgroundPreview = nil; retouchDetail = nil
        ownedFile = owner
        sourceURL = url
        self.omitsTimelinePrivacyMask = omitsTimelinePrivacyMask
        preview = input
        let dimensions = renderer.uprightDimensions(url) ?? CGSize(width: input.width, height: input.height)
        return (input, dimensions)
    }

    func sampleRetouch(target: CGPoint, radius: Double, softness: Double,
                       originalPixels: CGSize, matchLighting: Bool, avoiding: [RetouchTarget]) throws -> RetouchSpot? {
        guard let preview, let sourceURL else { throw StudioIssue.input }
        let image: CGImage
        let previewSide = max(preview.width, preview.height)
        // If metadata is absent, a capped proxy could conceal a larger
        // source. Verify the export-resolution decode in that case too.
        if previewSide >= 1600 || max(originalPixels.width, originalPixels.height) > CGFloat(previewSide) {
            if let retouchDetail {
                image = retouchDetail
            } else {
                let detail = try renderer.load(sourceURL, maxPixelSize: 4096)
                try Task.checkCancellation()
                retouchDetail = detail
                image = detail
            }
        } else {
            image = preview
        }
        return try RetouchSampler.suggest(image: image, target: target, radius: radius,
                                          softness: softness, originalPixels: originalPixels, matchLighting: matchLighting, avoiding: avoiding)
    }

    /// Bounded batch over one owned image. All queued targets are known
    /// defects before searching the first one; none may be its donor.
    func sampleRetouchBatch(targets: [CGPoint], radius: Double, softness: Double,
                            originalPixels: CGSize, matchLighting: Bool,
                            earlier: [RetouchTarget]) throws -> RetouchBatchOutcome {
        guard !targets.isEmpty, targets.count <= RetouchStroke.maximum,
              earlier.count < RetouchSpot.limit else { throw RetouchFailure.limit }
        let queued = targets.compactMap { RetouchTarget(point: $0, radius: radius) }
        guard queued.count == targets.count else { throw RetouchFailure.render }
        // Even points skipped because of capacity are known defects, so
        // keep all eight queued targets out of every donor disk.
        let exclusions = earlier + queued
        return try RetouchBatchOutcome.evaluate(targets: targets, capacity: RetouchSpot.limit - earlier.count) { target in
            try sampleRetouch(target: target, radius: radius, softness: softness,
                              originalPixels: originalPixels, matchLighting: matchLighting,
                              avoiding: exclusions)
        }
    }

    func releaseRetouchDetail() { retouchDetail = nil }

    func detectPhotoBorders() throws -> UnitRegion? {
        guard let sourceURL else { throw StudioIssue.input }
        try Task.checkCancellation()
        return try MediaAnalysis.analyzeStill(sourceURL)
    }

    func thumbnails() throws -> [PhotoLook:CGImage] {
        guard let preview else { throw StudioIssue.input }
        return try renderer.thumbnails(preview)
    }

    func select(_ points: [CGPoint]) async throws -> CIImage {
        try Task.checkCancellation()
        if points == lastSelection, let lastMask { return lastMask }
        guard let preview else { throw StudioIssue.input }
        let generation = sourceGeneration
        let sourceInference = vision
        let detector = try await sourceInference.value { try await MagneticCutout(image: preview) }
        try Task.checkCancellation()
        guard sourceGeneration == generation else { throw CancellationError() }
        let mask = try await detector.mask(at: points)
        try Task.checkCancellation()
        guard sourceGeneration == generation else { throw CancellationError() }
        lastMask = mask
        lastSelection = points
        correctedMask = nil
        return mask
    }

    private func render(_ recipe: StudioRecipe, export: Bool, reveal: Bool = false) async throws -> (CGImage, MaskRevealFrame?) {
        try Task.checkCancellation()
        guard let preview, let sourceURL else { throw StudioIssue.input }
        let generation = sourceGeneration
        var mask: CIImage?
        if let points = recipe.subjects {
            mask = try await select(points)
        } else if lastSelection != nil {
            lastSelection = nil
            lastMask = nil
            correctedMask = nil
        }
        try Task.checkCancellation()
        guard sourceGeneration == generation else { throw CancellationError() }
        let realSelection = mask
        let image: CGImage
        if export {
            if let retouchDetail { image = retouchDetail }
            else { image = try renderer.load(sourceURL, maxPixelSize: 4096) }
        } else { image = preview }
        if !recipe.strokes.isEmpty {
            if !export, let correctedMask, recipe.subjects == correctedMask.subjects,
               recipe.strokes == correctedMask.strokes {
                mask = correctedMask.mask
            } else {
                if export, let base = mask { mask = try renderer.alignedMask(base, to: image) }
                mask = try Self.paint(recipe.strokes, over: mask, width: image.width, height: image.height)
                if !export, let mask {
                    correctedMask = (recipe.subjects, recipe.strokes, mask)
                }
            }
        }
        try Task.checkCancellation()
        let replacement = try recipe.background.flatMap { source -> CGImage? in
            guard mask != nil else { return nil }
            return try background(source, export: export)
        }
        let rendered = try renderer.render(image, edit: recipe.edit, mask: mask,
                                           backgroundImage: replacement, retouches: recipe.retouches, markup: recipe.markup)
        // Optional decoration must never cause a successful edit to fail.
        // Use the real selection before manual corrections, never output alpha.
        let frame: MaskRevealFrame? = reveal && !export ? realSelection.flatMap {
            try? renderer.maskReveal($0, image: image, edit: recipe.edit)
        } : nil
        try Task.checkCancellation()
        guard sourceGeneration == generation else { throw CancellationError() }
        return (rendered, frame)
    }

    func display(_ recipe: StudioRecipe) async throws -> CGImage {
        try await render(recipe, export: false).0
    }

    func displayReveal(_ recipe: StudioRecipe) async throws -> (CGImage, MaskRevealFrame?) {
        try await render(recipe, export: false, reveal: true)
    }

    func export(_ recipe: StudioRecipe) async throws -> StudioResult {
        let generation = sourceGeneration
        let sourceOmitsMask = omitsTimelinePrivacyMask
        let image = try await render(recipe, export: true).0
        try Task.checkCancellation()
        guard sourceGeneration == generation else { throw CancellationError() }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Angel-Photo-" + UUID().uuidString,
                                                                  isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("Angel-Photo.png")
        do {
            try renderer.writePNG(image, to: url)
            try Task.checkCancellation()
            return StudioResult(url: url, width: image.width, height: image.height,
                                omitsTimelinePrivacyMask: sourceOmitsMask)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    // Draw the base into a single-channel bitmap first. Coverage is data, not
    // display color. A manual-only eraser starts on a fully opaque matte.
    private static func paint(_ strokes: [MaskStroke], over base: CIImage?,
                              width: Int, height: Int) throws -> CIImage {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw StudioIssue.mask }
        if let base {
            let context = maskContext
            guard let cg = context.createCGImage(base, from: base.extent, format: .L8,
                                                  colorSpace: CGColorSpaceCreateDeviceGray()) else {
                throw StudioIssue.mask
            }
            bitmap.draw(cg, in: bounds)
        } else {
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(bounds)
        }
        bitmap.setLineCap(.round)
        bitmap.setLineJoin(.round)
        bitmap.translateBy(x: 0, y: bounds.height)
        bitmap.scaleBy(x: 1, y: -1)
        func pixel(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * bounds.width, y: p.y * bounds.height) }
        for stroke in strokes {
            try Task.checkCancellation()
            guard let first = stroke.points.first else { continue }
            let diameter = max(1, stroke.diameter * min(bounds.width, bounds.height))
            let gray: CGFloat = stroke.restore ? 1 : 0
            let p = pixel(first)
            bitmap.setFillColor(gray: gray, alpha: 1)
            bitmap.fillEllipse(in: CGRect(x: p.x - diameter/2, y: p.y - diameter/2,
                                          width: diameter, height: diameter))
            bitmap.setStrokeColor(gray: gray, alpha: 1)
            bitmap.setLineWidth(diameter)
            bitmap.move(to: p)
            for point in stroke.points.dropFirst() { bitmap.addLine(to: pixel(point)) }
            bitmap.strokePath()
        }
        guard let painted = bitmap.makeImage() else { throw StudioIssue.mask }
        return CIImage(cgImage: painted, options: [.colorSpace: NSNull()])
    }

    private static let maskContext = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

#if DEBUG
    static func qualifyBrush() throws -> String {
        let erase = MaskStroke(points: [CGPoint(x: 0.2, y: 0.25), CGPoint(x: 0.8, y: 0.25)],
                               diameter: 0.2, restore: false)
        let restore = MaskStroke(points: [CGPoint(x: 0.5, y: 0.25)], diameter: 0.1, restore: true)
        let base = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 50, height: 50))
        let mask = try paint([erase, restore], over: base, width: 100, height: 100)
        func sample(_ x: Int, _ y: Int) -> UInt8 {
            var value: UInt8 = 0
            maskContext.render(mask, toBitmap: &value, rowBytes: 1,
                               bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .L8, colorSpace: nil)
            return value
        }
        guard sample(25, 75) < 10, sample(50, 75) > 245, sample(25, 25) > 245 else { throw StudioIssue.mask }
        return "Photo studio: erased, restored and verified the upright mask in source coordinates."
    }
#endif
}
