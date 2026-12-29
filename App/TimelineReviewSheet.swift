// SPDX-License-Identifier: MIT
import SwiftUI
import UniformTypeIdentifiers
import EditingCore

/// Inspect the current edit without changing it. The parent owns selection,
/// precise seeking, the working range and invalidation on a new project.
@MainActor
struct TimelineReviewSheet: View {
    private typealias Kind = TimelineReview.Kind
    private typealias Location = TimelineReview.Location
    let index: TimelinePresentationIndex
    let work: TimelineRange?
    let reveal: (TimelineReview.Location, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var review: TimelineReview?
    @State private var kind = Kind.noPicture
    @State private var scoped = false
    @State private var steps = 2
    @State private var displayedSteps = 0
    @State private var limit = 80
    @State private var failed = false
    @State private var saving = false
    @State private var preparing = false
    @State private var exportFailed = false
    @State private var document: ReviewReport?

    private var window: TimelineRange? { scoped ? work : nil }
    private var ready: TimelineReview? { steps == displayedSteps ? review : nil }

    var body: some View {
        NavigationStack {
            List {
                if let ready {
                    reviewContent(ready)
                } else if failed {
                    ContentUnavailableView(proText("Unable to read this edit"), systemImage: "exclamationmark.triangle")
                } else {
                    ProgressView(proText("Checking the timeline"))
                }
            }
            .navigationTitle(proText("Review timeline"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(proText("Close")) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { preparing = true } label: {
                        if preparing { ProgressView() }
                        else { Image(systemName: "square.and.arrow.up") }
                    }
                    .disabled(preparing || saving || ready == nil)
                    .accessibilityLabel(proText("Save review CSV"))
                    .accessibilityIdentifier("review.save")
                }
            }
            .task(id: steps) { await check(steps) }
            .task(id: preparing) {
                guard preparing else { return }
                await createReport()
            }
            .fileExporter(isPresented: $saving, document: document, contentType: .commaSeparatedText,
                          defaultFilename: "Angel Touch - Timeline Review") { result in
                if case .failure(let error) = result,
                   (error as NSError).domain != NSCocoaErrorDomain || (error as NSError).code != NSUserCancelledError {
                    exportFailed = true
                }
                document = nil
            }
            .alert(proText("The review could not be saved."), isPresented: $exportFailed) { Button("OK") {} }
        }
        .onChange(of: kind) { _, _ in limit = 80 }
        .onChange(of: scoped) { _, _ in limit = 80 }
    }

    @ViewBuilder
    private func reviewContent(_ report: TimelineReview) -> some View {
        let items = report.findings(kind, touching: window)
        Section {
            categories(report)
            if let work {
                Toggle(isOn: $scoped) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(proText("Touching IN/OUT"))
                        Text(verbatim: address(work.startTick) + " – " + address(work.endTick))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .disabled(preparing)
                .accessibilityIdentifier("review.scope")
            }
            if kind == .shortShot {
                Picker(proText("Maximum duration"), selection: $steps) {
                    ForEach([1, 2, 3, 5, 10, 15, 30], id: \.self) { value in
                        Text(proFormat("%lld/30 s", Int64(value))).tag(value)
                    }
                }
                .disabled(preparing)
                .accessibilityIdentifier("review.threshold")
            }
            Text(explanation)
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Section {
            if items.isEmpty {
                Label(proText("Nothing to check in this category"), systemImage: "checkmark.circle")
                    .accessibilityIdentifier("review.empty")
            } else {
                ForEach(items.prefix(limit)) { item in finding(item) }
                if limit < items.count {
                    Button(proText("Show more results")) { limit += 80 }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("review.more")
                }
            }
        } header: {
            Text(proFormat("Results · %lld", Int64(items.count)))
        } footer: {
            Text(proText("The CSV includes all three checks with exact 600 Hz positions. Filenames, paths and notes stay out of the report."))
        }
    }

    private func categories(_ report: TimelineReview) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            ForEach(Kind.allCases, id: \.self) { check in
                let selected = kind == check
                let count = report.findings(check, touching: window).count
                Button { kind = check } label: {
                    VStack(spacing: 3) {
                        Text(verbatim: String(count)).font(.title3.monospacedDigit().weight(.semibold))
                        Text(title(check)).font(.caption.weight(.medium)).multilineTextAlignment(.center)
                    }
                    .foregroundStyle(selected ? Color.black : Color.primary)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(selected ? palette.mint : palette.raised, in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(title(check))
                .accessibilityValue(String(count))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("review.category." + check.rawValue)
                .hoverEffect(.highlight)
            }
        }
    }

    private var explanation: String {
        switch kind {
        case .noPicture:
            proText("No video or photo clip covers these intervals on any track. Audio may continue.")
        case .shortShot:
            proText("Check brief picture clips at their playback duration. The grid count includes only 30 fps positions inside each clip.")
        case .repeatedVideo:
            proText("These clips share a range of the same original video. A comparison shows one overlapping pair. Speed and effects can change which frames you see.")
        }
    }

    private func title(_ category: Kind) -> String {
        switch category {
        case .noPicture: proText("Gaps")
        case .shortShot: proText("Short shots")
        case .repeatedVideo: proText("Reused video")
        }
    }

    private func finding(_ item: TimelineReview.Finding) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if let id = item.primary.clipID, let entry = index[id], let asset = index.assets[entry.clip.assetID] {
                Text(verbatim: asset.filename)
                    .font(.subheadline.weight(.semibold)).lineLimit(2).truncationMode(.middle)
            } else {
                Label(proText("No picture clip"), systemImage: "rectangle.dashed").font(.subheadline.weight(.semibold))
            }
            if let source = item.sharedSource {
                Text(proText("Source ticks") + "  " + String(source.lowerBound) + " – " + String(source.upperBound))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            position(item.primary, other: item.other, label: item.other == nil ? nil : proText("Use B"))
            if let other = item.other {
                Divider()
                position(other, other: item.primary, label: proText("Use A"))
            }
        }
        .padding(.vertical, 4)
    }

    private func position(_ location: Location, other: Location?, label: String?) -> some View {
        let start = location.span.lowerBound
        let end = location.span.upperBound
        let name = [label, location.track.map { proFormat("Track %lld", Int64($0)) }]
            .compactMap { $0 }.joined(separator: " · ")
        let pair = other.map { ".with.\($0.track ?? -1).\($0.span.lowerBound)" } ?? ""
        let suffix = "\(kind.rawValue).\(location.track ?? -1).\(start)" + pair
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 14))
        return VStack(alignment: .leading, spacing: 4) {
            if !name.isEmpty { Text(name).font(.footnote.weight(.medium)).foregroundStyle(palette.lavender) }
            Text(verbatim: address(start) + " – " + address(end))
                .font(.subheadline.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
            Text(proFormat("%lld ticks · %lld grid positions", end - start, location.gridPositions))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if !location.hasSourceSamples {
                Text(proText("Speed skips this source interval. The whole clip is shown."))
                    .font(.footnote).foregroundStyle(.orange)
            }
            layout {
                Button {
                    reveal(location, false)
                    dismiss()
                } label: {
                    Label(proText("Show on timeline"), systemImage: "scope").frame(minHeight: 44)
                }
                .accessibilityIdentifier("review.jump." + suffix)
                .accessibilityHint(address(start))
                if location.hasSourceSamples {
                    Button {
                        reveal(location, true)
                        dismiss()
                    } label: {
                        Label(proText("Set IN/OUT"), systemImage: "selection.pin.in.out").frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("review.mark." + suffix)
                    .accessibilityHint(address(start) + " – " + address(end))
                }
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.borderless)
        }
    }

    private func address(_ tick: Int64) -> String {
        let fraction = tick % TimelineNavigationPlan.stepTicks
        return TimelineTimecode.format(tick) + (fraction == 0 ? "" : " +\(fraction)t")
    }

    private func check(_ requested: Int) async {
        failed = false
        limit = 80
        let snapshot = index
        let worker = Task.detached(priority: .userInitiated) {
            try TimelineReview(index: snapshot, shortSteps: requested)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, steps == requested else { return }
            if review == nil, result.gaps.isEmpty {
                if !result.shortShots.isEmpty { kind = .shortShot }
                else if !result.repeats.isEmpty { kind = .repeatedVideo }
            }
            review = result
            displayedSteps = requested
        } catch { if !Task.isCancelled { failed = true } }
    }

    private func createReport() async {
        defer { preparing = false }
        guard let ready else { return }
        let filter = window
        let worker = Task.detached(priority: .utility) { try ready.csv(touching: filter) }
        do {
            let bytes = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            document = ReviewReport(bytes: bytes)
            saving = true
        } catch { if !Task.isCancelled { exportFailed = true } }
    }
}

private struct ReviewReport: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let value = configuration.file.regularFileContents, value.count <= TimelineReview.maximumReportBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        bytes = value
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}
