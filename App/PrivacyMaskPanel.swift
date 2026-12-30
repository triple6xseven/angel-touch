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
            case .tooLong: return "Tracking supports clips from 0.2 seconds to 5 minutes. Split longer clips."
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

    struct ReviewedFrame: Sendable {
        let image: CGImage
        let actual: CMTime?
    }

    @MainActor static func sample(_ request: PrivacyMaskRequest, offset: Int64, maximumDimension: Int = 512) async throws -> CGImage {
        (try await sampleFrame(request,offset:offset,maximumDimension:maximumDimension)).image
    }

    @MainActor static func sampleFrame(_ request: PrivacyMaskRequest, offset: Int64, maximumDimension: Int = 512) async throws -> ReviewedFrame {
        let limit=min(PrivacyPlateOCR.maximumDimension,max(1,maximumDimension))
        if request.asset.kind == .image {
            guard let image = try await MediaAnalysis.previewThumbnail(asset: request.asset, clip: request.clip, maximumDimension: limit)
            else { throw Issue.noFrame }
            return ReviewedFrame(image:image,actual:nil)
        }
        let url = try MediaPipeline.mediaURL(for: request.asset)
        let start = request.clip.sourceStartTicks, end = start + request.clip.sourceDurationTicks
        let tick = start + max(0, min(request.clip.sourceDurationTicks - 1, offset))
        let task = Task.detached(priority: .userInitiated) {
            let g = generator(url,maximumDimension:limit)
            defer { g.cancelAllCGImageGeneration() }
            let (image,actual)=try await decode(g,tick:tick,start:start,end:end,maximumDimension:limit)
            return ReviewedFrame(image:image,actual:actual)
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

    /// Track in both directions from the reviewed raw source frame. No
    /// partial path may be admitted if a direction loses the object.
    @MainActor static func track(_ request: PrivacyMaskRequest, initial: UnitRegion,
                                 anchorOffset: Int64 = 0, reviewedTime: CMTime? = nil,
                                 progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> [PrivacyMask.Sample] {
        guard request.asset.kind == .video,
              let plan=PrivacyTrackingPlan(sourceStart:request.clip.sourceStartTicks,
                                          duration:request.clip.sourceDurationTicks,anchorOffset:anchorOffset)
        else { throw Issue.tooLong }
        let url=try MediaPipeline.mediaURL(for:request.asset)
        let worker=Task.detached(priority:.userInitiated) {
            let g=generator(url)
            defer {g.cancelAllCGImageGeneration()}
            let anchorFrame:CGImage
            let anchorActual:CMTime
            if let time=reviewedTime {
                // Use the source PTS actually decoded for the displayed
                // selection, not another nearby frame at the slider tick.
                let requested=CMTime(value:plan.anchor,timescale:Project.timescale)
                let tolerance=CMTime(value:1,timescale:20)
                guard time.isNumeric,time.epoch==0,time>=requested-tolerance,time<=requested+tolerance,
                      time>=CMTime(value:plan.start,timescale:Project.timescale),
                      time<CMTime(value:plan.end,timescale:Project.timescale) else {throw Issue.noFrame}
                g.requestedTimeToleranceBefore = .zero
                g.requestedTimeToleranceAfter = .zero
                let result=try await g.image(at:time)
                guard result.actualTime==time,result.image.width>0,result.image.height>0,
                      max(result.image.width,result.image.height)<=512 else {throw Issue.noFrame}
                anchorFrame=result.image;anchorActual=result.actualTime
                g.requestedTimeToleranceBefore=CMTime(value:1,timescale:20)
                g.requestedTimeToleranceAfter=CMTime(value:1,timescale:20)
            } else {
                let decoded=try await decode(g,tick:plan.anchor,start:plan.start,end:plan.end)
                anchorFrame=decoded.0;anchorActual=decoded.1
            }
            try Task.checkCancellation()
            let total=plan.backward.count+plan.forward.count
            func direction(_ ticks:[Int64],backwards:Bool,completedBefore:Int) async throws -> [PrivacyMask.Sample] {
                guard !ticks.isEmpty else {return []}
                let handler=VNSequenceRequestHandler()
                let tracker=VNTrackObjectRequest(detectedObjectObservation:VNDetectedObjectObservation(boundingBox:visionRect(initial)))
                tracker.trackingLevel = .accurate
                try handler.perform([tracker],on:anchorFrame,orientation:.up)
                guard let anchorResult=tracker.results?.first as? VNDetectedObjectObservation,
                      anchorResult.confidence>=0.6 else {throw Issue.lost}
                tracker.inputObservation=anchorResult
                var previous=anchorActual
                var priorRegion=initial
                var observations:[PrivacyMask.Sample]=[]
                observations.reserveCapacity(ticks.count)
                for (index,tick) in ticks.enumerated() {
                    let completed=completedBefore+index+1
                    let (frame,actual)=try await decode(g,tick:tick,start:plan.start,end:plan.end)
                    if actual==previous {
                        guard plan.permitsRepeatedFrame(at:tick,backwards:backwards) else {throw Issue.lost}
                        observations.append(.init(tick:tick,region:priorRegion))
                        if completed.isMultiple(of:6) || completed==total { await progress?(Double(completed)/Double(total)) }
                        continue
                    }
                    guard backwards ? actual<previous : actual>previous else {throw Issue.lost}
                    try autoreleasepool { try handler.perform([tracker],on:frame,orientation:.up) }
                    guard let result=tracker.results?.first as? VNDetectedObjectObservation,
                          result.confidence>=0.6,let region=padded(result.boundingBox,margin:0.2),
                          region.width>=0.01,region.height>=0.01 else {throw Issue.lost}
                    tracker.inputObservation=result;previous=actual;priorRegion=region
                    observations.append(.init(tick:tick,region:region))
                    if completed.isMultiple(of:6) || completed==total { await progress?(Double(completed)/Double(total)) }
                }
                return observations
            }
            let before=try await direction(plan.backward,backwards:true,completedBefore:0)
            try Task.checkCancellation()
            let after=try await direction(plan.forward,backwards:false,completedBefore:plan.backward.count)
            var observations=Array(before.reversed())+[PrivacyMask.Sample(tick:plan.anchor,region:initial)]+after
            guard let last=observations.last,observations.first?.tick==plan.start,last.tick==plan.end-1 else {throw Issue.lost}
            observations.append(.init(tick:plan.end,region:last.region))
            guard PrivacyMask(style:.blur,region:initial,samples:observations) != nil else {throw Issue.lost}
            try Task.checkCancellation()
            return observations
        }
        return try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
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
    @State private var trackedPath: PrivacyMask?
    @State private var trackingProgress: Double?
    @State private var offset: Double = 0
    @State private var raw: CGImage?
    @State private var masked: CGImage?
    @State private var frameTick: Int64?
    @State private var displayedActual:CMTime?
    @State private var regionRevision=UUID()
    @State private var maskedKey: PreviewKey?
    @State private var issue: String?
    @State private var work: Task<Void, Never>?
    @State private var frameToken=UUID()
    @State private var plateProposals:[PrivacyPlateProposal]=[]
    @State private var showMask = true
    @State private var drawingRegion=false
    @State private var renderer = PrivacyPreview()

    init(request: PrivacyMaskRequest, apply: @escaping (PrivacyMask?) -> Void) {
        self.request = request; self.apply = apply
        let mask = request.clip.privacyMask
        let region = mask?.region ?? UnitRegion(x: 0.35, y: 0.25, width: 0.3, height: 0.3) ?? .full
        _style = State(initialValue: mask?.style ?? .blur)
        _x = State(initialValue: region.x); _y = State(initialValue: region.y)
        _width = State(initialValue: region.width); _height = State(initialValue: region.height)
        _trackedPath = State(initialValue: mask?.isTracked == true ? mask : nil)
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
    private var samples: [PrivacyMask.Sample] { trackedPath?.samples ?? [] }
    private var mask: PrivacyMask? {
        trackedPath?.restyled(style) ?? PrivacyMask(style: style, region: region)
    }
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
                    ViewThatFits(in:.horizontal) {
                        HStack {drawControls}
                        VStack(alignment:.leading,spacing:4) {drawControls}
                    }
                    if drawingRegion {
                        Text("Drag a rectangle around what you want to cover.")
                            .font(.caption).foregroundStyle(palette.mint)
                    }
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
                        if trackedPath?.exceedsLegacySampleLimit == true {
                            Label("Older builds cannot reopen this long track. Keep a pre-edit project backup before applying.",systemImage:"exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Use a fixed region instead") { trackedPath = nil; offset = 0 }
                            .buttonStyle(.bordered)
                    }
                    VStack(alignment:.leading,spacing:8) {
                        HStack(spacing:8) {
                            Button("Find face", systemImage: "person.crop.rectangle") { findFace() }
                                .disabled(raw == nil || work != nil || frameTick != tick || !samples.isEmpty || drawingRegion)
                            Button("Find plates", systemImage: "rectangle.and.text.magnifyingglass") { findPlates() }
                                .disabled(raw == nil || work != nil || frameTick != tick || !samples.isEmpty || drawingRegion)
                        }
                        if request.asset.kind == .video {
                            Button("Track from this frame", systemImage: "viewfinder") { track() }
                                .disabled(work != nil || !samples.isEmpty || drawingRegion || frameTick != tick || displayedActual == nil || request.clip.sourceDurationTicks < PrivacyTrackingPlan.minimumDuration || request.clip.sourceDurationTicks > PrivacyTrackingPlan.maximumDuration)
                        }
                    }.buttonStyle(.bordered)
                    if !plateProposals.isEmpty && frameTick==tick && samples.isEmpty && !drawingRegion {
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
                    if request.asset.kind == .video || work != nil {
                        HStack(spacing:8) {
                            if let trackingProgress {
                                ProgressView(value:trackingProgress)
                                Text(trackingProgress,format:.percent.precision(.fractionLength(0))).monospacedDigit()
                            } else if work != nil {
                                ProgressView(); Text("Analyzing locally")
                            } else {
                                Text(LocalizedStringKey(request.clip.sourceDurationTicks > PrivacyTrackingPlan.maximumDuration
                                     ? "Split clips longer than 5 minutes to track."
                                     : "Tracking: up to 5 minutes"))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength:4)
                            if work != nil { Button("Cancel") { work?.cancel() } }
                        }.font(.caption).frame(minHeight:44)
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
                        .disabled(work != nil || drawingRegion || mask == nil || frameTick != tick || maskedKey != previewKey)
                }
            }
        }
        .task(id: tick) {
            let expected = tick; raw = nil; frameTick = nil; displayedActual=nil; frameToken=UUID(); plateProposals=[];drawingRegion=false
            let token=frameToken
            do {
                try await Task.sleep(for: .milliseconds(90))
                let frame = try await PrivacyTracker.sampleFrame(request, offset: expected,maximumDimension:PrivacyPlateOCR.maximumDimension)
                try Task.checkCancellation()
                guard frameToken==token,tick==expected else{return}
                raw = frame.image; displayedActual=frame.actual; frameTick = expected
            } catch is CancellationError {} catch { if frameToken==token && tick==expected {issue=error.localizedDescription} }
        }
        .task(id: previewKey) { await renderPreview() }
        .onChange(of:region) { _,_ in
            regionRevision=UUID()
            if trackingProgress != nil {work?.cancel()}
        }
        .onChange(of:tick) { _,_ in
            if trackingProgress != nil {work?.cancel()}
        }
        .onChange(of: frameTick) { _, _ in
            Task { await renderPreview() }
        }
        .onDisappear { work?.cancel() }
        .presentationDetents([.large])
    }

    @ViewBuilder private var drawControls:some View {
        Toggle("Show masked preview",isOn:$showMask).tint(palette.mint).disabled(drawingRegion)
        if samples.isEmpty {
            Button {drawingRegion.toggle()} label:{
                Label(LocalizedStringKey(drawingRegion ? "Cancel drawing":"Draw region"),
                      systemImage:drawingRegion ? "xmark":"rectangle.dashed")
                    .fixedSize(horizontal:true,vertical:false).frame(minHeight:44)
            }.buttonStyle(.bordered).disabled(raw==nil || frameTick != tick || work != nil)
        }
    }

    @ViewBuilder private var preview: some View {
        if let raw, frameTick==tick {
            let current=drawingRegion ? raw : (showMask && maskedKey==previewKey ? masked : (showMask ? nil : raw))
            if let current {
                let token=frameToken,expected=tick
                PrivacyRegionCanvas(image:current,region:previewKey.region,
                                    proposals:samples.isEmpty ? plateProposals:[],drawing:drawingRegion,
                                    selected:{ i in
                    guard token==frameToken,expected==tick,!drawingRegion else{return}
                    choosePlate(i)
                },drawn:{ drawn in
                    guard drawingRegion,token==frameToken,expected==tick,frameTick==expected,
                          samples.isEmpty,work==nil else{return}
                    x=drawn.x;y=drawn.y;width=drawn.width;height=drawn.height
                    drawingRegion=false;plateProposals=[];issue=nil
                })
                .id(token)
                .accessibilityLabel(drawingRegion || !showMask ? "Original raw source frame":"Masked source frame")
            } else { ProgressView().frame(maxWidth:.infinity,minHeight:150) }
        } else { ProgressView().frame(maxWidth:.infinity,minHeight:150) }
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
            AdjustmentRuler(value: value, range: bounds, step: 0.01, label: title)
                .tint(palette.mint).accessibilityLabel(title)
                .onChange(of: value.wrappedValue) { _, _ in
                    x = max(0, min(x, 1 - width)); y = max(0, min(y, 1 - height))
                }
        }.font(.caption)
    }

    private func findFace() {
        guard work == nil, frameTick==tick, samples.isEmpty,let raw else { return }
        let expected = tick,token=frameToken,seed=region,revision=regionRevision
        plateProposals=[]
        work = Task {
            defer { work = nil }
            do {
                let face = try await PrivacyTracker.findFace(raw)
                try Task.checkCancellation()
                guard expected == tick,frameToken==token,frameTick==expected,region==seed,regionRevision==revision,samples.isEmpty else { return }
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
        guard work==nil,samples.isEmpty,frameTick==tick,let actual=displayedActual else{return}
        let seed=region,anchor=tick,token=frameToken,revision=regionRevision
        plateProposals=[];trackingProgress=0;issue=nil
        work = Task {
            defer { work = nil; trackingProgress=nil }
            do {
                let result=try await PrivacyTracker.track(request,initial:seed,anchorOffset:anchor,reviewedTime:actual,
                    progress: { fraction in
                        guard token==frameToken,regionRevision==revision,!Task.isCancelled else{return}
                        trackingProgress=fraction
                    })
                try Task.checkCancellation()
                guard region==seed,regionRevision==revision,token==frameToken,tick==anchor,frameTick==anchor,samples.isEmpty else{return}
                guard let admitted=PrivacyMask(style:style,region:seed,samples:result) else {throw PrivacyTracker.Issue.lost}
                trackedPath=admitted;issue=nil
            } catch is CancellationError {} catch {
                if token==frameToken,tick==anchor,region==seed,regionRevision==revision {issue=error.localizedDescription}
            }
        }
    }
}
