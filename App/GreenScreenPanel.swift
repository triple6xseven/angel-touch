// SPDX-License-Identifier: MIT
import SwiftUI
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import EditingCore

struct GreenScreenRequest: Identifiable {
    let clip: Clip
    let asset: MediaAsset
    var id: UUID { clip.id }
}

private actor GreenScreenSample {
    private var context: CIContext?
    func render(_ input: CGImage, settings: ChromaKeySettings?, grade: ClipColorGrade?) throws -> CGImage {
        try Task.checkCancellation()
        guard input.width > 0, input.height > 0, input.width <= 512, input.height <= 512,
              let working = CGColorSpace(name: CGColorSpace.linearSRGB),
              let output = CGColorSpace(name: CGColorSpace.sRGB) else { throw GreenScreenIssue.renderFailed }
        if context == nil {
            context = CIContext(options: [.workingColorSpace: working, .outputColorSpace: output, .cacheIntermediates: false])
        }
        let source = CIImage(cgImage: input)
        let colored = try GradeFilter.apply(source, grade: grade)
        let keyed = try GreenScreenFilter.apply(original: source, colored: colored, settings: settings)
        guard let context, let image = context.createCGImage(keyed, from: keyed.extent, format: .RGBA8, colorSpace: output)
        else { throw GreenScreenIssue.renderFailed }
        try Task.checkCancellation()
        return image
    }
}

struct GreenScreenPanel: View {
    @Environment(\.editorPalette) private var palette
    private struct SampleKey: Equatable { let ready: Bool; let settings: ChromaKeySettings? }
    let request: GreenScreenRequest
    let apply: (ChromaKeySettings?) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var enabled: Bool
    @State private var low: Double
    @State private var feather: Double
    @State private var shadow: Double
    @State private var original: CGImage?
    @State private var draftImage: CGImage?
    @State private var sampleSettings: SampleKey?
    @State private var error: String?
    @State private var renderer = GreenScreenSample()

    init(request: GreenScreenRequest, apply: @escaping (ChromaKeySettings?) -> Void) {
        self.request = request; self.apply = apply
        let key = request.clip.chromaKey ?? .standard
        _enabled = State(initialValue: request.clip.chromaKey != nil)
        _low = State(initialValue: key.lowDominance * 100)
        _feather = State(initialValue: (key.highDominance - key.lowDominance) * 100)
        _shadow = State(initialValue: key.shadowFloor * 100)
    }

    private var settings: ChromaKeySettings? {
        guard enabled else { return nil }
        return ChromaKeySettings(lowDominance: low / 100, highDominance: min(100, low + feather) / 100,
                                 shadowFloor: shadow / 100)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(request.asset.filename).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Text("Remove a green backdrop").font(.title2.weight(.semibold))
                    Text("Green areas reveal the picture underneath. The original, sound, crop and timeline remain intact.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Toggle("Green screen", isOn: $enabled).tint(palette.mint)
                    VStack(alignment: .leading, spacing: 7) {
                        if typeSize.isAccessibilitySize {
                            tile("Original", image: original)
                            tile("Draft", image: sampleSettings == SampleKey(ready: original != nil, settings: settings) ? draftImage : nil)
                        } else {
                            HStack(spacing: 8) {
                                tile("Original", image: original)
                                tile("Draft", image: sampleSettings == SampleKey(ready: original != nil, settings: settings) ? draftImage : nil)
                            }
                        }
                        if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
                        Text("Checkerboard = transparent. This local sample uses the export matte; it does not display the underlying timeline.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Group {
                        slider("Green threshold", value: $low, range: 0...60)
                        slider("Edge softness", value: $feather, range: 5...40)
                        slider("Protect dark colors", value: $shadow, range: 0...30)
                        Button("Reset matte") { low = 8; feather = 28; shadow = 6; enabled = true }
                            .buttonStyle(.bordered)
                    }.disabled(!enabled).opacity(enabled ? 1 : 0.45)
                }.padding(16).frame(maxWidth: 700).frame(maxWidth: .infinity)
            }
            .background(palette.ground)
            .navigationTitle("Green screen").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(settings); dismiss() }
                        .disabled((enabled && settings == nil) || settings == request.clip.chromaKey)
                }
            }
        }
        .task {
            do {
                original = try await MediaAnalysis.previewThumbnail(asset: request.asset, clip: request.clip, maximumDimension: 512)
                if original == nil { error = "No representative source frame is available." }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
        .task(id: SampleKey(ready: original != nil, settings: settings)) {
            guard let original else { return }
            let key = SampleKey(ready: true, settings: settings)
            do {
                try await Task.sleep(for: .milliseconds(180))
                let result = try await renderer.render(original, settings: key.settings, grade: request.clip.colorGrade)
                try Task.checkCancellation()
                draftImage = result; sampleSettings = key; self.error = nil
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
        .presentationDetents([.large])
    }

    private func slider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { Text(label); Spacer(); Text("\(Int(value.wrappedValue))%").monospacedDigit().foregroundStyle(.secondary) }
            AdjustmentRuler(value: value, range: range, step: 1, label: label).tint(palette.mint).accessibilityLabel(label)
        }.font(.subheadline).padding(.vertical, 4)
    }

    private func tile(_ title: String, image: CGImage?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold))
            ZStack {
                Canvas { context, size in
                    let side: CGFloat = 12
                    for y in 0..<Int(ceil(size.height / side)) {
                        for x in 0..<Int(ceil(size.width / side)) {
                            let rect = CGRect(x: CGFloat(x) * side, y: CGFloat(y) * side, width: side, height: side)
                            context.fill(Path(rect), with: .color((x + y).isMultiple(of: 2) ? .gray.opacity(0.65) : .black.opacity(0.85)))
                        }
                    }
                }.accessibilityHidden(true)
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        .accessibilityLabel(title + " sample")
                } else { ProgressView() }
            }.frame(height: 130).clipShape(RoundedRectangle(cornerRadius: 10))
        }.frame(maxWidth: .infinity)
    }
}
