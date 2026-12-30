import SwiftUI
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import EditingCore

private actor CleanPlatePreview {
    private let context = CIContext(options: [.cacheIntermediates: false])
    func render(target: CGImage, reference: CGImage, region: UnitRegion) throws -> CGImage {
        try Task.checkCancellation()
        let patch = try CleanPlateFilter.makePatch(reference, region: region)
        let result = try CleanPlateFilter.apply(CIImage(cgImage: target), patch: patch)
        guard let image = context.createCGImage(result, from: result.extent) else { throw CleanPlateFilter.Issue.frame }
        return image
    }
}

struct CleanPlatePanel: View {
    @Environment(\.editorPalette) private var palette
    private struct Key: Equatable { let target: Int64; let reference: Int64; let region: UnitRegion }
    let request: PrivacyMaskRequest
    let apply: (CleanPlate?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var targetOffset: Double = 0
    @State private var referenceOffset: Double
    @State private var x: Double
    @State private var y: Double
    @State private var width: Double
    @State private var height: Double
    @State private var target: CGImage?
    @State private var reference: CGImage?
    @State private var rendered: CGImage?
    @State private var targetReady: Int64?
    @State private var referenceReady: Int64?
    @State private var renderedKey: Key?
    @State private var issue: String?
    @State private var showRepair = true
    @State private var renderer = CleanPlatePreview()

    init(request: PrivacyMaskRequest, apply: @escaping (CleanPlate?) -> Void) {
        self.request = request; self.apply = apply
        let plate = request.clip.cleanPlate
        let region = plate?.region ?? UnitRegion(x: 0.30, y: 0.25, width: 0.3, height: 0.3) ?? .full
        _x = State(initialValue: region.x); _y = State(initialValue: region.y)
        _width = State(initialValue: region.width); _height = State(initialValue: region.height)
        let last = max(1, request.asset.durationTicks - 1)
        _referenceOffset = State(initialValue: plate.map { Double($0.referenceSourceTick) / Double(last) } ?? 0.9)
    }

    private func tick(_ value: Double, duration: Int64) -> Int64 {
        let last = max(0, duration - 1)
        if value <= 0 { return 0 }; if value >= 1 { return last }
        let scaled = (value * Double(last)).rounded()
        guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else { return last }
        return min(last, Int64(scaled))
    }
    private var targetTick: Int64 { tick(targetOffset, duration: request.clip.sourceDurationTicks) }
    private var referenceTick: Int64 { tick(referenceOffset, duration: request.asset.durationTicks) }
    private var region: UnitRegion {
        UnitRegion(x: min(x, 1 - width), y: min(y, 1 - height), width: width, height: height) ?? .full
    }
    private var plate: CleanPlate? { CleanPlate(region: region, referenceSourceTick: referenceTick) }
    private var key: Key { Key(target: targetTick, reference: referenceTick, region: region) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Background repair").font(.title2.weight(.bold))
                    Text("Choose a frame where the object is absent. Replace the selected area with real background pixels from that clean frame. Best for a static camera; this is not generative inpainting.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("Target frame").font(.caption.weight(.semibold))
                    targetPreview
                    Toggle("Show repaired preview", isOn: $showRepair).tint(palette.mint)
                    Slider(value: $targetOffset, in: 0...1).accessibilityLabel("Target clip time")
                    Text("Target: \(Double(targetTick) / Double(Project.timescale), specifier: "%.2f")s")
                        .font(.caption.monospacedDigit())
                    Text("Clean reference from original").font(.caption.weight(.semibold))
                    if let reference, referenceReady == referenceTick {
                        Image(decorative: reference, scale: 1).resizable().aspectRatio(contentMode: .fit)
                            .frame(maxHeight: 140).clipShape(RoundedRectangle(cornerRadius: 10))
                    } else { ProgressView().frame(maxWidth: .infinity, minHeight: 90) }
                    Slider(value: $referenceOffset, in: 0...1).accessibilityLabel("Reference source time")
                    Text("Reference: \(Double(referenceTick) / Double(Project.timescale), specifier: "%.2f")s")
                        .font(.caption.monospacedDigit())
                    Text("Drag a rectangle on the target preview, or adjust its edges below.")
                        .font(.caption).foregroundStyle(.secondary)
                    control("Horizontal position", value: $x, bounds: 0...max(0.001, 1 - width))
                    control("Vertical position", value: $y, bounds: 0...max(0.001, 1 - height))
                    control("Width", value: $width, bounds: 0.03...1)
                    control("Height", value: $height, bounds: 0.03...1)
                    if let issue { Text(issue).font(.footnote).foregroundStyle(.orange) }
                    if plate == nil { Text("Choose a region no larger than half the frame.").font(.footnote).foregroundStyle(.orange) }
                    if request.clip.cleanPlate != nil {
                        Button("Remove background repair", role: .destructive) { apply(nil); dismiss() }
                    }
                }.padding(16).frame(maxWidth: 700).frame(maxWidth: .infinity)
            }
            .navigationTitle("Background repair").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { if let plate { apply(plate); dismiss() } }
                        .disabled(plate == nil || renderedKey != key || targetReady != targetTick || referenceReady != referenceTick)
                }
            }
        }
        .task(id: targetTick) {
            let expected = targetTick; target = nil; targetReady = nil
            do {
                try await Task.sleep(for: .milliseconds(90))
                let image = try await PrivacyTracker.sample(request, offset: expected)
                try Task.checkCancellation()
                target = image; targetReady = expected
            } catch is CancellationError {} catch { issue = error.localizedDescription }
        }
        .task(id: referenceTick) {
            let expected = referenceTick; reference = nil; referenceReady = nil
            do {
                try await Task.sleep(for: .milliseconds(90))
                let whole = Clip(assetID: request.asset.id, sourceDurationTicks: request.asset.durationTicks)
                let image = try await PrivacyTracker.sample(.init(clip: whole, asset: request.asset), offset: expected)
                try Task.checkCancellation()
                reference = image; referenceReady = expected
            } catch is CancellationError {} catch { issue = error.localizedDescription }
        }
        .task(id: key) { await render() }
        .onChange(of: targetReady) { _, _ in Task { await render() } }
        .onChange(of: referenceReady) { _, _ in Task { await render() } }
        .presentationDetents([.large])
    }

    @ViewBuilder private var targetPreview: some View {
        if let target, targetReady == targetTick {
            let image = showRepair && renderedKey == key ? rendered : (showRepair ? nil : target)
            if let image {
                let ratio = CGFloat(image.width) / CGFloat(image.height)
                GeometryReader { proxy in
                    let size = proxy.size
                    Image(decorative: image, scale: 1).resizable().frame(width: size.width, height: size.height)
                    Rectangle().strokeBorder(palette.mint, style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
                        .frame(width: CGFloat(region.width) * size.width, height: CGFloat(region.height) * size.height)
                        .position(x: (CGFloat(region.x) + CGFloat(region.width)/2) * size.width,
                                  y: (CGFloat(region.y) + CGFloat(region.height)/2) * size.height)
                        .allowsHitTesting(false)
                }
                .aspectRatio(ratio, contentMode: .fit).frame(maxHeight: 240)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    GeometryReader { proxy in
                        Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 8).onEnded { v in
                            let w = proxy.size.width, h = proxy.size.height
                            guard w > 0, h > 0 else { return }
                            let a = max(0, min(1, min(v.startLocation.x, v.location.x) / w))
                            let b = max(0, min(1, max(v.startLocation.x, v.location.x) / w))
                            let c = max(0, min(1, min(v.startLocation.y, v.location.y) / h))
                            let d = max(0, min(1, max(v.startLocation.y, v.location.y) / h))
                            guard b - a >= 0.03, d - c >= 0.03, (b - a) * (d - c) <= 0.5 else { return }
                            x = Double(a); y = Double(c); width = Double(b - a); height = Double(d - c)
                        })
                    }
                }
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 160) }
        } else { ProgressView().frame(maxWidth: .infinity, minHeight: 160) }
    }

    private func render() async {
        let expected = key
        guard let target, let reference, targetReady == expected.target, referenceReady == expected.reference, plate != nil else { return }
        do {
            try await Task.sleep(for: .milliseconds(100))
            let value = try await renderer.render(target: target, reference: reference, region: expected.region)
            try Task.checkCancellation()
            guard key == expected, targetReady == expected.target, referenceReady == expected.reference else { return }
            rendered = value; renderedKey = expected; issue = nil
        } catch is CancellationError {} catch { issue = error.localizedDescription }
    }

    private func control(_ title: String, value: Binding<Double>, bounds: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { Text(LocalizedStringKey(title)); Spacer(); Text("\(Int(value.wrappedValue * 100))%").monospacedDigit() }
            AdjustmentRuler(value: value, range: bounds, step: 0.01, label: title).tint(palette.mint).accessibilityLabel(title)
                .onChange(of: value.wrappedValue) { _, _ in
                    x = max(0, min(x, 1 - width)); y = max(0, min(y, 1 - height))
                }
        }.font(.caption)
    }
}
