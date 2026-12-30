import SwiftUI
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import EditingCore

struct ColorGradeRequest: Identifiable {
    let clip: Clip
    let asset: MediaAsset
    var id: UUID { clip.id }
}

private enum GradeSampleIssue: LocalizedError {
    case unavailable, invalidBitmap, renderFailed
    var errorDescription: String? {
        switch self {
        case .unavailable: return "No representative frame is available."
        case .invalidBitmap: return "The source sample could not be bounded."
        case .renderFailed: return "Color sample could not be rendered."
        }
    }
}

/// Process only one bounded source thumbnail, off the UI actor. Reuse a
/// linear-sRGB CIContext rather than decode video or rebuild its composition
/// when sliders move. This is the same GradeFilter used by the real renderer.
private actor GradeSampleRenderer {
    private var context: CIContext?
    private var outputSpace: CGColorSpace?

    func render(_ source: CGImage, grade: ClipColorGrade) throws -> CGImage {
        try Task.checkCancellation()
        guard source.width > 0, source.height > 0, source.width <= 512, source.height <= 512
        else { throw GradeSampleIssue.invalidBitmap }
        if grade.isNeutral { return source }
        if context == nil {
            guard let linear = CGColorSpace(name: CGColorSpace.linearSRGB),
                  let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw GradeSampleIssue.renderFailed }
            context = CIContext(options: [.workingColorSpace: linear, .outputColorSpace: srgb,
                                          .cacheIntermediates: false])
            outputSpace = srgb
        }
        guard let context, let outputSpace else { throw GradeSampleIssue.renderFailed }
        let input = CIImage(cgImage: source)
        let output = try GradeFilter.apply(input, grade: grade)
        try Task.checkCancellation()
        guard output.extent == input.extent,
              let rendered = context.createCGImage(output, from: input.extent, format: .RGBA8,
                                                    colorSpace: outputSpace) else { throw GradeSampleIssue.renderFailed }
        try Task.checkCancellation()
        return rendered
    }
}

struct ColorGradePanel: View {
    @Environment(\.editorPalette) private var palette
    private struct SampleKey: Equatable {
        let ready: Bool
        let grade: ClipColorGrade?
    }
    private struct Preset: Identifiable {
        let title: String
        let grade: ClipColorGrade
        var id: String { title }
    }

    private static let presets: [Preset] = [
        makePreset("Natural", 0, 100, 100, 0),
        makePreset("Punch", 1, 120, 122, 3),
        makePreset("Mono", 0, 112, 0, 0),
        makePreset("Warm", 0, 105, 108, 24),
        makePreset("Cool", 0, 106, 95, -24),
        makePreset("Fade", 1, 80, 80, 6)
    ].compactMap { $0 } + CinematicLook.allCases.map { Preset(title: $0.rawValue, grade: $0.grade) }

    private static func makePreset(_ title: String, _ exposure: Int, _ contrast: Int,
                                   _ saturation: Int, _ warmth: Int) -> Preset? {
        guard let grade = ClipColorGrade(exposureQuarterStops: exposure, contrastPercent: contrast,
                                         saturationPercent: saturation, warmthPercent: warmth) else { return nil }
        return Preset(title: title, grade: grade)
    }

    let request: ColorGradeRequest
    let apply: (ClipColorGrade) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var exposure: Int
    @State private var contrast: Int
    @State private var saturation: Int
    @State private var warmth: Int
    @State private var renderer = GradeSampleRenderer()
    @State private var sourceImage: CGImage?
    @State private var currentImage: CGImage?
    @State private var draftImage: CGImage?
    @State private var sourceError: String?
    @State private var currentError: String?
    @State private var draftError: String?
    @State private var sampledGrade: ClipColorGrade?
    @State private var loadingSource = true
    @State private var renderingSample = false
    @State private var sampleToken = UUID()

    init(request: ColorGradeRequest, apply: @escaping (ClipColorGrade) -> Void) {
        self.request = request; self.apply = apply
        let existing = request.clip.colorGrade ?? .neutral
        var initial = existing
#if DEBUG
        // Explicit disposable demo only: show an actual different draft grade
        // without applying it to the project. Real sample readiness is checked
        // after both thumbnails have been decoded/rendered.
        if ProcessInfo.processInfo.arguments.contains("--zxc-grade-demo"),
           let mono = ClipColorGrade(exposureQuarterStops: 0, contrastPercent: 112,
                                     saturationPercent: 0, warmthPercent: 0),
           let punch = ClipColorGrade(exposureQuarterStops: 1, contrastPercent: 120,
                                      saturationPercent: 122, warmthPercent: 3) {
            initial = existing == mono ? punch : mono
        }
#endif
        _exposure = State(initialValue: initial.exposureQuarterStops)
        _contrast = State(initialValue: initial.contrastPercent)
        _saturation = State(initialValue: initial.saturationPercent)
        _warmth = State(initialValue: initial.warmthPercent)
    }

    private var current: ClipColorGrade { request.clip.colorGrade ?? .neutral }
    private var draft: ClipColorGrade? {
        ClipColorGrade(exposureQuarterStops: exposure, contrastPercent: contrast,
                       saturationPercent: saturation, warmthPercent: warmth)
    }
    private var canApply: Bool { draft.map { $0 != current } ?? false }

    private func exposureLabel(_ quarterStops: Int) -> String {
        String(format: "%+.2f EV", Double(quarterStops) / 4.0)
    }
    private func warmthLabel(_ value: Int) -> String {
        if value == 0 { return "0 · neutral" }
        return (value > 0 ? "+\(value)" : "\(value)") + (value > 0 ? " · warm" : " · cool")
    }
    private func summary(_ grade: ClipColorGrade) -> String {
        exposureLabel(grade.exposureQuarterStops) + " · C " + String(grade.contrastPercent) +
            "% · S " + String(grade.saturationPercent) + "% · W " + String(grade.warmthPercent)
    }

    private func setDraft(_ grade: ClipColorGrade) {
        exposure = grade.exposureQuarterStops
        contrast = grade.contrastPercent
        saturation = grade.saturationPercent
        warmth = grade.warmthPercent
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    sourceHeader
                    samplePanel
                    presetPanel
                    controlsPanel
                    Button("Reset to Natural") { setDraft(.neutral) }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .buttonStyle(.bordered)
                        .disabled(draft?.isNeutral == true)
                    Text("This is an editable grade, not a change to the original file. The editor preview and MP4 renderer apply it after you tap Apply.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(16).frame(maxWidth: 700).frame(maxWidth: .infinity)
            }.background(palette.ground)
                .navigationTitle("Color grade").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Apply") {
                            guard let draft, canApply else { return }
                            apply(draft)
                            dismiss()
                        }.disabled(!canApply)
                    }
                }
        }
        .task { await loadSource() }
        .task(id: SampleKey(ready: sourceImage != nil, grade: draft)) { await updateDraftSample() }
        .presentationDetents([.large])
    }

    private var sourceHeader: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(request.asset.filename, systemImage: request.asset.kind == .image ? "photo" : "film")
                .font(.headline.weight(.semibold)).lineLimit(1)
            Text("Current · " + summary(current)).font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if let draft {
                Text("Draft · " + summary(draft)).font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(canApply ? palette.mint : .secondary)
            }
        }
    }

    private var samplePanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Source sample").font(.headline)
                Spacer()
                Text("512 px max").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            if loadingSource {
                HStack(spacing: 8) { ProgressView(); Text("Loading a source frame").font(.caption) }
                    .frame(maxWidth: .infinity, minHeight: 110)
            } else if let sourceError {
                Label(sourceError, systemImage: "photo.badge.exclamationmark")
                    .font(.caption).foregroundStyle(.secondary)
            } else if typeSize.isAccessibilitySize {
                VStack(spacing: 8) { currentTile; draftTile }
            } else {
                HStack(alignment: .top, spacing: 8) { currentTile; draftTile }
            }
            Text("One upright source frame before framing and captions; the preview uses the same color filter on a small image, not a new video render.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(11).background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
    }

    private var currentTile: some View {
        sampleTile(title: "Current", image: currentImage, message: currentError ?? "Current sample unavailable",
                   busy: false, accent: .secondary)
    }
    private var draftTile: some View {
        // Never show a stale image as the new slider settings. While
        // debouncing or rendering, the draft tile clearly waits for its image.
        let isCurrent = sampledGrade == draft
        return sampleTile(title: "Draft", image: isCurrent ? draftImage : nil,
                          message: isCurrent ? (draftError ?? "Draft sample unavailable") : "Updating draft sample",
                          busy: !isCurrent || renderingSample, accent: palette.mint)
    }

    private func sampleTile(title: String, image: CGImage?, message: String,
                            busy: Bool, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(accent)
            ZStack {
                Color.black
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        .accessibilityLabel(title + " color sample")
                } else {
                    VStack(spacing: 6) {
                        if busy { ProgressView().tint(palette.mint) }
                        Text(message).font(.caption2).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }.padding(8)
                }
            }.frame(height: 124).clipShape(RoundedRectangle(cornerRadius: 8))
        }.frame(maxWidth: .infinity)
    }

    private var presetPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Looks").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 6)], spacing: 6) {
                ForEach(Self.presets) { preset in
                    let active = draft == preset.grade
                    Button { setDraft(preset.grade) } label: {
                        Text(LocalizedStringKey(preset.title)).font(.subheadline.weight(.medium))
                            .foregroundStyle(active ? palette.mint : .primary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(active ? palette.mint.opacity(0.14) : palette.raised,
                                        in: RoundedRectangle(cornerRadius: 9))
                            .overlay { RoundedRectangle(cornerRadius: 9)
                                .strokeBorder(active ? palette.mint : palette.hairline) }
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .accessibilityHint(summary(preset.grade))
                }
            }
        }.padding(11).background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
    }

    private var controlsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Fine adjustments").font(.headline)
            adjustment("Exposure", value: $exposure, range: -8...8, valueLabel: exposureLabel(exposure))
            adjustment("Contrast", value: $contrast, range: 50...150, valueLabel: "\(contrast)%")
            adjustment("Saturation", value: $saturation, range: 0...200, valueLabel: "\(saturation)%")
            adjustment("Warmth", value: $warmth, range: -50...50, valueLabel: warmthLabel(warmth))
        }.padding(11).background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
    }

    private func adjustment(_ title: String, value: Binding<Int>, range: ClosedRange<Int>,
                            valueLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                Text(valueLabel).font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(palette.mint)
            }
            AdjustmentRuler(value: Binding(get: { Double(value.wrappedValue) }, set: { v in
                guard v.isFinite else { return }
                let clamped = max(Double(range.lowerBound), min(Double(range.upperBound), v))
                value.wrappedValue = Int(clamped.rounded())
            }), range: Double(range.lowerBound)...Double(range.upperBound), step: 1,
                             neutral: title == "Exposure" || title == "Warmth" ? 0 : 100, label: title)
                .frame(minHeight: 44)
                .accessibilityLabel(title)
                .accessibilityValue(valueLabel)
        }
    }

    @MainActor private func loadSource() async {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--zxc-grade-demo") {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
                .appendingPathComponent("zxc-grade-demo-ready"))
        }
#endif
        defer { loadingSource = false }
        do {
            guard let image = try await MediaAnalysis.previewThumbnail(asset: request.asset,
                                                                       clip: request.clip, maximumDimension: 512)
            else { throw GradeSampleIssue.unavailable }
            try Task.checkCancellation()
            do {
                currentImage = try await renderer.render(image, grade: current)
            } catch is CancellationError {
                return
            } catch { currentError = error.localizedDescription }
            try Task.checkCancellation()
            sourceImage = image
        } catch is CancellationError {
            return
        } catch { sourceError = error.localizedDescription }
    }

    @MainActor private func updateDraftSample() async {
        guard let sourceImage, let draft else { return }
        let token = UUID()
        sampleToken = token
        renderingSample = true
        draftError = nil
        defer { if sampleToken == token { renderingSample = false } }
        do {
            // Coalesce slider movement. Only a settled change processes this
            // bounded still; native player composition is untouched.
            try await Task.sleep(for: .milliseconds(180))
            let image = try await renderer.render(sourceImage, grade: draft)
            try Task.checkCancellation()
            guard sampleToken == token else { return }
            draftImage = image
            sampledGrade = draft
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--zxc-grade-demo"),
               currentImage != nil, sourceImage != nil, draftImage != nil,
               sampledGrade == self.draft, draft != current {
                let marker = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-grade-demo-ready")
                try Data("ready".utf8).write(to: marker, options: .atomic)
            }
#endif
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, sampleToken == token else { return }
            draftImage = nil
            sampledGrade = draft
            draftError = error.localizedDescription
        }
    }
}
