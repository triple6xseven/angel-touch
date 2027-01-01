// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreImage
@preconcurrency import CoreGraphics
import CoreVideo
import EditingCore

private enum GradeRenderIssue: LocalizedError {
    case invalidInstruction, unsupportedContext, unsupportedSource, missingSource
    case frameBudget, cannotRender

    var errorDescription: String? {
        switch self {
        case .invalidInstruction: return "The color grade composition instruction is invalid."
        case .unsupportedContext: return "The color grade renderer requires an unscaled, square-pixel render canvas."
        case .unsupportedSource: return "Color grading requires a full-size, stable square-pixel SDR source frame."
        case .missingSource: return "An active color grade layer has no decoded source frame."
        case .frameBudget: return "The active graded picture layers exceed the native rendering budget. Use a smaller source or fewer simultaneous layers."
        case .cannotRender: return "The native color grade frame could not be rendered."
        }
    }
}

/// Pure image graph creation. These coefficients operate on unencoded linear
/// SDR RGB; the caller must render in a linear-sRGB/Rec.709-primary working
/// color space. A nil/neutral grade returns the original image, untouched.
enum GradeFilter {
    fileprivate struct Vectors: @unchecked Sendable {
        let red: CIVector
        let green: CIVector
        let blue: CIVector
        let bias: CIVector

        init(_ grade: ClipColorGrade) {
            let matrix = grade.matrix
            func vector(_ row: ClipColorGrade.Row) -> CIVector {
                CIVector(x: CGFloat(row.r), y: CGFloat(row.g), z: CGFloat(row.b), w: 0)
            }
            red = vector(matrix.red)
            green = vector(matrix.green)
            blue = vector(matrix.blue)
            bias = CIVector(x: CGFloat(matrix.red.bias), y: CGFloat(matrix.green.bias),
                            z: CGFloat(matrix.blue.bias), w: 0)
        }
    }

    private static let alpha = CIVector(x: 0, y: 0, z: 0, w: 1)
    private static let minimum = CIVector(x: 0, y: 0, z: 0, w: 0)
    private static let maximum = CIVector(x: 1, y: 1, z: 1, w: 1)

    /// Reusable by the explicit low-resolution before/after UI. No rendering
    /// context or image buffers are created here.
    static func apply(_ image: CIImage, grade: ClipColorGrade?) throws -> CIImage {
        guard let grade, !grade.isNeutral else { return image }
        return try apply(image, vectors: Vectors(grade))
    }

    fileprivate static func apply(_ image: CIImage, vectors: Vectors?) throws -> CIImage {
        guard let vectors else { return image }
        guard !image.extent.isNull, !image.extent.isInfinite, !image.extent.isEmpty,
              let matrix = CIFilter(name: "CIColorMatrix"),
              let clamp = CIFilter(name: "CIColorClamp")
        else { throw GradeRenderIssue.cannotRender }
        // Per-request mutable filters are never shared. The immutable
        // vectors are prepared once per native layer, not per video frame.
        matrix.setValue(image, forKey: kCIInputImageKey)
        matrix.setValue(vectors.red, forKey: "inputRVector")
        matrix.setValue(vectors.green, forKey: "inputGVector")
        matrix.setValue(vectors.blue, forKey: "inputBVector")
        matrix.setValue(alpha, forKey: "inputAVector")
        matrix.setValue(vectors.bias, forKey: "inputBiasVector")
        guard let transformed = matrix.outputImage else { throw GradeRenderIssue.cannotRender }

        // Match the model's final SDR clamp (valid pixel alpha is already
        // 0...1 and the matrix passes it through without a bias).
        clamp.setValue(transformed, forKey: kCIInputImageKey)
        clamp.setValue(minimum, forKey: "inputMinComponents")
        clamp.setValue(maximum, forKey: "inputMaxComponents")
        guard let result = clamp.outputImage, result.extent == image.extent
        else { throw GradeRenderIssue.cannotRender }
        return result
    }
}

/// Raw, top-left AVFoundation coordinates, preserved from ClipGeometry.
/// The instruction precomputes the immutable affine/color parameters; no
/// rendered frames or Core Image contexts are retained by a layer.
struct GradeSubjectMatteSource: Sendable {
    let trackID:CMPersistentTrackID
    let size:CGSize
}

struct GradeCompositionLayer: @unchecked Sendable {
    let trackID: CMPersistentTrackID
    let sourceSize: CGSize
    let sourceCrop: CGRect?
    let transform: CGAffineTransform
    let endTransform: CGAffineTransform?
    let grade: ClipColorGrade?
    let chromaKey: ChromaKeySettings?
    let privacyMask: PrivacyMask?
    let cleanPlatePatch: CleanPlatePatch?
    let subjectMatte:GradeSubjectMatteSource?
    let timeMap: ClipTimeMap?
    let pictureEffects: [TimedPictureEffect]
    fileprivate let vectors: GradeFilter.Vectors?

    init(trackID: CMPersistentTrackID, sourceSize: CGSize, sourceCrop: CGRect?,
         transform: CGAffineTransform, grade: ClipColorGrade?, chromaKey: ChromaKeySettings? = nil,
         endTransform: CGAffineTransform? = nil, privacyMask: PrivacyMask? = nil, cleanPlatePatch: CleanPlatePatch? = nil,
         timeMap: ClipTimeMap? = nil, pictureEffects: [TimedPictureEffect] = [], subjectMatte:GradeSubjectMatteSource? = nil) {
        self.trackID = trackID
        self.sourceSize = sourceSize
        self.sourceCrop = sourceCrop
        self.transform = transform
        self.endTransform = endTransform == transform ? nil : endTransform
        self.grade = grade
        self.chromaKey = chromaKey
        self.privacyMask = privacyMask
        self.cleanPlatePatch = cleanPlatePatch
        self.subjectMatte=subjectMatte
        self.timeMap = timeMap
        self.pictureEffects = pictureEffects
        self.vectors = grade.flatMap { $0.isNeutral ? nil : GradeFilter.Vectors($0) }
    }
}

/// AVFoundation calls a custom compositor only for non-passthrough
/// instructions. Layer order is FRONT to BACK, the same as the existing
/// native AVVideoComposition instructions. A black plate, if supplied,
/// must be a neutral layer; an explicit empty stack renders opaque black.
final class GradeVideoInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let canvasSize: CGSize
    let layers: [GradeCompositionLayer]
    let enablePostProcessing = false
    let containsTweening: Bool
    let dip: DipWindow?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let requiredSourceTrackIDs: [NSValue]?
    fileprivate let mappings: Result<[GradeFrameMapping], Error>

    init(timeRange: CMTimeRange, canvasSize: CGSize, layers: [GradeCompositionLayer],
         dip: DipWindow? = nil, requiresFrameTicks: Bool = false) {
        self.timeRange = timeRange
        self.canvasSize = canvasSize
        self.layers = layers
        self.dip = dip
        self.containsTweening = dip != nil || requiresFrameTicks || layers.contains { $0.endTransform != nil || $0.privacyMask?.isTracked == true || $0.subjectMatte != nil || !$0.pictureEffects.isEmpty }
        var seen = Set<CMPersistentTrackID>()
        self.requiredSourceTrackIDs = layers.flatMap { layer->[CMPersistentTrackID] in
            [layer.trackID] + (layer.subjectMatte.map {[$0.trackID]} ?? [])
        }.compactMap { id->NSValue? in
            seen.insert(id).inserted ? NSNumber(value:id) : nil
        }
        // Preserve the actual failure for the native request. Never fall
        // back to a default transform or skip a layer on geometry errors.
        self.mappings = Result {
            guard timeRange.isValid, timeRange.start.isNumeric, timeRange.duration.isNumeric,
                  timeRange.start >= .zero, timeRange.duration > .zero,
                  CMTimeRangeGetEnd(timeRange).isNumeric,
                  let width = Int(exactly: Double(canvasSize.width)),
                  let height = Int(exactly: Double(canvasSize.height)),
                  width > 0, height > 0, width <= 4096, height <= 4096
            else { throw GradeRenderIssue.invalidInstruction }
            if let dip {
                guard dip.start < dip.cut, dip.cut < dip.end,
                      timeRange.start >= CMTime(value: dip.start, timescale: Project.timescale),
                      CMTimeRangeGetEnd(timeRange) <= CMTime(value: dip.end, timescale: Project.timescale)
                else { throw GradeRenderIssue.invalidInstruction }
            }
            guard layers.count <= 32 else { throw GradeRenderIssue.frameBudget }
            var sourcePixels = 0
            return try layers.map { layer in
                guard layer.trackID != kCMPersistentTrackID_Invalid,
                      let w = Int(exactly: Double(layer.sourceSize.width)),
                      let h = Int(exactly: Double(layer.sourceSize.height)),
                      w > 0, h > 0, w <= 4096, h <= 4096
                else { throw GradeRenderIssue.unsupportedSource }
                sourcePixels += w * h
                if let matte=layer.subjectMatte {
                    guard matte.trackID != layer.trackID,matte.trackID != kCMPersistentTrackID_Invalid,
                          let mw=Int(exactly:matte.size.width),let mh=Int(exactly:matte.size.height),
                          (1...512).contains(mw),(1...512).contains(mh),layer.pictureEffects.isEmpty
                    else{throw GradeRenderIssue.invalidInstruction}
                    sourcePixels += mw*mh
                }
                // Bound the simultaneously referenced source frames in
                // the CI graph. This is a pixel budget, not an assertion
                // about decoder/GPU process memory on the device.
                guard sourcePixels <= 32 * 1024 * 1024 else { throw GradeRenderIssue.frameBudget }
                if let end = layer.endTransform {
                    _ = try GradeFrameGeometry.mapping(sourceSize: layer.sourceSize,
                        canvasSize: canvasSize, rawCrop: layer.sourceCrop, rawToCanvas: end)
                }
                return try GradeFrameGeometry.mapping(sourceSize: layer.sourceSize,
                    canvasSize: canvasSize, rawCrop: layer.sourceCrop, rawToCanvas: layer.transform)
            }
        }
        super.init()
    }

    /// Check the immutable prepared geometry before committing the edit.
    /// A frame request repeats the same Result check for defense in depth.
    func validate() throws { _ = try mappings.get() }

    fileprivate func mapping(at time: CMTime, index: Int, staticMapping: GradeFrameMapping) throws -> GradeFrameMapping {
        let layer = layers[index]
        guard let end = layer.endTransform else { return staticMapping }
        let progress = CMTimeSubtract(time, timeRange.start).seconds / timeRange.duration.seconds
        guard progress.isFinite else { throw GradeRenderIssue.invalidInstruction }
        let fraction = CGFloat(max(0, min(1, progress)))
        func lerp(_ first: CGFloat, _ last: CGFloat) -> CGFloat { first + (last - first) * fraction }
        let start = layer.transform
        // Every motion knot is a positive uniform scale plus translation
        // concatenated onto the same source transform. Interpolation matches
        // the native AVFoundation ramp, including cuts from other lanes.
        let transform = CGAffineTransform(a: lerp(start.a, end.a), b: lerp(start.b, end.b),
                                          c: lerp(start.c, end.c), d: lerp(start.d, end.d),
                                          tx: lerp(start.tx, end.tx), ty: lerp(start.ty, end.ty))
        return try GradeFrameGeometry.mapping(sourceSize: layer.sourceSize, canvasSize: canvasSize,
                                               rawCrop: layer.sourceCrop, rawToCanvas: transform)
    }
}

// AVFoundation's Swift import tightened dictionary values to Sendable in
// newer SDKs. The current Xcode 16.4 CI uses the older Any witness.
#if compiler(>=6.2)
typealias GradePixelAttributes = [String: any Sendable]
#else
typealias GradePixelAttributes = [String: Any]
#endif

/// Serial, asynchronous native compositor shared by preview and export.
/// AVFoundation owns the requests and output pixel-buffer pool. We retain
/// no decoded frame between calls and use one CIContext per compositor.
@objc(GradeVideoCompositor)
final class GradeVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    var sourcePixelBufferAttributes: GradePixelAttributes? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]]
    }

    var requiredPixelBufferAttributesForRenderContext: GradePixelAttributes {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
         kCVPixelBufferMetalCompatibilityKey as String: true,
         kCVPixelBufferIOSurfacePropertiesKey as String: GradePixelAttributes()]
    }

    var supportsWideColorSourceFrames: Bool { false }
    var supportsHDRSourceFrames: Bool { false }

    // Cancellation generations own a group of exactly the requests admitted
    // before cancellation; later AVFoundation requests use a new generation
    // and cannot keep the previous cancellation waiting indefinitely.
    private final class Generation {
        let requests = DispatchGroup()
    }

    private final class Ticket {
        let request: AVAsynchronousVideoCompositionRequest
        let generation: Generation

        init(request: AVAsynchronousVideoCompositionRequest, generation: Generation) {
            self.request = request
            self.generation = generation
        }
    }

    private struct Rendering {
        let context: CIContext
        let outputColorSpace: CGColorSpace
    }

    private let queue = DispatchQueue(label: "io.github.triple6xseven.zxc.grade", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let lock = NSLock()
    private var generation = Generation()
    private var pending: [ObjectIdentifier: Ticket] = [:]
    // Lazy initialization on the worker, not during a UI composition edit.
    // CIContext is immutable; only the serial worker uses this instance.
    private lazy var rendering: Rendering? = {
        guard let working = CGColorSpace(name: CGColorSpace.linearSRGB),
              let output = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return Rendering(context: CIContext(options: [
            .workingColorSpace: working,
            .outputColorSpace: output,
            .cacheIntermediates: false
        ]), outputColorSpace: output)
    }()

    override init() {
        super.init()
        queue.setSpecific(key: queueKey, value: 1)
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        // Do not store a mutable global buffer pool. Each composition
        // request owns its actual renderContext, validated in render().
    }

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        lock.lock()
        let ticket = Ticket(request: asyncVideoCompositionRequest, generation: generation)
        let identity = ObjectIdentifier(ticket)
        generation.requests.enter()
        pending[identity] = ticket
        queue.async { [self] in process(ticket) }
        lock.unlock()
    }

    func cancelAllPendingVideoCompositionRequests() {
        lock.lock()
        let old = generation
        generation = Generation()
        // Queued requests are claimed for cancellation under the same lock
        // used by the worker. Their queued closures subsequently become
        // no-ops; no request is completed twice.
        let cancelled = pending.values.filter { $0.generation === old }
        for ticket in cancelled { pending.removeValue(forKey: ObjectIdentifier(ticket)) }
        lock.unlock()
        for ticket in cancelled {
            ticket.request.finishCancelledRequest()
            old.requests.leave()
        }
        // AVFoundation requires all prior requests to finish or cancel
        // before this method returns. A reentrant call from the serial
        // render queue itself cannot wait on its own active request; any
        // queued tickets were already cancelled above, and the active
        // worker completes at its generation check.
        if DispatchQueue.getSpecific(key: queueKey) == nil { old.requests.wait() }
    }

    private func isCurrent(_ ticket: Ticket) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ticket.generation === generation
    }

    private func process(_ ticket: Ticket) {
        lock.lock()
        let owned = pending.removeValue(forKey: ObjectIdentifier(ticket)) != nil
        lock.unlock()
        guard owned else { return } // already finished by cancellation
        defer { ticket.generation.requests.leave() }
        guard isCurrent(ticket) else {
            ticket.request.finishCancelledRequest()
            return
        }
        autoreleasepool {
            do {
                let frame = try render(ticket)
                if isCurrent(ticket) {
                    ticket.request.finish(withComposedVideoFrame: frame)
                } else {
                    ticket.request.finishCancelledRequest()
                }
            } catch {
                if isCurrent(ticket) { ticket.request.finish(with: error) }
                else { ticket.request.finishCancelledRequest() }
            }
        }
    }

    private func render(_ ticket: Ticket) throws -> CVPixelBuffer {
        let request = ticket.request
        guard let instruction = request.videoCompositionInstruction as? GradeVideoInstruction,
              let rendering else { throw GradeRenderIssue.invalidInstruction }
        let mappings = try instruction.mappings.get()
        let renderContext = request.renderContext
        let canvas = CGRect(origin: .zero, size: instruction.canvasSize)
        // The geometry adapter already maps raw source into the desired
        // canvas once. Do not silently ignore or double-apply an additional
        // AVFoundation renderScale/pixel-aspect/edge transform.
        guard renderContext.size == instruction.canvasSize,
              renderContext.renderScale == 1, renderContext.renderTransform.isIdentity
        else { throw GradeRenderIssue.unsupportedContext }
        guard let output = renderContext.newPixelBuffer(),
              CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(output) == Int(canvas.width),
              CVPixelBufferGetHeight(output) == Int(canvas.height)
        else { throw GradeRenderIssue.cannotRender }

        // Preserve a separate opaque black backdrop. It is not a clip
        // source and must never inherit an exposure or contrast adjustment.
        var composed = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: canvas)
        // Source-over from back to front: instruction order matches the
        // built-in compositor's frontmost-first layer stack.
        for index in instruction.layers.indices.reversed() {
            guard isCurrent(ticket) else { throw CancellationError() }
            let layer = instruction.layers[index]
            let mapping = try instruction.mapping(at: request.compositionTime, index: index, staticMapping: mappings[index])
            guard let sourceBuffer = request.sourceFrame(byTrackID: layer.trackID)
            else { throw GradeRenderIssue.missingSource }
            guard CVPixelBufferGetPixelFormatType(sourceBuffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferGetWidth(sourceBuffer) == Int(layer.sourceSize.width),
                  CVPixelBufferGetHeight(sourceBuffer) == Int(layer.sourceSize.height)
            else { throw GradeRenderIssue.unsupportedSource }
            let original = CIImage(cvPixelBuffer: sourceBuffer)
            guard original.extent == CGRect(origin: .zero, size: layer.sourceSize)
            else { throw GradeRenderIssue.unsupportedSource }
            let source: CIImage
            if let patch = layer.cleanPlatePatch { source = try CleanPlateFilter.apply(original, patch: patch) }
            else { source = original }
            // Apply the source's grade before crop, orientation, resize or
            // compositing. Thus letterbox and any other clip's pixels do not
            // change. Both synchronized views can use this same raw grade.
            let colored = try GradeFilter.apply(source, vectors: layer.vectors)
            let keyed = try GreenScreenFilter.apply(original: source, colored: colored, settings: layer.chromaKey)
            let redacted: CIImage
            if let mask = layer.privacyMask {
                guard let clock = layer.timeMap else { throw PrivacyFilter.Issue.render }
                let elapsed = CMTimeSubtract(request.compositionTime,
                    CMTime(value: clock.timelineStart, timescale: Project.timescale)).seconds
                guard let sourceTick = clock.sourcePosition(elapsedTimelineTicks: elapsed * Double(Project.timescale)),
                      let region = mask.region(at: sourceTick)
                else { throw PrivacyFilter.Issue.render }
                redacted = try PrivacyFilter.apply(keyed, region: region, style: mask.style)
            } else { redacted = keyed }
            let foreground:CIImage
            if let matte=layer.subjectMatte {
                guard let buffer=request.sourceFrame(byTrackID:matte.trackID) else{throw GradeRenderIssue.missingSource}
                foreground=try SubjectMatteFilter.apply(redacted,buffer:buffer,expectedSize:matte.size)
            } else {foreground=redacted}
            let cropped = foreground.cropped(to: mapping.sourceCrop)
            var effected = cropped
            if !layer.pictureEffects.isEmpty {
                guard let clock = layer.timeMap, layer.chromaKey == nil else { throw GradeRenderIssue.invalidInstruction }
                let elapsed = CMTimeSubtract(request.compositionTime,
                    CMTime(value: clock.timelineStart, timescale: Project.timescale)).seconds
                guard elapsed.isFinite else { throw GradeRenderIssue.invalidInstruction }
                let tick = elapsed * Double(Project.timescale)
                for effect in layer.pictureEffects {
                    guard let sample = effect.sample(clock: clock, elapsedTimelineTicks: tick), sample.amount > 0 else { continue }
                    let shutter = effect.style == .cameraMotionBlur ? effect.shutter(clock: clock, elapsedTimelineTicks: tick) : nil
                    effected = try TimedPictureFilter.apply(effected, effect: effect, sample: sample, shutter: shutter)
                }
            }
            let placed = effected.transformed(by: mapping.sourceToCanvas)
                .cropped(to: mapping.destinationClip)
            composed = placed.composited(over: composed)
        }

        // Picture-only transitions run AFTER all source grades
        // and placement, on the full visible picture; captions/audio stay separate.
        if let dip = instruction.dip {
            let time = request.compositionTime
            guard time.isNumeric else { throw GradeRenderIssue.invalidInstruction }
            let amount = dip.amount(at:time.seconds*Double(Project.timescale))
            if amount>0 {
                switch dip.style {
                case .black,.white:
                    let color:CGFloat=dip.style == .white ? 1:0
                    let plate=CIImage(color:CIColor(red:color,green:color,blue:color,alpha:CGFloat(amount))).cropped(to:canvas)
                    composed=plate.composited(over:composed)
                case .softBlur:
                    guard let filter=CIFilter(name:"CIGaussianBlur") else {throw GradeRenderIssue.invalidInstruction}
                    filter.setValue(composed.clampedToExtent(),forKey:kCIInputImageKey)
                    filter.setValue(min(36,Double(min(canvas.width,canvas.height))*0.065)*amount,forKey:kCIInputRadiusKey)
                    guard let blurred=filter.outputImage?.cropped(to:canvas) else {throw GradeRenderIssue.invalidInstruction}
                    composed=blurred
                case .zoom:
                    let s:CGFloat=1+0.28*CGFloat(amount)
                    let transform=CGAffineTransform(a:s,b:0,c:0,d:s,tx:canvas.midX*(1-s),ty:canvas.midY*(1-s))
                    composed=composed.clampedToExtent().transformed(by:transform).cropped(to:canvas)
                    let shade=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:0.25*CGFloat(amount))).cropped(to:canvas)
                    composed=shade.composited(over:composed)
                }
            }
        }
        guard isCurrent(ticket) else { throw CancellationError() }
        // Output is explicitly SDR IEC sRGB (Rec.709 primaries); this must agree with the
        // AVVideoComposition's color properties. CI converts source
        // frames from their indicated colors into linear-sRGB working space.
        CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey,
                              rendering.outputColorSpace, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let destination = CIRenderDestination(pixelBuffer: output)
        destination.colorSpace = rendering.outputColorSpace
        let task = try rendering.context.startTask(toRender: composed.cropped(to: canvas),
                                                  from: canvas, to: destination, at: .zero)
        // Propagate native rendering failures as request errors. Waiting
        // serially also keeps GPU work and output buffers bounded.
        _ = try task.waitUntilCompleted()
        return output
    }
}
