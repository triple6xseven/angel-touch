import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import EditingCore

struct PhotoStudio: View {
    @Environment(\.editorPalette) private var palette
    let request: StudioRequest
    let addToTimeline: ((URL) async throws -> Void)?
    var saveAsProject = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = StudioSession()
    @State private var tool = StudioTool.cutout
    @State private var retouching = false
    @State private var retouchMode = RetouchMode.automatic
    @State private var retouchDonor: CGPoint?
    @State private var retouchZoom = 1.0
    @State private var retouchPan: CGSize = .zero
    @State private var retouchRadius = 0.018
    @State private var retouchSoftness = 0.65
    @State private var retouchMatchLighting = true
    @State private var selectedRetouch: UUID?
    @State private var editRetouchRadius = 0.018
    @State private var editRetouchSoftness = 0.65
    @State private var brush = StudioBrush.select
    @State private var brushSize = 0.085
    @State private var comparing = false
    @State private var filePicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var confirmClose = false
    @State private var addedToTimeline = false
    @State private var focusedPreview = false
    @State private var markupKind = MarkupKind.ink
    @State private var markupColor = MarkupColor.pink
    @State private var markupWidth = 0.012
    @State private var markupViewport = MarkupViewport()
    @State private var photoViewport = PlayerViewportZoom()
    @State private var latestRetouchNotice: String?

    var body: some View {
        observingContent
        .alert("Photo studio", isPresented: Binding(get: { session.issue != nil }, set: { if !$0 { session.issue = nil } })) {
            Button("OK") { session.issue = nil }
        } message: { Text(NSLocalizedString(session.issue ?? "", comment: "")) }
        .confirmationDialog("Close photo studio?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Close studio", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        } message: { Text("Photo edits are temporary. Save or share a PNG to keep a copy.") }
        .sheet(item: $session.result, onDismiss: { if addedToTimeline { dismiss() } }) { result in
            StudioShare(result: result, append: addToTimeline, saveAsProject: saveAsProject) {
                addedToTimeline = true
                session.result = nil
            }.presentationDetents([.large])
        }
    }

    private var lifecycleContent: some View {
        VStack(spacing: 0) {
            header
            if session.original == nil {
                welcome.disabled(session.busy != nil)
                    .modifier(PhotoFloatingStatus { studioStatus })
            } else {
                GeometryReader { proxy in
                    if focusedPreview {
                        stage
                    } else if proxy.size.width >= 680 && proxy.size.width > proxy.size.height && !typeSize.isAccessibilitySize {
                        HStack(spacing: 8) {
                            stage
                            shelf.frame(width: min(282, max(224, proxy.size.width * 0.34)))
                        }
                    } else {
                        VStack(spacing: 4) {
                            stage
                            shelf.frame(height: shelfHeight(size:proxy.size))
                        }
                    }
                }
            }
        }
        .background(palette.ground.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(palette.mint)
        .onAppear {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--angel-slider-ui-test") ||
                ProcessInfo.processInfo.arguments.contains("--angel-export-stability-ui-test") {
                tool = .adjust
            } else if ProcessInfo.processInfo.arguments.contains("--angel-photo-demo") {
                tool = ProcessInfo.processInfo.arguments.contains("--angel-crop-demo") ? .crop : .looks
            }
#endif
            updateRevealPreference()
            session.open(request)
        }
        .onDisappear { session.close() }
        .onChange(of: reduceMotion) { _, _ in updateRevealPreference() }
        .onChange(of: scenePhase) { _, phase in
            updateRevealPreference()
            if phase != .active { session.leaveRetouch() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            session.leaveRetouch()
            session.releaseAlternatePreview()
        }
    }

    private var observingContent: some View {
        lifecycleContent
        .onChange(of: session.photoSourceIdentity) { _,_ in
            photoViewport = PlayerViewportZoom()
            markupViewport = MarkupViewport()
            retouchZoom = 1; retouchPan = .zero
        }
        .onChange(of: tool) { _, _ in session.endGesture(); session.invalidateMarkupGesture(); updateRevealPreference() }
        .onChange(of: brush) { _, _ in updateRevealPreference() }
        .onChange(of: retouching) { _, active in
            session.endGesture()
            session.invalidateMarkupGesture()
            updateRevealPreference()
            if !active { latestRetouchNotice = nil }
        }
        .onChange(of: session.retouchNotice) { _, value in
            if let value { latestRetouchNotice = value }
        }
        .onChange(of: comparing) { _, _ in updateRevealPreference() }
        .onChange(of: session.recipe) { _, _ in
            if comparing && retouching { endComparison() }
            synchronizeSelectedSpot()
        }
        .onChange(of: selectedRetouch) { _, _ in synchronizeSelectedSpot() }
        .onChange(of: session.busy) { _, value in
            if value == nil { synchronizeSelectedSpot() }
        }
        .onChange(of: retouchMode) { _, mode in if mode != .pan { selectedRetouch = nil } }
        .onChange(of: photoItem) { _, item in
            if let item { session.open(item); photoItem = nil }
        }
        .fileImporter(isPresented: $filePicker, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): session.open(url)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { session.issue = error.localizedDescription }
            }
        }
    }

    private func shelfHeight(size:CGSize)->CGFloat {
        if typeSize.isAccessibilitySize {return min(330,max(110,size.height*0.47))}
        guard tool == .crop,!retouching,let source=session.original else {
            return min(245,max(125,size.height*0.33))
        }
        let rotated = !session.edit.normalized.quarterTurns.isMultiple(of:2)
        return CGFloat(StudioCropLayout.shelfHeight(width:Double(size.width),height:Double(size.height),
            sourceWidth:Double(rotated ? source.height:source.width),sourceHeight:Double(rotated ? source.width:source.height)))
    }

    private var header: some View {
        HStack(spacing: 2) {
            Button {
                if session.changed { confirmClose = true } else { dismiss() }
            } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                .accessibilityLabel("Close photo studio")
            Text("Photo studio").font(.headline).lineLimit(1).minimumScaleFactor(0.65)
            Spacer(minLength: 0)
            if session.original != nil {
                Button { latestRetouchNotice = nil; endComparison(); session.undo(redo: false) } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44)
                }.disabled(!session.canUndo).accessibilityLabel("Undo").accessibilityIdentifier("photo.undo")
#if DEBUG
                    .accessibilityValue(Text(ProcessInfo.processInfo.arguments.contains("--angel-slider-ui-test") ? palette.theme.rawValue : ""))
#endif
                Button { latestRetouchNotice = nil; endComparison(); session.undo(redo: true) } label: {
                    Image(systemName: "arrow.uturn.forward").frame(width: 44, height: 44)
                }.disabled(!session.canRedo).accessibilityLabel("Redo").accessibilityIdentifier("photo.redo")
                Button {
                    endComparison()
                    session.export()
                } label: {
                    Text("Export").font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.75)
                        .padding(.horizontal, 11).frame(minHeight: 44)
                        .foregroundStyle(palette.ground)
                        .background(palette.mint, in: RoundedRectangle(cornerRadius: 13))
                }.accessibilityLabel("Export photo")
                    .accessibilityIdentifier("photo.export.header")
#if DEBUG
                    .accessibilityValue(Text(ProcessInfo.processInfo.arguments.contains("--angel-export-stability-ui-test")
                                             ? (session.rendering ? "preparing-preview" : "settled") : ""))
#endif
                    .disabled(session.busy != nil || session.pickingSubjects || session.previewFailed)
            }
        }.buttonStyle(.plain).padding(.trailing, 12).padding(.vertical, 6)
    }

    private var welcome: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "person.crop.rectangle.stack.fill").font(.system(size: 62))
                    .symbolRenderingMode(.hierarchical).foregroundStyle(palette.lavender)
                    .padding(.top, 40)
                Text("Pick a photo").font(.largeTitle.bold())
                Text("Tap a subject to lift it out. Refine the edges with a brush, try a look or reframe the shot.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                PhotosPicker(selection: $photoItem, matching: .images, preferredItemEncoding: .current) {
                    Label("Choose from Photos", systemImage: "photo.on.rectangle")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 54)
                        .foregroundStyle(palette.ground)
                        .background(palette.mint, in: RoundedRectangle(cornerRadius: 15))
                }.buttonStyle(.plain).padding(.top, 16)
                Button { filePicker = true } label: {
                    Label("Browse Files", systemImage: "folder").frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.bordered)
                Label("On device • PNG up to 4096 px", systemImage: "lock")
                    .font(.footnote).foregroundStyle(.secondary)
            }.frame(maxWidth: 430).padding(24).frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var studioStatus: some View {
        if let busy = session.busy {
            EditorTaskBar(title: busy, cancel: session.cancelOperation)
        } else if retouching, let notice = latestRetouchNotice {
            PhotoNoticeBubble(message: notice) { latestRetouchNotice = nil }
        }
    }

    private var stage: some View {
        VStack(spacing: 3) {
            GeometryReader { available in
                ZStack {
                    Color.clear.accessibilityHidden(true)
                    if focusedPreview {
                        PhotoStage(session:session,viewport:$photoViewport,tool:tool,brush:brush,
                                   brushSize:brushSize,comparing:comparing,inspectionOnly:true)
                    } else if retouching {
                        RetouchStage(session: session, mode: $retouchMode, donor: $retouchDonor,
                                     zoom: $retouchZoom, pan: $retouchPan, selection: $selectedRetouch,
                                     radius: retouchRadius, softness: retouchSoftness,
                                     selectedRadius: editRetouchRadius, matchLighting: retouchMatchLighting,
                                     comparing: comparing)
                    } else if tool == .markup && !comparing {
                        StudioMarkupStage(session: session, viewport: $markupViewport,
                                          tool: markupKind, color: markupColor, width: markupWidth)
                    } else {
                        PhotoStage(session: session, viewport: $photoViewport, tool: tool, brush: brush,
                                   brushSize: brushSize, comparing: comparing, inspectionOnly: focusedPreview)
                    }
                }
                .frame(width: available.size.width, height: available.size.height)
                .clipped()
            }.padding(.horizontal, 10)
                .modifier(PhotoFloatingStatus { studioStatus })
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("photo.preview.stage")
            HStack(spacing: 8) {
                Button {
                    comparing.toggle()
                    if retouching { session.setRetouchComparison(comparing) }
                } label: {
                    Label(LocalizedStringKey(comparing ? "Show edit" : retouching ? "Before retouch" : "Original"),
                          systemImage: "rectangle.lefthalf.inset.filled")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(minHeight: 44)
                }.foregroundStyle(comparing ? palette.mint : Color.white)
                    .disabled(retouching && (session.busy != nil || session.rendering || session.previewFailed))
                Spacer()
                ProgressView().controlSize(.small)
                    .frame(width: 16, height: 16)
                    .opacity(session.rendering ? 1 : 0)
                    .accessibilityHidden(!session.rendering)
                Text(LocalizedStringKey(session.previewFailed ? "RENDER FAILED" : comparing ?
                    (retouching && session.retouchBefore == nil ? "PREPARING BEFORE" : "BEFORE") :
                    retouching ? "RETOUCH" : tool == .markup ? "MARKUP" :
                    tool == .cutout && brush.isMaskBrush ? "MASK PREVIEW" :
                    tool == .crop ? "SOURCE CROP" : (session.pickingSubjects ? (session.subjectPicking == .replace ? "TAP TO REPLACE" : "TAP TO ADD") : "PREVIEW")))
                    .font(.caption2.monospaced().bold()).tracking(1).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .multilineTextAlignment(.center)
                Spacer()
                Button {
                    latestRetouchNotice = nil
                    endComparison()
                    if retouching { session.leaveRetouch() }
                    session.showAllForPicking(false); session.change { $0 = StudioRecipe() }
                    brush = .select; retouchDonor = nil; retouchMode = .automatic; retouchZoom = 1; retouchPan = .zero; selectedRetouch = nil
                    markupViewport = MarkupViewport(); photoViewport = PlayerViewportZoom()
                } label: { Image(systemName: "arrow.counterclockwise").frame(minWidth: 44, minHeight: 44) }
                    .disabled(!session.changed).accessibilityLabel("Reset photo edits")
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0)) { focusedPreview.toggle() }
                } label: {
                    Image(systemName: focusedPreview ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel(focusedPreview ? "Show editing tools" : "Expand photo preview")
            }.font(.caption.weight(.semibold)).padding(.horizontal, 18)
        }
    }

    private func updateRevealPreference() {
        session.setMaskEditing(!retouching && tool == .cutout && brush.isMaskBrush)
        session.setRevealEnabled(!reduceMotion && scenePhase == .active && !retouching &&
                                 !comparing && tool == .cutout && brush == .select)
    }

    private func synchronizeSelectedSpot() {
        guard let id = selectedRetouch else { return }
        guard let spot = session.recipe.retouches.first(where: { $0.id == id }) else {
            selectedRetouch = nil
            return
        }
        editRetouchRadius = spot.radius
        editRetouchSoftness = spot.softness
    }

    private func endComparison() {
        comparing = false
        session.setRetouchComparison(false)
    }

    private var shelf: some View {
        VStack(spacing: 0) {
            ScrollView {
                Group {
                    if retouching {
                        RetouchControls(session: session, mode: $retouchMode, donor: $retouchDonor,
                                        zoom: $retouchZoom, radius: $retouchRadius,
                                        softness: $retouchSoftness, matchLighting: $retouchMatchLighting,
                                        selection: $selectedRetouch, selectedRadius: $editRetouchRadius,
                                        selectedSoftness: $editRetouchSoftness, comparing: comparing)
                    } else if tool == .markup {
                        StudioMarkupControls(session: session, tool: $markupKind,
                                             color: $markupColor, width: $markupWidth, viewport: $markupViewport)
                    } else {
                        StudioControls(session: session, tool: tool, brush: $brush, brushSize: $brushSize)
                    }
                }.padding(.horizontal, 16).padding(.vertical, 10)
            }.id(retouching ? "retouch" : tool.rawValue)
                .disabled((comparing && !retouching) || session.busy != nil)
            Divider()
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 4) {
                    toolButton(.cutout)
                    retouchButton
                    toolButton(.markup)
                    ForEach(StudioTool.allCases.filter { $0 != .cutout && $0 != .markup }, id: \.self) { item in
                        toolButton(item)
                    }
                }.padding(6)
            }
        }.modifier(EditorGlass(radius: 20)).padding(.horizontal, 6)
    }

    private func toolButton(_ item: StudioTool) -> some View {
        let active = !retouching && tool == item
        return Button {
            if session.pickingSubjects { session.showAllForPicking(false) }
            endComparison()
            session.endGesture()
            if retouching { session.leaveRetouch(); selectedRetouch = nil }
            if item != .cutout { session.leaveCutout() }
            // The photo and tools must not crossfade as one page. Only the
            // selection pill animates locally; image identity stays stable.
            retouching = false; tool = item
        } label: {
            VStack(spacing: 4) {
                Image(systemName: item.icon).font(.title3)
                Text(LocalizedStringKey(item.rawValue)).font(.caption.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }.frame(minWidth: 62, minHeight: 56)
                .foregroundStyle(active ? palette.mint : Color.secondary)
                .background(active ? palette.mint.opacity(0.10) : .clear,
                            in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeInOut(duration:0.16),value:active)
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("photo.tool."+item.rawValue.lowercased())
    }

    private var retouchButton: some View {
        Button {
            if session.pickingSubjects { session.showAllForPicking(false) }
            endComparison()
            session.endGesture()
            session.leaveCutout()
            retouching = true
        } label: {
            VStack(spacing: 4) {
                Image(systemName: "bandage").font(.title3)
                Text("Retouch").font(.caption.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }.frame(minWidth: 70, minHeight: 56)
                .foregroundStyle(retouching ? palette.mint : Color.secondary)
                .background(retouching ? palette.mint.opacity(0.10) : .clear,
                            in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeInOut(duration:0.16),value:retouching)
        }.buttonStyle(.plain).accessibilityAddTraits(retouching ? .isSelected : [])
            .accessibilityIdentifier("photo.tool.retouch")
    }
}

/// Kept beside the output action, not in the editing layout or a transient toast.
struct StudioOriginalFrameNotice: View {
    var identifier = "photo.export.originalPrivacyNotice"
    var body: some View {
        Label("Original source — timeline privacy masks are not applied.", systemImage: "eye.slash")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.orange)
            .accessibilityIdentifier(identifier)
    }
}

private struct StudioShare: View {
    let result: StudioResult
    let append: ((URL) async throws -> Void)?
    let saveAsProject: Bool
    let onAdded: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var saved = false
    @State private var adding: Task<Void, Never>?
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if result.omitsTimelinePrivacyMask { StudioOriginalFrameNotice() }
                    Button {
                        saving = true
                        Task {
                            defer { saving = false }
                            do { try await StudioSource.save(result.url); saved = true }
                            catch { issue = error.localizedDescription }
                        }
                    } label: {
                        Label(LocalizedStringKey(saved ? "Saved to Photos" : (saving ? "Saving…" : "Save to Photos")),
                              systemImage: saved ? "checkmark.circle.fill" : "photo.badge.plus")
                    }.disabled(saving || saved || adding != nil)
                    ShareLink(item: result.url) {
                        Label("Share or save to Files", systemImage: "square.and.arrow.up")
                    }.disabled(adding != nil)
                    if let adding {
                        HStack {
                            ProgressView()
                            Text("Adding photo…")
                            Spacer()
                            Button("Cancel") { adding.cancel() }
                        }
                    } else if let append {
                        Button {
                            issue = nil
                            adding = Task {
                                defer { adding = nil }
                                do {
                                    try await append(result.url)
                                    onAdded()
                                } catch is CancellationError {
                                } catch { issue = error.localizedDescription }
                            }
                        } label: {
                            Label(LocalizedStringKey(saveAsProject ? "Save a photo project" : "Add a copy to timeline"), systemImage: "rectangle.stack.badge.plus")
                        }.disabled(saving).accessibilityIdentifier("photo.export.project")
                    }
                } header: {
                    Text("PNG • \(result.width) × \(result.height) px")
                } footer: {
                    Text(LocalizedStringKey(append != nil
                         ? "Saving to Projects adds the rendered photo as a still clip. The video preview fills transparent areas with black."
                         : "The PNG keeps transparency. Save a copy before closing the studio."))
                }
                if let issue { Text(NSLocalizedString(issue, comment: "")).font(.footnote).foregroundStyle(.secondary) }
                StudioJPEGSection(result: result).disabled(saving || adding != nil)
            }
            .navigationTitle("Export photo").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(saving || adding != nil) }
        }.interactiveDismissDisabled(saving || adding != nil)
    }
}
