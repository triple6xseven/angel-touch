import SwiftUI
@preconcurrency import AVFoundation
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
@preconcurrency import Vision
import EditingCore

struct PrivacyMaskRequest: Identifiable {
    let clip: Clip
    let asset: MediaAsset
    var id: UUID { clip.id }
}

enum PrivacyTracker {
    enum Issue: LocalizedError {
        case noFrame, tooLong, lost, noFace
        var errorDescription: String? {
            switch self {
            case .noFrame: return "A suitable raw source frame could not be decoded."
            case .tooLong: return "Tracking supports up to 30 seconds. Split the video into shorter clips."
            case .lost: return "Tracking lost the selected object. No partial track was applied. Split the clip or use a fixed cover."
            case .noFace: return "No face was detected in this frame. Choose the region manually."
            }
        }
    }

    private static func generator(_ url: URL, maximumDimension: Int = 512) -> AVAssetImageGenerator {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let generator = AVAssetImageGenerator(asset: asset)
        // The native mask is placed in raw-source coordinates, before the
        // source's orientation/crop. Never display-transform the picker.
        generator.appliesPreferredTrackTransform = false
        generator.apertureMode = .encodedPixels
        generator.maximumSize = CGSize(width: maximumDimension, height: maximumDimension)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 20)
        return generator
    }

    private static func decode(_ generator: AVAssetImageGenerator, tick: Int64,
                               start: Int64, end: Int64, maximumDimension: Int = 512) async throws -> (CGImage, CMTime) {
        try Task.checkCancellation()
        let time = CMTime(value: tick, timescale: Project.timescale)
        let (image, actual) = try await generator.image(at: time)
        guard actual.isNumeric, actual >= CMTime(value: start, timescale: Project.timescale),
              actual < CMTime(value: end, timescale: Project.timescale),
              image.width > 0, image.height > 0, image.width <= maximumDimension, image.height <= maximumDimension
        else { throw Issue.noFrame }
        try Task.checkCancellation()
        return (image, actual)
    }

    @MainActor static func sample(_ request: PrivacyMaskRequest, offset: Int64, maximumDimension: Int = 512) async throws -> CGImage {
        let limit=min(PrivacyPlateOCR.maximumDimension,max(1,maximumDimension))
        if request.asset.kind == .image {
            guard let image = try await MediaAnalysis.previewThumbnail(asset: request.asset, clip: request.clip, maximumDimension: limit)
            else { throw Issue.noFrame }
            return image
        }
        let url = try MediaPipeline.mediaURL(for: request.asset)
        let start = request.clip.sourceStartTicks, end = start + request.clip.sourceDurationTicks
        let tick = start + max(0, min(request.clip.sourceDurationTicks - 1, offset))
        let task = Task.detached(priority: .userInitiated) {
            let g = generator(url,maximumDimension:limit)
            defer { g.cancelAllCGImageGeneration() }
            return try await decode(g, tick: tick, start: start, end: end,maximumDimension:limit).0
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private static func visionRect(_ region: UnitRegion) -> CGRect {
        CGRect(x: region.x, y: 1 - region.y - region.height, width: region.width, height: region.height)
    }

    private static func padded(_ rect: CGRect, margin: CGFloat) -> UnitRegion? {
        guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else { return nil }
        let left = max(0, rect.minX - margin * rect.width)
        let top = max(0, 1 - rect.maxY - margin * rect.height)
        let right = min(1, rect.maxX + margin * rect.width)
        let bottom = min(1, 1 - rect.minY + margin * rect.height)
        return UnitRegion(x: Double(left), y: Double(top),
                          width: Double(min(right - left, 1 - left)),
                          height: Double(min(bottom - top, 1 - top)))
    }

    static func findFace(_ image: CGImage) async throws -> UnitRegion {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let face = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([face])
            guard let largest = face.results?.max(by: {
                $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
            }), let result = padded(largest.boundingBox, margin: 0.2), result.width >= 0.03, result.height >= 0.03 else { throw Issue.noFace }
            return result
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    /// Track the user-selected region locally over a bounded clip. Reject a
    /// low-confidence, repeated or missing observation rather than silently
    /// publishing a partial track. Sampled tracking still needs review.
    @MainActor static func track(_ request: PrivacyMaskRequest, initial: UnitRegion) async throws -> [PrivacyMask.Sample] {
        let duration = request.clip.sourceDurationTicks
        guard request.asset.kind == .video, duration >= 120,
              duration <= 30 * Int64(Project.timescale) else { throw Issue.tooLong }
        let start = request.clip.sourceStartTicks, end = start + duration
        let url = try MediaPipeline.mediaURL(for: request.asset)
        let worker = Task.detached(priority: .userInitiated) {
            let g = generator(url)
            defer { g.cancelAllCGImageGeneration() }
            let handler = VNSequenceRequestHandler()
            let observed = VNDetectedObjectObservation(boundingBox: visionRect(initial))
            let tracker = VNTrackObjectRequest(detectedObjectObservation: observed)
            tracker.trackingLevel = .accurate
            var times = Array(stride(from: start, to: end - 1, by: 100))
            if times.last != end - 1 { times.append(end - 1) }
            var observations: [PrivacyMask.Sample] = []
            var priorTime: CMTime?
            for tick in times {
                let (frame, actual) = try await decode(g, tick: tick, start: start, end: end)
                // The very last requested tick may use the same presentation
                // frame as the previous observation. Retain the last region
                // only for that final sub-frame interval, never elsewhere.
                if let priorTime, actual <= priorTime {
                    guard tick == end - 1, actual == priorTime, let last = observations.last
                    else { throw Issue.lost }
                    observations.append(.init(tick: tick, region: last.region))
                    continue
                }
                try handler.perform([tracker], on: frame, orientation: .up)
                guard let result = tracker.results?.first as? VNDetectedObjectObservation,
                      result.confidence >= 0.6,
                      let region = padded(result.boundingBox, margin: 0.2),
                      region.width >= 0.01, region.height >= 0.01
                else { throw Issue.lost }
                tracker.inputObservation = result
                priorTime = actual
                observations.append(.init(tick: tick, region: region))
            }
            guard let last = observations.last else { throw Issue.lost }
            observations.append(.init(tick: end, region: last.region))
            guard PrivacyMask(style: .blur, region: initial, samples: observations) != nil
            else { throw Issue.lost }
            try Task.checkCancellation()
            return observations
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }
}

private actor PrivacyPreview {
    private let context = CIContext(options: [.cacheIntermediates: false])
    func render(_ input: CGImage, region: UnitRegion, style: PrivacyMask.Style) throws -> CGImage {
        try Task.checkCancellation()
        let image = CIImage(cgImage: input)
        let masked = try PrivacyFilter.apply(image, region: region, style: style)
        guard let output = context.createCGImage(masked, from: image.extent) else { throw PrivacyFilter.Issue.render }
        return output
    }
}

struct PrivacyMaskPanel: View {
    @Environment(\.editorPalette) private var palette
    private struct PreviewKey: Equatable {
        let offset: Int64; let region: UnitRegion; let style: PrivacyMask.Style; let frameToken: UUID
    }
    let request: PrivacyMaskRequest
    let apply: (PrivacyMask?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var style: PrivacyMask.Style
    @State private var x: Double
    @State private var y: Double
    @State private var width: Double
    @State private var height: Double
    @State private var samples: [PrivacyMask.Sample]
    @State private var offset: Double = 0
    @State private var raw: CGImage?
    @State private var masked: CGImage?
    @State private var frameTick: Int64?
    @State private var maskedKey: PreviewKey?
    @State private var issue: String?
    @State private var work: Task<Void, Never>?
    @State private var frameToken=UUID()
    @State private var plateProposals:[PrivacyPlateProposal]=[]
    @State private var showMask = true
    @State private var renderer = PrivacyPreview()

    init(request: PrivacyMaskRequest, apply: @escaping (PrivacyMask?) -> Void) {
        self.request = request; self.apply = apply
        let mask = request.clip.privacyMask
        let region = mask?.region ?? UnitRegion(x: 0.35, y: 0.25, width: 0.3, height: 0.3) ?? .full
        _style = State(initialValue: mask?.style ?? .blur)
        _x = State(initialValue: region.x); _y = State(initialValue: region.y)
        _width = State(initialValue: region.width); _height = State(initialValue: region.height)
        _samples = State(initialValue: mask?.samples ?? [])
    }

    private var tick: Int64 {
        let last = max(0, request.clip.sourceDurationTicks - 1)
        if offset <= 0 { return 0 }
        if offset >= 1 { return last }
        let value = (offset * Double(last)).rounded()
        guard value.isFinite, value >= 0, value < Double(Int64.max) else { return last }
        return min(last, Int64(value))
    }
    private var region: UnitRegion {
        UnitRegion(x: min(x, 1 - width), y: min(y, 1 - height), width: width, height: height) ?? .full
    }
    private var mask: PrivacyMask? { PrivacyMask(style: style, region: region, samples: samples) }
    private var previewKey: PreviewKey {
        PreviewKey(offset: tick, region: mask?.region(at: Double(request.clip.sourceStartTicks) + Double(tick)) ?? region, style: style,frameToken:frameToken)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Privacy mask").font(.title2.weight(.bold))
                    Text("Cover a face, number plate or another region of the original picture. The source itself remains unchanged.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    preview
                    Toggle("Show masked preview", isOn: $showMask).tint(palette.mint)
                    Picker("Mask style", selection: $style) {
                        Text("Blur").tag(PrivacyMask.Style.blur)
                        Text("Pixelate").tag(PrivacyMask.Style.pixelate)
                        Text("Opaque cover").tag(PrivacyMask.Style.cover)
                    }.pickerStyle(.segmented)
                    if request.asset.kind == .video {
                        Slider(value: $offset, in: 0...1).accessibilityLabel("Review source time")
                        Text("Source position: \(Double(tick) / Double(Project.timescale), specifier: "%.2f")s")
                            .font(.caption.monospacedDigit())
                    }
                    if samples.isEmpty {
                        control("Horizontal position", value: $x, bounds: 0...max(0.001, 1 - width))
                        control("Vertical position", value: $y, bounds: 0...max(0.001, 1 - height))
                        control("Width", value: $width, bounds: 0.03...1)
                        control("Height", value: $height, bounds: 0.03...1)
                    } else {
                        Label("Tracked region — review every frame", systemImage: "checkmark.circle")
                            .font(.subheadline).foregroundStyle(palette.mint)
                        Button("Use a fixed region instead") { samples = []; offset = 0 }
                            .buttonStyle(.bordered)
                    }
                    VStack(alignment:.leading,spacing:8) {
                        HStack(spacing:8) {
                            Button("Find face", systemImage: "person.crop.rectangle") { findFace() }
                                .disabled(raw == nil || work != nil || frameTick != tick || !samples.isEmpty)
                            Button("Find plates", systemImage: "rectangle.and.text.magnifyingglass") { findPlates() }
                                .disabled(raw == nil || work != nil || frameTick != tick || !samples.isEmpty)
                        }
                        if request.asset.kind == .video {
                            Button("Track selected region", systemImage: "viewfinder") { track() }
                                .disabled(work != nil || tick != 0 || !samples.isEmpty || frameTick != tick || request.clip.sourceDurationTicks > 18000)
                        }
                    }.buttonStyle(.bordered)
                    if !plateProposals.isEmpty && frameTick==tick && samples.isEmpty {
                        Text("Possible plate regions. Choose one and verify the whole plate is covered.")
                            .font(.caption).foregroundStyle(.secondary)
                        ScrollView(.horizontal,showsIndicators:false) {
                            HStack(spacing:6) {
                                ForEach(plateProposals.indices,id:\.self) { i in
                                    Button {choosePlate(i)} label:{
                                        Label("Region \(i+1)",systemImage:region==plateProposals[i].region ? "checkmark.circle.fill":"rectangle.dashed")
                                            .font(.caption.weight(.semibold)).frame(minHeight:44)
                                    }.buttonStyle(.bordered).tint(palette.mint)
                                }
                            }
                        }.disabled(work != nil)
                    }
                    if work != nil {
                        HStack { ProgressView(); Text("Analyzing locally"); Spacer(); Button("Cancel") { work?.cancel() } }
                    }
                    if let issue { Text(issue).font(.footnote).foregroundStyle(.orange) }
                    Text("Tracking is sampled and may miss motion or occlusion. Review the entire exported video. Blur and pixelation are not guaranteed anonymity; opaque cover is strongest. Original source-frame tools intentionally remain unmasked.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if request.clip.privacyMask != nil {
                        Button("Remove privacy mask", role: .destructive) { apply(nil); dismiss() }
                    }
                }.padding(16).frame(maxWidth: 700).frame(maxWidth: .infinity)
            }
            .navigationTitle("Privacy mask").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { if let mask { apply(mask); dismiss() } }
                        .disabled(work != nil || mask == nil || frameTick != tick || maskedKey != previewKey)
                }
            }
        }
        .task(id: tick) {
            let expected = tick; raw = nil; frameTick = nil; frameToken=UUID(); plateProposals=[]
            let token=frameToken
            do {
                try await Task.sleep(for: .milliseconds(90))
                let image = try await PrivacyTracker.sample(request, offset: expected,maximumDimension:PrivacyPlateOCR.maximumDimension)
                try Task.checkCancellation()
                guard frameToken==token,tick==expected else{return}
                raw = image; frameTick = expected
            } catch is CancellationError {} catch { if frameToken==token && tick==expected {issue=error.localizedDescription} }
        }
        .task(id: previewKey) { await renderPreview() }
        .onChange(of: frameTick) { _, _ in
            Task { await renderPreview() }
        }
        .onDisappear { work?.cancel() }
        .presentationDetents([.large])
    }

    @ViewBuilder private var preview: some View {
        if let raw, frameTick == tick {
            let current = showMask && maskedKey == previewKey ? masked : (showMask ? nil : raw)
            if let current {
                Image(decorative: current, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 240).clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel(showMask ? "Masked source frame" : "Original raw source frame")
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 150) }
        } else { ProgressView().frame(maxWidth: .infinity, minHeight: 150) }
    }

    private func renderPreview() async {
        let key = previewKey
        guard let raw, frameTick == key.offset else { return }
        do {
            try await Task.sleep(for: .milliseconds(100))
            let result = try await renderer.render(raw, region: key.region, style: key.style)
            try Task.checkCancellation()
            guard previewKey == key, frameTick == key.offset else { return }
            masked = result; maskedKey = key
        } catch is CancellationError {} catch { issue = error.localizedDescription }
    }

    private func control(_ title: String, value: Binding<Double>, bounds: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { Text(LocalizedStringKey(title)); Spacer(); Text("\(Int(value.wrappedValue * 100))%").monospacedDigit() }
            Slider(value: value, in: bounds, step: 0.01)
                .tint(palette.mint).accessibilityLabel(title)
                .onChange(of: value.wrappedValue) { _, _ in
                    x = max(0, min(x, 1 - width)); y = max(0, min(y, 1 - height))
                }
        }.font(.caption)
    }

    private func findFace() {
        guard work == nil, frameTick==tick, samples.isEmpty,let raw else { return }
        let expected = tick,token=frameToken,seed=region
        plateProposals=[]
        work = Task {
            defer { work = nil }
            do {
                let face = try await PrivacyTracker.findFace(raw)
                try Task.checkCancellation()
                guard expected == tick,frameToken==token,frameTick==expected,region==seed,samples.isEmpty else { return }
                x = face.x; y = face.y; width = face.width; height = face.height; issue = nil
            } catch is CancellationError {} catch {
                if token==frameToken,expected==tick {issue=error.localizedDescription}
            }
        }
    }

    private func findPlates() {
        guard work==nil,frameTick==tick,samples.isEmpty,let raw else{return}
        let expected=tick,token=frameToken
        plateProposals=[];issue=nil
        work=Task {
            defer {work=nil}
            do {
                let orientation=try await PrivacyPlateOCR.orientation(for:request)
                let result=try await PrivacyPlateOCR.scan(raw,orientation:orientation)
                try Task.checkCancellation()
                guard token==frameToken,expected==tick,frameTick==expected,samples.isEmpty else{return}
                plateProposals=result.proposals
                if plateProposals.isEmpty {issue=String(localized:"No reliable plate text found. Choose the region manually.")}
            } catch is CancellationError {} catch {
                if token==frameToken,expected==tick {issue=String(localized:"Local plate suggestions are unavailable. Choose the region manually.")}
            }
        }
    }

    private func choosePlate(_ i:Int) {
        guard plateProposals.indices.contains(i),work==nil,frameTick==tick,samples.isEmpty else{return}
        let r=plateProposals[i].region
        // Explicit selection changes only the proposed preview region.
        // Apply remains a separate action; users can edit/track afterwards.
        x=r.x;y=r.y;width=r.width;height=r.height;issue=nil
    }

    private func track() {
        guard work == nil, tick == 0 else { return }
        let seed = region
        plateProposals=[]
        work = Task {
            defer { work = nil }
            do {
                let result = try await PrivacyTracker.track(request, initial: seed)
                try Task.checkCancellation()
                guard region == seed else { return }
                samples = result; offset = 0; issue = nil
            } catch is CancellationError {} catch { issue = error.localizedDescription }
        }
    }
}
