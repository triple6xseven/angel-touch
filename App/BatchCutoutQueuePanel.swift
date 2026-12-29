// SPDX-License-Identifier: MIT
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import EditingCore

/// Compact 48pt status button for Dot A's workspace chrome. Details open
/// only on tap. The controller belongs to the app (not the popover) so
/// closing this view never stops the selected queue.
struct BatchCutoutStatusTile: View {
    @ObservedObject var controller: BatchCutoutController
    @State private var details = false
    @State private var pendingShare = false

    var body: some View {
        Button {
            details = true
            if !controller.restored { controller.restore() }
        } label: {
            VStack(spacing: 2) {
                if controller.isBusy {
                    ProgressView().scaleEffect(0.68).frame(height: 17)
                } else {
                    Image(systemName: controller.pauseReason != nil ? "pause.circle" :
                        controller.failures > 0 ? "exclamationmark.triangle" :
                        controller.finished ? "checkmark.seal" : "scissors")
                        .font(.system(size: 16, weight: .semibold))
                }
                if let journal = controller.journal {
                    Text("\(journal.completedCount)/\(journal.items.count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                } else {
                    Text("PNG").font(.system(size: 9, weight: .semibold, design: .monospaced))
                }
            }
            .frame(width: 48, height: 48)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workspace.batchCutout")
#if DEBUG
        .task {
            guard ProcessInfo.processInfo.arguments.contains("--angel-batch-host-demo") else { return }
            // In a cold launch the tile can first mount in Home or portrait
            // while setup rotates/replaces the workspace. Present only from
            // the actual settled landscape tile, after the app-owned queue
            // has restored. A disappearing tile cancels this DEBUG task.
            let diagnostic = FileManager.default.temporaryDirectory.appendingPathComponent("angel-batch-host-state.txt")
            for _ in 0..<300 {
                guard !Task.isCancelled else { return }
                let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .first(where: { $0.activationState == .foregroundActive })
                let landscape = scene?.interfaceOrientation == .landscapeRight &&
                    (scene?.coordinateSpace.bounds.width ?? 0) > (scene?.coordinateSpace.bounds.height ?? 0)
                let state = "landscape=\(landscape) restored=\(controller.restored) busy=\(controller.isBusy) details=\(details) notice=\(controller.notice ?? "none")"
                try? Data(state.utf8).write(to: diagnostic, options: .atomic)
                if landscape && controller.restored && !controller.isBusy {
                    // A scene geometry update may recreate the anchor. Give
                    // the actual layout a short turn and recheck cancellation.
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled else { return }
                    details = true
                    try? Data((state + " requested=true").utf8).write(to: diagnostic, options: .atomic)
                    return
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
#endif
        .accessibilityLabel("Batch cutout")
        .accessibilityValue(controller.phase?.title ?? (controller.journal != nil ?
            "\(controller.readyCount) ready, \(controller.failures) failed, \(controller.journal?.completedCount ?? 0) processed" : "Open options and progress"))
        .accessibilityHint("Shows queue details without closing the editor.")
        .popover(isPresented: $details) {
            BatchCutoutQueuePanel(controller: controller) {
                pendingShare = true
                details = false
            }
            .presentationCompactAdaptation(.popover)
            .onDisappear {
                // Wait for details to disappear before starting the share
                // operation that later presents the root activity sheet.
                guard pendingShare else { return }
                pendingShare = false
                controller.shareReady()
            }
        }
    }
}

/// Mount once on a persistent app/workspace root, not on the transient tile
/// or popover. This is the integration point for Dot A: lifecycle continues
/// across editor navigation and the real system activity has one presenter.
struct BatchCutoutHostLifecycle: ViewModifier {
    @ObservedObject var controller: BatchCutoutController
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { controller.share }, set: { _ in
                // The system activity completion owns lease lifetime.
            })) { share in
                BatchCutoutActivitySheet(files: share.lease.files) { error in
                    controller.shareCompleted(share.id, error: error)
                }
                .onAppear { controller.markSharePresented(share.id) }
                .interactiveDismissDisabled(true)
            }
            .task {
                controller.sceneChanged(scenePhase)
                controller.restore()
            }
            .onChange(of: scenePhase) { _, value in controller.sceneChanged(value) }
    }
}

private struct BatchCutoutQueuePanel: View {
    @ObservedObject var controller: BatchCutoutController
    let requestShare: () -> Void
    @State private var photos: [PhotosPickerItem] = []
    @State private var style: BatchCutoutOptions.Style = .transparentPNG
    @State private var radius = 8
    @State private var margin = 4
    @State private var pickingFiles = false
    @State private var confirmingClear = false
    @State private var pickerIssue: String?

    private var options: BatchCutoutOptions {
        BatchCutoutOptions(style: style, radius: style == .sticker ? radius : 0,
                           margin: style == .sticker ? margin : 0)!
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Batch Cutout").font(.headline)
                if !controller.restored {
                    if !controller.isBusy {
                        Button("Restore queue") { controller.restore() }.frame(minHeight: 44)
                    }
                } else if let journal = controller.journal {
                    queue(journal)
                } else {
                    selection
                }
                if let phase = controller.phase {
                    HStack {
                        ProgressView(); Text(phase.title).font(.caption)
                        if phase == .admitting, controller.journal == nil {
                            Button("Pause") { controller.pause() }.disabled(controller.pauseReason != nil)
                                .frame(minHeight: 44)
                        }
                        if phase == .sharing {
                            Button("Cancel") { controller.cancelSharePreparation() }.frame(minHeight: 44)
                        }
                    }
                }
                if let issue = controller.notice ?? pickerIssue {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Local on-device processing. iOS may suspend background work; verified items resume without rerendering.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(12)
        }
        .frame(idealWidth: 292, maxWidth: 340, idealHeight: 300, maxHeight: 380)
#if DEBUG
        .background {
            GeometryReader { area in
                Color.clear.task(id: "\(area.size)-\(controller.restored)-\(controller.isBusy)") {
                    if ProcessInfo.processInfo.arguments.contains("--angel-batch-host-demo"),
                       controller.restored, !controller.isBusy {
                        await AIIntegrationHostWitness.mark("angel-batch-host-ready", panelSize: area.size)
                    }
                }
            }.allowsHitTesting(false)
        }
#endif
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                pickerIssue = nil
                controller.submitFiles(urls, options: options)
            case .failure(let error):
                let ns = error as NSError
                if ns.domain != NSCocoaErrorDomain || ns.code != NSUserCancelledError { pickerIssue = error.localizedDescription }
            }
        }
        .confirmationDialog("Clear this batch and its local cutout files?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear batch", role: .destructive) { controller.clearConfirmed() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Original photos and previously shared files are not changed.") }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            pickerIssue = nil
            controller.submitPhotos(items, options: options)
            photos = []
        }
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Select up to 50 photos. No copies are added to Photos or your editing project. Private recovery copies are stored until Clear.").font(.caption)
            Picker("Output", selection: $style) {
                Text("PNG").tag(BatchCutoutOptions.Style.transparentPNG)
                Text("Sticker").tag(BatchCutoutOptions.Style.sticker)
            }.pickerStyle(.segmented)
            if style == .sticker {
                Stepper("White outline: \(radius) px", value: $radius, in: 1...128)
                    .font(.caption).frame(minHeight: 44)
                Stepper("Transparent margin: \(margin) px", value: $margin, in: 1...128)
                    .font(.caption).frame(minHeight: 44)
            } else {
                Text("Exact upright source dimensions for supported RGB8 photos; transparent PNG.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            HStack {
                PhotosPicker(selection: $photos, maxSelectionCount: BatchCutoutJournal.maximumItems,
                             selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current) {
                    Label("Photos", systemImage: "photo.on.rectangle")
                        .frame(minHeight: 44)
                }
                Button { pickingFiles = true } label: {
                    Label("Files", systemImage: "folder").frame(minHeight: 44)
                }
            }.buttonStyle(.bordered).disabled(!controller.canStart)
        }.disabled(controller.isBusy)
    }

    private func queue(_ journal: BatchCutoutJournal) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(journal.options.style == .sticker ? "Sticker queue" : "Transparent PNG queue")
                .font(.caption.weight(.semibold))
            HStack {
                Text("\(controller.readyCount) ready")
                Spacer()
                Text("\(controller.failures) failed")
            }.font(.caption.monospacedDigit())
            ProgressView(value: Double(journal.completedCount), total: Double(journal.items.count))
                .accessibilityLabel("Completed items")
                .accessibilityValue("\(journal.completedCount) of \(journal.items.count)")
            Text("\(journal.completedCount)/\(journal.items.count) processed")
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            if controller.pauseReason == .background {
                Text("Paused by iOS. Resumes when foreground and media lane is free; otherwise tap Resume.")
                    .font(.caption2)
            } else if controller.pauseReason == .user {
                Text(controller.isBusy ? "Pausing…" : "Paused · resume when ready").font(.caption2)
            }
            HStack {
                if controller.phase?.queueWork == true {
                    Button("Pause") { controller.pause() }.disabled(controller.pauseReason != nil)
                        .frame(minHeight: 44)
                } else if !controller.finished {
                    Button("Resume") { controller.resume() }.disabled(!controller.canResume)
                        .frame(minHeight: 44)
                }
                Spacer(minLength: 4)
                Button("Share PNGs") { requestShare() }.disabled(!controller.canShare)
                    .frame(minHeight: 44)
            }.buttonStyle(.bordered)
            if controller.share != nil && !controller.sharePresented {
                Button("Cancel prepared share") { controller.cancelPreparedShare() }
                    .font(.caption).frame(minHeight: 44)
            }
            if controller.failures > 0 {
                DisclosureGroup("Failed items") {
                    ForEach(Array(journal.items.enumerated()).filter { $0.element.phase == .failed }, id: \.element.id) { index,item in
                        Text("Photo \(index+1): \(failureLabel(item.failure))")
                            .font(.caption2)
                    }
                }.font(.caption)
            }
            Button("Clear batch", role: .destructive) { confirmingClear = true }
                .font(.caption).frame(minHeight: 44).disabled(!controller.canClear)
        }
    }

    private func failureLabel(_ failure: BatchCutoutJournal.Failure?) -> String {
        switch failure {
        case .providerUnavailable: return "provider unavailable; share ready files, then start a new batch for this photo"
        case .unsupportedSource: return "unsupported image or input limit"
        case .noForeground: return "no foreground"
        case .invalidMask: return "foreground mask unavailable"
        case .writeFailed: return "output could not be written"
        case .corruptResult: return "result no longer verified"
        case .outputLimit: return "PNG exceeds file or batch limit"
        case nil: return "unavailable"
        }
    }
}

/// UIActivityViewController reads the unique named PNGs from the retained
/// share lease. Completion, including Cancel, releases the app-owned copies.
private struct BatchCutoutActivitySheet: UIViewControllerRepresentable {
    let files: [URL]
    let completed: @MainActor (String?) -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let view = UIActivityViewController(activityItems: files, applicationActivities: nil)
        view.completionWithItemsHandler = { _, _, _, error in
            let message = error?.localizedDescription
            Task { @MainActor in completed(message) }
        }
        return view
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
