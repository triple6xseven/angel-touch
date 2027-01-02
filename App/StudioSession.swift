import SwiftUI
import CoreImage
import EditingCore
import PhotosUI

enum StudioSubjectPicking: Equatable { case add, replace }

struct StudioMarkupAnchor: Equatable {
    let source: UUID
    let revision: UUID
    let recipe: StudioRecipe
}

struct StudioRequest: Identifiable {
    let id = UUID()
    var assetURL: URL?
    var frameTime: Double?
    var omitsTimelinePrivacyMask = false

    static func timelineSource(_ clip: Clip, url: URL, frameTime: Double? = nil) -> Self {
        Self(assetURL: url, frameTime: frameTime, omitsTimelinePrivacyMask: clip.privacyMask != nil)
    }
}

@MainActor
final class StudioSession: ObservableObject {
    private let lab = StudioLab()
    @Published private(set) var original: CGImage?
    @Published private(set) var uprightPixels: CGSize = .zero
    @Published private(set) var retouchBefore: CGImage?
    @Published private(set) var retouchNotice: String?
    @Published private(set) var maskReveal: MaskRevealFrame?
    private var revealGate = MaskRevealGate()
    var revealEnabled: Bool { revealGate.enabled }
    private var selectingSubjects = false
    private var samplingRetouch = false
    private var retouchIntent = UUID()
    @Published private(set) var preview: CGImage?
    @Published private(set) var thumbnails: [PhotoLook:CGImage] = [:]
    @Published private(set) var recipe = StudioRecipe()
    @Published private(set) var busy: String?
    @Published private(set) var subjectPicking: StudioSubjectPicking?
    private var maskEditing = false
    private var markupRevision = UUID()
    var pickingSubjects: Bool { subjectPicking != nil }
    @Published private(set) var borderScanning = false
    @Published private(set) var borderCandidate: UnitRegion?
    private var borderTask: Task<Void, Never>?
    private var borderScanToken = UUID()
    @Published private(set) var rendering = false
    @Published private(set) var previewFailed = false
    @Published var issue: String?
    @Published var result: StudioResult?
    @Published private(set) var readyExport: StudioResult?
    private var maskIntent = UUID()
    private var operation: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
#if DEBUG
    private var debugNextMarkupRenderBarrier: AsyncStream<Void>?
#endif
    private struct DisplayFrame {
        let source:UUID
        let base:StudioRecipe
        let snapshot:StudioRecipe
        let image:CGImage
    }
    private var acceptedDisplay:DisplayFrame?
    // Only the opposite render intent for the exact same source/recipe.
    // 1600px previews, never export-resolution buffers or history entries.
    private var alternateDisplay:DisplayFrame?

    func releaseAlternatePreview() { alternateDisplay=nil }
    private var compareTask: Task<Void, Never>?
    private var back: [StudioRecipe] = []
    private var forward: [StudioRecipe] = []
    private var gestureStart: StudioRecipe?
    private var exportSource = UUID()
    private var exportRevision = UUID()
    var photoSourceIdentity: UUID { exportSource }
    private var cached: (source: UUID, recipe: StudioRecipe, file: StudioResult)?

    var canUndo: Bool { !back.isEmpty || gestureStart.map { $0 != recipe } == true }
    var canRedo: Bool { !forward.isEmpty }
    var changed: Bool { recipe != StudioRecipe() }
    var edit: PhotoEdit { recipe.edit }

    func cancelOperation() {
        invalidateReveal()
        operation?.cancel()
    }

    private func invalidateReveal() {
        revealGate.invalidate()
        maskReveal = nil
    }

    func setRevealEnabled(_ enabled: Bool) {
        revealGate.setEnabled(enabled)
        if !enabled { maskReveal = nil }
    }

    /// Leaving the Cutout tool invalidates pending inference publication
    /// and any not-yet-produced animation without cancelling unrelated exports.
    func leaveCutout() {
        maskIntent = UUID()
        invalidateReveal()
        if selectingSubjects { operation?.cancel() }
    }

    func close() {
        exportRevision = UUID()
        cancelBorderScan()
        maskIntent = UUID()
        leaveRetouch()
        cancelOperation()
        renderTask?.cancel()
        alternateDisplay=nil
        acceptedDisplay=nil
        setRetouchComparison(false)
        maskReveal = nil
        rendering = false
    }

    private func run(_ title: String, work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        busy = title
        operation = Task {
            defer { busy = nil; operation = nil }
            do { try await work() }
            catch is CancellationError { }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }

    func open(_ request: StudioRequest) {
        guard let url = request.assetURL, original == nil else { return }
        run("Opening source") { [self] in
            if let time = request.frameTime {
                let file = try await StudioSource.frame(url: url, seconds: time)
                try await load(file.url, owner: file, omitsTimelinePrivacyMask: request.omitsTimelinePrivacyMask)
            } else {
                try await load(url, owner: nil, omitsTimelinePrivacyMask: request.omitsTimelinePrivacyMask)
            }
        }
    }

    func open(_ url: URL) {
        run("Reading file") { [self] in
            let file = try await StudioSource.files(url)
            try await load(file.url, owner: file)
        }
    }

    func open(_ item: PhotosPickerItem) {
        run("Reading photo") { [self] in
            guard let file = try await item.loadTransferable(type: PickedPhoto.self)?.file
            else { throw StudioIssue.input }
            try await load(file.url, owner: file)
        }
    }

    func replaceBackground(photo: PhotosPickerItem? = nil, fileURL: URL? = nil) {
        guard original != nil else { return }
        let intent = maskIntent, source = exportSource
        run("Loading background") { [self] in
            let file: PickerOwnedFile
            if let fileURL {
                file = try await StudioSource.files(fileURL)
            } else {
                guard let photo, let picked = try await photo.loadTransferable(type: PickedPhoto.self)
                else { throw StudioIssue.input }
                file = picked.file
            }
            let next = StudioBackground(file: file)
            _ = try await lab.background(next, export: false)
            try Task.checkCancellation()
            guard maskIntent == intent, exportSource == source else { return }
            change { $0.background = next }
        }
    }

    private func load(_ url: URL, owner: PickerOwnedFile?, omitsTimelinePrivacyMask: Bool = false) async throws {
        cancelBorderScan()
        renderTask?.cancel()
        let (image, dimensions) = try await lab.open(url: url, owner: owner,
                                                      omitsTimelinePrivacyMask: omitsTimelinePrivacyMask)
        let swatches = try? await lab.thumbnails()
        try Task.checkCancellation()
        maskIntent = UUID()
        retouchIntent = UUID()
        invalidateReveal()
        setRetouchComparison(false)
        exportSource = UUID()
        exportRevision = UUID()
        cached = nil
        readyExport = nil
        result = nil
        uprightPixels = dimensions
        original = image
        subjectPicking = nil
        preview = image
        acceptedDisplay=DisplayFrame(source:exportSource,base:StudioRecipe(),snapshot:StudioRecipe(),image:image)
        alternateDisplay=nil
        thumbnails = swatches ?? [:]
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--angel-photo-demo") {
            guard thumbnails.count == PhotoLook.allCases.count else { throw StudioIssue.input }
            try await qualifyRetouchHistory(url: url)
            change { $0.edit.look = .chrome; $0.edit.crop = .square }
            startGesture()
            change { $0.edit.zoom = 1.2 }
            change { $0.edit.zoom = 1.08 }
            endGesture()
            undo(redo: false)
            guard edit.zoom == 1, edit.look == .chrome else { throw StudioIssue.input }
            undo(redo: true)
            await renderTask?.value
            guard edit.zoom == 1.08, let preview, preview.width == preview.height, issue == nil else {
                throw StudioIssue.input
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-crop-demo") {
                change { $0.edit = PhotoEdit() }
                change { $0.edit.adjustCrop(.topLeft, dx: 0.20, dy: 0.18, width: image.width, height: image.height) }
                let expected = edit.cropRect(width: image.width, height: image.height)
                undo(redo: false)
                guard edit.crop == .original else { throw StudioIssue.input }
                undo(redo: true)
                await renderTask?.value
                guard let expected, let cropped = self.preview,
                      cropped.width == expected.width, cropped.height == expected.height,
                      expected.x > 0, expected.y > 0 else { throw StudioIssue.input }
            }
            guard let actualPreview = self.preview else { throw StudioIssue.input }
            let file = try await lab.export(recipe)
            guard file.width == actualPreview.width, file.height == actualPreview.height else { throw StudioIssue.input }
            let name = ProcessInfo.processInfo.arguments.contains("--angel-crop-demo") ? "angel-crop-ready" : "angel-photo-ready"
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            let folder = file.url.deletingLastPathComponent().lastPathComponent
            try Data(folder.utf8).write(to: marker, options: .atomic)
        }
#endif
    }

#if DEBUG
    /// The actual original-frame PNG and its immutable output context must
    /// survive the normal export/cache path; a newly imported photo must not
    /// inherit a warning from the prior timeline source.
    static func qualifySourceFramePrivacy(_ request: StudioRequest) async throws -> CGImage {
        let session = StudioSession()
        defer { session.close() }
        session.open(request)
        guard let opening = session.operation else { throw StudioIssue.input }
        await opening.value
        guard session.original != nil, session.issue == nil else { throw StudioIssue.input }
        session.export()
        guard let exporting = session.operation else { throw StudioIssue.input }
        await exporting.value
        guard let exported = session.result, exported.omitsTimelinePrivacyMask,
              session.readyExport?.url == exported.url else { throw StudioIssue.input }
        defer { try? FileManager.default.removeItem(at: exported.url.deletingLastPathComponent()) }
        let raw = try PhotoRenderer().load(exported.url)
        session.result = nil
        session.presentExport()
        guard session.result?.omitsTimelinePrivacyMask == true,
              session.result?.url == exported.url else { throw StudioIssue.input }
        session.result = nil
        let other = try RetouchQualification.groupFixture()
        session.open(other.url)
        guard let replacing = session.operation else { throw StudioIssue.input }
        await replacing.value
        guard session.issue == nil, session.readyExport == nil else { throw StudioIssue.input }
        session.export()
        guard let cleanExport = session.operation else { throw StudioIssue.input }
        await cleanExport.value
        guard let independent = session.result else { throw StudioIssue.input }
        defer { try? FileManager.default.removeItem(at: independent.url.deletingLastPathComponent()) }
        guard !independent.omitsTimelinePrivacyMask, independent.url != exported.url,
              independent.width != exported.width || independent.height != exported.height else { throw StudioIssue.input }
        return raw
    }

    /// Actual session history and actor display/export, on the existing
    /// disposable photo demo source. The existing ready marker is only
    /// emitted if this witness succeeds.
    private func qualifyRetouchHistory(url: URL) async throws {
        let bytes = try Data(contentsOf: url)
        guard let a = RetouchSpot(donor: CGPoint(x: 0.3, y: 0.4), target: CGPoint(x: 0.5, y: 0.4),
                                  radius: 0.025, softness: 0.6, lightGain: 1.1),
              let b = RetouchSpot(donor: CGPoint(x: 0.4, y: 0.6), target: CGPoint(x: 0.6, y: 0.6),
                                  radius: 0.035, softness: 0.7),
              let c = RetouchSpot(donor: CGPoint(x: 0.6, y: 0.5), target: CGPoint(x: 0.7, y: 0.5),
                                  radius: 0.02, softness: 0.4) else { throw StudioIssue.input }
        // A native slider may deliver its value but lose the editing-ended
        // callback. Undo must still be enabled and finalize the group once.
        beginControlGesture()
        change { $0.edit.exposure = 0.3 }
        change { $0.edit.exposure = 0.6 }
        try RetouchQualification.require(canUndo, "pending control gesture must be undoable")
        undo(redo: false)
        try RetouchQualification.require(edit.exposure == 0, "missing slider end: one undo")
        undo(redo: true)
        try RetouchQualification.require(edit.exposure == 0.6, "missing slider end: redo")
        undo(redo: false)
        back.removeAll(); forward.removeAll()
        // A grouped brush and individual edits use the actual shared
        // session history. One undo removes the whole stroke.
        commitRetouches([a, b, c])
        try RetouchQualification.require(recipe.retouches == [a,b,c], "group commit")
        undo(redo: false)
        try RetouchQualification.require(recipe.retouches.isEmpty, "group undo required more than one step")
        undo(redo: true)
        try RetouchQualification.require(recipe.retouches == [a,b,c], "group redo required more than one step")
        adjustRetouch(id: b.id, radius: 0.045, softness: 0.25)
        guard let edited = b.adjusting(radius: 0.045, softness: 0.25) else { throw StudioIssue.input }
        try RetouchQualification.require(recipe.retouches == [a,edited,c], "edit changed spot identity")
        removeRetouch(id: a.id)
        try RetouchQualification.require(recipe.retouches == [edited,c], "individual deletion")
        // The captured ID still refers to B after A deletion shifts indices.
        adjustRetouch(id: b.id, radius: 0.04, softness: 0.4)
        guard let editedAgain = edited.adjusting(radius: 0.04, softness: 0.4) else { throw StudioIssue.input }
        try RetouchQualification.require(recipe.retouches == [editedAgain,c], "stale index edited another spot")
        undo(redo: false)
        try RetouchQualification.require(recipe.retouches == [edited,c], "individual edit undo")
        undo(redo: false)
        try RetouchQualification.require(recipe.retouches == [a,edited,c], "individual delete undo")
        undo(redo: false)
        try RetouchQualification.require(recipe.retouches == [a,b,c], "radius undo")
        undo(redo: false)
        try RetouchQualification.require(recipe.retouches.isEmpty && canRedo, "group undo after edits")
        // Missing identity and empty batch must not consume redo.
        removeRetouch(id: UUID())
        adjustRetouch(id: UUID(), radius: 0.03, softness: 0.5)
        commitRetouches([])
        try RetouchQualification.require(recipe.retouches.isEmpty && canRedo, "no-op invalidated redo")
        // Verify a same-valued distinct ID is not accidentally removed.
        guard let twin = RetouchSpot(donor: a.donor, target: a.target, radius: a.radius,
                                     softness: a.softness, lightGain: a.lightGain) else { throw StudioIssue.input }
        commitRetouches([a,twin])
        removeRetouch(id: twin.id)
        try RetouchQualification.require(recipe.retouches == [a], "duplicate geometry deletion removed wrong identity")
        change { $0 = StudioRecipe() }
        await renderTask?.value
        back.removeAll()
        forward.removeAll()
        retouch(a)
        retouch(b)
        undo(redo: false)
        try RetouchQualification.require(recipe.retouches == [a], "first undo")
        undo(redo: false)
        try RetouchQualification.require(recipe.retouches.isEmpty, "second undo")
        undo(redo: true)
        try RetouchQualification.require(recipe.retouches == [a], "first redo")
        undo(redo: true)
        try RetouchQualification.require(recipe.retouches == [a, b], "second redo")
        undo(redo: false)
        retouch(c)
        try RetouchQualification.require(!canRedo && recipe.retouches == [a, c], "redo branch not invalidated")
        await renderTask?.value
        guard let displayed = preview, !previewFailed else { throw StudioIssue.input }
        let exported = try await lab.export(recipe)
        defer { try? FileManager.default.removeItem(at: exported.url.deletingLastPathComponent()) }
        let decoded = try PhotoRenderer().load(exported.url, maxPixelSize: 4096)
        let delta = try RetouchQualification.delta(displayed, decoded)
        let alpha = try RetouchQualification.alphaDelta(displayed, decoded)
        try RetouchQualification.require(delta <= 1 && alpha == 0, "session preview/decoded PNG mismatch")
        try RetouchQualification.require(try Data(contentsOf: url) == bytes, "session changed source file")
        change { $0 = StudioRecipe() }
        await renderTask?.value
        back.removeAll()
        forward.removeAll()
        try RetouchQualification.require(!previewFailed && recipe == StudioRecipe(), "session reset failed")
        // A separate real session runs the actual Auto actor batch on a
        // small owned two-defect texture fixture without nesting in this
        // demo's source-opening operation.
        let race = StudioSession()
        let groupFile = try RetouchQualification.groupFixture()
        let (raceImage, racePixels) = try await race.lab.open(url: groupFile.url, owner: groupFile)
        race.original = raceImage
        race.preview = raceImage
        race.uprightPixels = racePixels
        let targets = [CGPoint(x: 40.5/128, y: 50.5/101), CGPoint(x: 49.5/128, y: 48.5/101)]
        let radius = 0.06
        race.autoRetouchBatch(targets: targets, radius: radius, softness: 0.35, matchLighting: true)
        guard let batch = race.operation else { throw StudioIssue.input }
        await batch.value
        await race.renderTask?.value
        let accepted = race.recipe.retouches
        try RetouchQualification.require(!accepted.isEmpty && accepted.count <= 2 && !race.previewFailed,
                                         "actual grouped sampler declined all clean alternatives")
        for acceptedSpot in accepted {
            for target in targets {
                let dx = (acceptedSpot.donor.x-target.x)*racePixels.width
                let dy = (acceptedSpot.donor.y-target.y)*racePixels.height
                let separation = CGFloat(acceptedSpot.radius+radius)*min(racePixels.width, racePixels.height)
                try RetouchQualification.require(hypot(dx,dy)+0.01 >= separation,
                                                 "actual batch donor overlapped a declared target")
            }
        }
        race.undo(redo: false)
        try RetouchQualification.require(race.recipe.retouches.isEmpty && race.canRedo, "actual batch undo")
        race.undo(redo: true)
        try RetouchQualification.require(race.recipe.retouches == accepted, "actual batch redo")
        race.undo(redo: false)
        await race.renderTask?.value
        try RetouchQualification.require(race.canRedo && race.recipe.retouches.isEmpty, "cancel fixture baseline")
        race.autoRetouchBatch(targets: targets, radius: radius, softness: 0.35, matchLighting: true)
        guard let pending = race.operation else { throw StudioIssue.input }
        race.leaveRetouch()
        await pending.value
        try RetouchQualification.require(race.recipe.retouches.isEmpty && race.canRedo, "cancelled batch changed history")
        // Undo is live while sampling. Changing the recipe must also
        // request cancellation immediately, not merely discard a late
        // result after all queued donor searches have finished.
        race.undo(redo: true)
        await race.renderTask?.value
        try RetouchQualification.require(race.recipe.retouches == accepted, "undo cancel baseline")
        race.autoRetouchBatch(targets: targets, radius: radius, softness: 0.35, matchLighting: true)
        guard let superseded = race.operation else { throw StudioIssue.input }
        race.undo(redo: false)
        try RetouchQualification.require(superseded.isCancelled, "Undo did not cancel obsolete donor worker")
        await superseded.value
        await race.renderTask?.value
        try RetouchQualification.require(race.recipe.retouches.isEmpty && race.canRedo,
                                         "Undo during Auto changed history after cancellation")
        // Exercise the current-result share shortcut, not just lab.export.
        // Old exported pixels must not be presented after history changes.
        guard let manual = RetouchSpot(donor: CGPoint(x: 20.5/128, y: 50.5/101),
                                       target: targets[0], radius: radius, softness: 0.35) else {
            throw StudioIssue.input
        }
        race.retouch(manual)
        await race.renderTask?.value
        race.export()
        guard let exportTask = race.operation else { throw StudioIssue.input }
        await exportTask.value
        guard let editedFile = race.readyExport, let editedPreview = race.preview,
              race.result?.url == editedFile.url, !race.previewFailed, race.issue == nil else { throw StudioIssue.input }
        defer { try? FileManager.default.removeItem(at: editedFile.url.deletingLastPathComponent()) }
        let png = try PhotoRenderer().load(editedFile.url, maxPixelSize: 4096)
        let editedPixel = RetouchQualification.pixel(png, 40, 50)
        try RetouchQualification.require(zip(editedPixel, RetouchQualification.pixel(editedPreview, 40, 50))
            .allSatisfy { abs(Int($0.0)-Int($0.1)) <= 1 },
            "share fixture differs from current preview")
        race.presentExport()
        try RetouchQualification.require(race.result?.url == editedFile.url, "current export not presented")
        race.result = nil
        race.undo(redo: false)
        await race.renderTask?.value
        guard let undone = race.preview, !race.previewFailed, race.issue == nil else { throw StudioIssue.input }
        try RetouchQualification.require(zip(RetouchQualification.pixel(undone, 40, 50), editedPixel)
            .contains { abs(Int($0.0)-Int($0.1)) > 20 },
            "export regression fixture has no visible pixel change")
        race.presentExport()
        try RetouchQualification.require(race.readyExport == nil && race.result == nil,
                                         "Undo presented stale edited PNG")
        race.undo(redo: true)
        await race.renderTask?.value
        try RetouchQualification.require(race.readyExport?.url == editedFile.url, "exact Redo did not restore cache")
        race.undo(redo: false)
        await race.renderTask?.value
        race.export()
        guard let obsoleteExport = race.operation else { throw StudioIssue.input }
        race.undo(redo: true)
        await obsoleteExport.value
        await race.renderTask?.value
        try RetouchQualification.require(!obsoleteExport.isCancelled && race.issue == nil && !race.previewFailed && race.result == nil,
                                         "obsolete export failed or presented instead of reaching publication check")
        race.presentExport()
        try RetouchQualification.require(race.readyExport?.url == editedFile.url && race.result?.url == editedFile.url,
                                         "late obsolete export replaced current cached PNG")
        race.result = nil
        let photoWorkflow = ProcessInfo.processInfo.arguments.contains("--angel-crop-demo")
            ? "Not repeated for the crop-only screenshot."
            : try await race.qualifyUnifiedPhotoWorkflow(sourceURL: groupFile.url)
        race.close()
        let inference = try await MaskInferenceQualification.run()
        let statusLayout = try PhotoFloatingStatusQualification.run()
        let receipt = ["marker": "RETOUCH_HISTORY_V1", "undoRedo": "passed",
                       "originalUnchanged": "true", "pngMaxChannelDelta": String(delta),
                       "pngAlphaDelta": String(alpha), "groupUndoCount": "1", "groupRedoCount": "1",
                       "editDeleteStableID": "true", "staleNoOp": "true", "cancelNoOp": "true",
                       "actualBatchAccepted": String(accepted.count), "maskInference": inference,
                       "undoCancelsSampling": "true", "exportRecipeBound": "true", "photoOneTapExport":"PHOTO_EXPORT_ONE_TAP_V1", "photoStatusLayout": statusLayout, "photoWorkflow": photoWorkflow]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("angel-retouch-history.json")
        try JSONEncoder().encode(receipt).write(to: file, options: .atomic)
    }
    /// Real actor rendering and Studio history on the existing small owned
    /// fixture. The editing-preview override never changes the export.
    private func qualifyUnifiedPhotoWorkflow(sourceURL: URL) async throws -> String {
        let bytes = try Data(contentsOf: sourceURL)
        change { $0 = StudioRecipe() }
        await renderTask?.value
        guard let baseline = preview else { throw StudioIssue.input }
        let x = baseline.width / 2, y = baseline.height / 2
        let originalPixel = RetouchQualification.pixel(baseline, x, y)
        let transparentPoint=(3,baseline.height-5)
        try RetouchQualification.require(RetouchQualification.pixel(baseline,transparentPoint.0,transparentPoint.1)[3]<5,
                                         "fixture is not a transparent PNG")
        setMaskEditing(true)
        try RetouchQualification.require(!rendering && preview.map{RetouchQualification.pixel($0,transparentPoint.0,transparentPoint.1)[3]<5}==true,
                                         "unchanged transparent PNG triggered a tool-switch render")
        setMaskEditing(false)
        try RetouchQualification.require(!rendering && preview.map{RetouchQualification.pixel($0,transparentPoint.0,transparentPoint.1)[3]<5}==true,
                                         "unchanged transparent PNG lost alpha on return")
        change { $0.edit.backdrop = .white }
        await renderTask?.value
        guard let unmasked = preview else { throw StudioIssue.input }
        try RetouchQualification.require(!recipe.hasMask && RetouchQualification.pixel(unmasked, x, y) == originalPixel,
                                         "preselected fill painted pixels before mask")
        setMaskEditing(true); await renderTask?.value
        let point = CGPoint(x: 0.5, y: 0.5)
        draw(MaskStroke(points: [point], diameter: 0.18, restore: false))
        await renderTask?.value
        guard let erased = preview else { throw StudioIssue.input }
        let erasedRecipe = recipe
        try RetouchQualification.require(recipe.edit.backdrop == .white &&
                                         RetouchQualification.pixel(erased, x, y)[3] < 5,
                                         "erase preview did not expose actual alpha")
        setMaskEditing(false); await renderTask?.value
        guard let filled = preview else { throw StudioIssue.input }
        try RetouchQualification.require(recipe == erasedRecipe &&
                                         RetouchQualification.pixel(filled, x, y).allSatisfy { $0 > 245 },
                                         "background review changed history or fill")
        let filledExport = try await lab.export(recipe)
        defer { try? FileManager.default.removeItem(at: filledExport.url.deletingLastPathComponent()) }
        let decodedFill = try PhotoRenderer().load(filledExport.url)
        try RetouchQualification.require(RetouchQualification.pixel(decodedFill, x, y).allSatisfy { $0 > 245 },
                                         "actual exported fill differs from composed preview")
        setMaskEditing(true)
        try RetouchQualification.require(!rendering && preview.map{RetouchQualification.pixel($0,x,y)[3]<5}==true,
                                         "raw mask preview flashed the filled frame on tool switch")
        setMaskEditing(false)
        try RetouchQualification.require(!rendering && preview.map{RetouchQualification.pixel($0,x,y).allSatisfy{$0>245}}==true,
                                         "composed preview flashed the raw mask on tool switch")
        setMaskEditing(true)
        try RetouchQualification.require(!rendering && preview.map{RetouchQualification.pixel($0,x,y)[3]<5}==true,
                                         "second raw-mask switch did not use its exact accepted frame")
        draw(MaskStroke(points: [point], diameter: 0.18, restore: true))
        await renderTask?.value
        guard let restored = preview else { throw StudioIssue.input }
        try RetouchQualification.require(zip(RetouchQualification.pixel(restored, x, y), originalPixel)
            .allSatisfy { abs(Int($0.0) - Int($0.1)) <= 1 },
                                         "restore did not restore original foreground")
        undo(redo: false); await renderTask?.value
        guard let undone = preview else { throw StudioIssue.input }
        try RetouchQualification.require(recipe == erasedRecipe && RetouchQualification.pixel(undone, x, y)[3] < 5,
                                         "Undo did not restore raw mask")
        setMaskEditing(false); await renderTask?.value
        let beforeMark = recipe
        guard let anchor = markupAnchor(),
              let start = MarkupPoint(x: 0.18, y: 0.25),
              let finish = MarkupPoint(x: 0.8, y: 0.25),
              let mark = MarkupStroke(kind: .line, points: [start, finish], color: .red, width: 0.04)
        else { throw StudioIssue.input }
        guard let baseImage=preview,let sourceImage=original,
              let baseGeometry=PhotoMarkupGeometry(edit:recipe.edit,width:sourceImage.width,height:sourceImage.height),
              let secondStart=MarkupPoint(x:0.18,y:0.7),let secondEnd=MarkupPoint(x:0.8,y:0.7),
              let second=MarkupStroke(kind:.line,points:[secondStart,secondEnd],color:.mint,width:0.04)
        else { throw StudioIssue.input }
        let (held,release)=AsyncStream<Void>.makeStream()
        defer { release.finish() }
        debugNextMarkupRenderBarrier=held
        try RetouchQualification.require(commitMarkup(mark, anchor: anchor), "Studio mark not committed")
        await Task.yield()
        try RetouchQualification.require(rendering && unpaintedMarkup == [mark], "first held mark lost its overlay")
        guard let secondAnchor=markupAnchor() else { throw StudioIssue.input }
        let (heldSecond,releaseSecond)=AsyncStream<Void>.makeStream()
        defer { releaseSecond.finish() }
        debugNextMarkupRenderBarrier=heldSecond
        try RetouchQualification.require(commitMarkup(second,anchor:secondAnchor),"second mark rejected while first raster pending")
        try RetouchQualification.require(unpaintedMarkup == [mark,second], "pending marks lost or duplicated")
        release.finish();releaseSecond.yield(());releaseSecond.finish()
        await renderTask?.value
        let marked = recipe
        try RetouchQualification.require(marked.markup == [mark,second] && unpaintedMarkup == [],
                                         "accepted composite did not retire exactly its painted prefix")
        let reference=try MarkupPainter.renderStudio(baseImage,strokes:[mark,second],geometry:baseGeometry)
        let rapidExport=try await lab.export(marked)
        defer { try? FileManager.default.removeItem(at:rapidExport.url.deletingLastPathComponent()) }
        let rapidPNG=try PhotoRenderer().load(rapidExport.url)
        guard let rapidPreview=preview else { throw StudioIssue.input }
        try RetouchQualification.require(try RetouchQualification.delta(reference,rapidPreview)<=1 &&
            RetouchQualification.delta(reference,rapidPNG)<=1 && RetouchQualification.alphaDelta(reference,rapidPNG)==0,
            "rapid markup raster differs from painting both marks exactly once")
        undo(redo: false); await renderTask?.value
        try RetouchQualification.require(recipe.markup == [mark],"second mark did not have its own Undo")
        undo(redo: false); await renderTask?.value
        try RetouchQualification.require(recipe == beforeMark && !commitMarkup(mark, anchor: anchor),
                                         "first Undo or stale gesture failed")
        undo(redo: true); await renderTask?.value
        try RetouchQualification.require(recipe.markup == [mark],"first Redo missing")
        undo(redo: true); await renderTask?.value
        try RetouchQualification.require(recipe == marked, "second Redo did not restore mark")
        guard let staleCropAnchor=markupAnchor() else { throw StudioIssue.input }
        // The same source-space marks follow an asymmetric crop and rotation.
        change { $0.edit.crop = .square; $0.edit.quarterTurns = 1; $0.edit.mirrored = true }
        try RetouchQualification.require(!commitMarkup(second,anchor:staleCropAnchor),"crop change accepted stale ink")
        await renderTask?.value
        guard let original, let displayed = preview,
              let geometry = PhotoMarkupGeometry(edit: recipe.edit, width: original.width, height: original.height),
              let mid = MarkupPoint(x: 0.5, y: 0.25) else { throw StudioIssue.input }
        let output = geometry.outputPoint(mid)
        let px = Int(output.x.rounded(.down)), py = Int(output.y.rounded(.down))
        guard px >= 0, py >= 0, px < displayed.width, py < displayed.height else { throw StudioIssue.input }
        let ink = RetouchQualification.pixel(displayed, px, py)
        let export = try await lab.export(recipe)
        defer { try? FileManager.default.removeItem(at: export.url.deletingLastPathComponent()) }
        let png = try PhotoRenderer().load(export.url)
        let sourceUnchanged = try Data(contentsOf: sourceURL) == bytes
        try RetouchQualification.require(ink[0] > 220 && ink[1] < 75 && ink[2] < 85 &&
                                         zip(ink, RetouchQualification.pixel(png, px, py)).allSatisfy { abs(Int($0.0)-Int($0.1)) <= 1 } &&
                                         sourceUnchanged,
                                         "source anchored mark missing from decoded PNG")
        return "PHOTO_SWITCH_FRAME_V1: synchronous raw/composed preview swaps with exact alpha, no intermediate render on repeat. PHOTO_WORKSPACE_V1: preselected fill, transparent erase/restore, unchanged export recipe, one mark Undo/Redo, stale gesture refused and rotated marked PNG. PHOTO_MARKUP_CONTINUITY_V1: two exact marks committed with first composite held, prior prefix overlay retired, separate Undo/Redo, stale crop rejected, actual decoded PNG and preview equal one paint of each mark."
    }

#endif

    /// The selection is only committed once Vision returns a valid mask.
    /// A tap on empty space leaves the previous edit and undo stack intact.
    func select(_ point: CGPoint?) {
        guard operation == nil else { return }
        selectingSubjects = true
        invalidateReveal()
        let mode = subjectPicking
        let existing = mode == .add ? recipe.subjects ?? [] : []
        let next = point.map { existing + [$0] } ?? []
        let intent = maskIntent
        run("Finding subjects on device") { [self] in
            defer { selectingSubjects = false }
            _ = try await lab.select(next)
            try Task.checkCancellation()
            guard maskIntent == intent else { return }
            subjectPicking = nil
            let replaceCorrections = mode == .replace && !recipe.strokes.isEmpty
            if recipe.subjects == next && !replaceCorrections { refresh(reveal: revealEnabled) }
            else {
                change(reveal: revealEnabled) {
                    $0.subjects = next
                    // Corrections of a different subject must not leak into
                    // the newly selected matte. One Undo restores both.
                    if mode == .replace { $0.strokes = [] }
                }
            }
        }
    }

    func showAllForPicking(_ show: Bool) {
        showSubjectPicker(show ? .add : nil)
    }

    func chooseDifferentSubject() {
        showSubjectPicker(.replace)
    }

    private func showSubjectPicker(_ mode: StudioSubjectPicking?) {
        guard subjectPicking != mode else { return }
        exportRevision = UUID()
        maskIntent = UUID()
        subjectPicking = mode
        refresh()
    }

    func change(reveal: Bool = false, _ update: (inout StudioRecipe) -> Void) {
        var next = recipe
        update(&next)
        next.edit = next.edit.normalized
        guard next != recipe else { return }
        exportRevision = UUID()
        invalidateMarkupGesture()
        if next.retouches != recipe.retouches { retouchNotice = nil }
        retouchIntent = UUID()
        if next.subjects != recipe.subjects || next.strokes != recipe.strokes ||
            next.background != recipe.background || next.edit != recipe.edit ||
            next.retouches != recipe.retouches {
            maskIntent = UUID()
        }
        if gestureStart == nil {
            back.append(recipe)
            if back.count > 40 { back.removeFirst() }
        }
        forward.removeAll()
        recipe = next
        synchronizeReadyExport()
        refresh(reveal: reveal)
    }

    /// A discrete slider/ruler starts once per interaction. If UIKit or
    /// SwiftUI dropped the previous end callback, finish that edit now.
    func beginControlGesture() {
        endGesture()
        startGesture()
    }

    func startGesture() {
        if gestureStart == nil { gestureStart = recipe }
    }

    func endGesture() {
        guard let start = gestureStart else { return }
        gestureStart = nil
        if start != recipe {
            back.append(start)
            if back.count > 40 { back.removeFirst() }
            objectWillChange.send()
        }
    }

    func pan(_ delta: CGSize) {
        guard let original else { return }
        startGesture()
        guard let start = gestureStart else { return }
        change {
            $0.edit = start.edit
            $0.edit.pan(x: delta.width, y: delta.height, width: original.width, height: original.height)
        }
    }

    func undo(redo: Bool) {
        endGesture()
        invalidateMarkupGesture()
        maskIntent = UUID()
        retouchIntent = UUID()
        // The outstanding donor search belongs to the superseded recipe.
        // Do not wait for up to eight obsolete samples before accepting a
        // new edit. The worker checks cancellation between candidates/rows.
        if samplingRetouch { operation?.cancel() }
        retouchNotice = nil
        subjectPicking = nil
        if redo {
            guard let next = forward.popLast() else { return }
            back.append(recipe)
            exportRevision = UUID()
            recipe = next
        } else {
            guard let previous = back.popLast() else { return }
            forward.append(recipe)
            exportRevision = UUID()
            recipe = previous
        }
        synchronizeReadyExport()
        refresh()
    }

    /// Read-only, cancellable source scan. The user can keep editing looks or
    /// other tools; a suggestion never silently replaces a manual crop.
    func scanPhotoBorders() {
        guard original != nil, borderTask == nil else { return }
        let source = exportSource, token = UUID(), worker = lab
        borderScanToken = token; borderCandidate = nil; borderScanning = true
        borderTask = Task {
            defer {
                if borderScanToken == token { borderTask = nil; borderScanning = false }
            }
            do {
                let found = try await worker.detectPhotoBorders()
                try Task.checkCancellation()
                guard exportSource == source, borderScanToken == token else { return }
                if let found { borderCandidate = found }
                else { issue = "No reliable border found. Your current crop is unchanged." }
            } catch is CancellationError {} catch {
                if borderScanToken == token && exportSource == source { issue = error.localizedDescription }
            }
        }
    }

    func cancelBorderScan() {
        borderScanToken = UUID()
        borderTask?.cancel(); borderTask = nil
        borderScanning = false; borderCandidate = nil
    }

    func applyDetectedBorders() {
        guard let candidate = borderCandidate else { return }
        borderCandidate = nil
        endGesture()
        change { $0.edit.setUprightFreeCrop(candidate) }
    }

    func draw(_ stroke: MaskStroke) {
        guard original != nil, operation == nil, !rendering, !previewFailed else { return }
        guard recipe.strokes.count < 200 else { issue = StudioIssue.strokeLimit.localizedDescription; return }
        change { $0.strokes.append(stroke) }
    }

    func leaveRetouch() {
        retouchIntent = UUID()
        retouchNotice = nil
        if samplingRetouch { operation?.cancel() }
        let lab = lab
        Task { await lab.releaseRetouchDetail() }
    }

    /// Release a tap or a bounded stroke, then resolve donors off the main
    /// actor. No entire-photo render or inference is done during movement.
    func autoRetouch(target: CGPoint, radius: Double, softness: Double, matchLighting: Bool) {
        autoRetouchBatch(targets: [target], radius: radius, softness: softness, matchLighting: matchLighting)
    }

    func autoRetouchBatch(targets: [CGPoint], radius: Double, softness: Double, matchLighting: Bool) {
        guard operation == nil, !rendering, !previewFailed, !targets.isEmpty else { return }
        let remaining = RetouchSpot.limit - recipe.retouches.count
        guard remaining > 0 else { issue = RetouchFailure.limit.localizedDescription; return }
        guard targets.count <= RetouchStroke.maximum else { issue = RetouchFailure.limit.localizedDescription; return }
        let intent = retouchIntent
        let pixels = uprightPixels
        let previousTargets = recipe.retouches.map(RetouchTarget.init)
        retouchNotice = nil
        samplingRetouch = true
        run("Sampling nearby texture") { [self] in
            defer { samplingRetouch = false }
            let outcome = try await lab.sampleRetouchBatch(targets: targets, radius: radius, softness: softness,
                                                          originalPixels: pixels, matchLighting: matchLighting,
                                                          earlier: previousTargets)
            try Task.checkCancellation()
            guard retouchIntent == intent else { return }
            guard !outcome.spots.isEmpty else { throw RetouchFailure.noSample }
            commitRetouches(outcome.spots)
            retouchNotice = outcome.notice
        }
    }

    func retouch(_ spot: RetouchSpot) {
        retouchNotice = nil
        commitRetouches([spot])
    }

    /// One edit/refresh and one Undo entry per brush release.
    func commitRetouches(_ spots: [RetouchSpot]) {
        guard !spots.isEmpty else { return }
        guard spots.count <= RetouchStroke.maximum,
              recipe.retouches.count + spots.count <= RetouchSpot.limit else {
            issue = RetouchFailure.limit.localizedDescription
            return
        }
        let identities = Set(spots.map(\.id))
        guard identities.count == spots.count,
              recipe.retouches.allSatisfy({ !identities.contains($0.id) }) else { return }
        endGesture()
        change { $0.retouches.append(contentsOf: spots) }
    }

    /// Individual adjustment preserves the donor and stable identity. Call
    /// on slider release, not every finger move, to avoid full-frame work.
    func adjustRetouch(id: UUID, radius: Double, softness: Double) {
        guard let index = recipe.retouches.firstIndex(where: { $0.id == id }) else { return }
        let old = recipe.retouches[index]
        guard let edited = old.adjusting(radius: radius, softness: softness), edited != old else { return }
        if old.automatic && radius != old.radius {
            guard operation == nil, !rendering, !previewFailed else { return }
            // Changing the size changes the verified donor disk and the
            // surrounding light estimate. Re-sample; refusal keeps old spot.
            let intent = retouchIntent
            let pixels = uprightPixels
            let others = recipe.retouches.filter { $0.id != id }.map(RetouchTarget.init)
            samplingRetouch = true
            run("Resampling adjusted spot") { [self] in
                defer { samplingRetouch = false }
                let candidate = try await lab.sampleRetouch(target: old.target, radius: radius, softness: softness,
                                                             originalPixels: pixels, matchLighting: old.matchesLighting,
                                                             avoiding: others)
                try Task.checkCancellation()
                guard retouchIntent == intent,
                      let current = recipe.retouches.firstIndex(where: { $0.id == id }),
                      recipe.retouches[current] == old else { return }
                guard let candidate, let replacement = old.replacingSample(candidate) else { throw RetouchFailure.noSample }
                endGesture()
                change { $0.retouches[current] = replacement }
            }
        } else {
            endGesture()
            change { $0.retouches[index] = edited }
        }
    }

    func removeRetouch(id: UUID) {
        guard recipe.retouches.contains(where: { $0.id == id }) else { return }
        endGesture()
        change { $0.retouches.removeAll { $0.id == id } }
    }

    /// Comparison retains crop, quarter turns, look, backdrop and cutout.
    /// No viewport action is stored in the recipe or writes to export.
    func setRetouchComparison(_ enabled: Bool) {
        compareTask?.cancel()
        compareTask = nil
        retouchBefore = nil
        guard enabled, original != nil, !rendering, !previewFailed else { return }
        let current = recipe
        if current.retouches.isEmpty {
            retouchBefore = preview
            return
        }
        var baseline = current
        baseline.retouches = []
        compareTask = Task {
            do {
                let image = try await lab.display(baseline)
                try Task.checkCancellation()
                guard recipe == current else { return }
                retouchBefore = image
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    func finishReveal(_ id: UUID) {
        if maskReveal?.id == id { maskReveal = nil }
    }

    func clearMask() {
        maskIntent = UUID()
        subjectPicking = nil
        change {
            $0.strokes = []
            $0.subjects = nil
            $0.background = nil
            $0.edit.backdrop = .clear
            $0.edit.edge = 0
            $0.edit.outline = 0
        }
    }

    func invalidateMarkupGesture() { markupRevision = UUID() }

    func setMaskEditing(_ enabled: Bool) {
        guard enabled != maskEditing else { return }
        invalidateMarkupGesture()
        maskEditing = enabled
        if original != nil { refresh() }
    }

    /// The accepted raster may lag only by an ordered suffix of marks.
    /// Matching dimensions alone are never evidence of a compatible base.
    var unpaintedMarkup:[MarkupStroke]? {
        guard let accepted=acceptedDisplay,accepted.source==exportSource,
              accepted.snapshot==accepted.base,!maskEditing,!pickingSubjects,!previewFailed else { return nil }
        var comparable=recipe
        comparable.markup=accepted.base.markup
        return MarkupDocument.unpaintedSuffix(rendered:accepted.base.markup,current:recipe.markup,
                                               compatibleBase:comparable==accepted.base)
    }

    /// The gesture captures the exact source and recipe at touch-down.
    /// Append-only rendering can finish under a finger without invalidating
    /// it; crop, source, tool, Undo or other recipe changes still invalidate.
    func markupAnchor() -> StudioMarkupAnchor? {
        guard let original, let preview, !maskEditing, !pickingSubjects,
              operation == nil, unpaintedMarkup != nil,
              let crop = recipe.edit.cropRect(width: original.width, height: original.height),
              crop.width == preview.width, crop.height == preview.height else { return nil }
        return StudioMarkupAnchor(source: exportSource, revision: markupRevision, recipe: recipe)
    }

    @discardableResult
    func commitMarkup(_ stroke: MarkupStroke, anchor: StudioMarkupAnchor) -> Bool {
        guard markupAnchor() == anchor, recipe.markup.count < MarkupDocument.maximumStrokes else { return false }
        endGesture()
        change { $0.markup.append(stroke) }
        return true
    }

    private func refresh(reveal: Bool = false) {
        let previous = !rendering && !previewFailed ? preview : nil
        renderTask?.cancel()
        setRetouchComparison(false)
        invalidateReveal()
        let epoch = revealGate.token
        let source=exportSource,base=recipe
        var snapshot = maskEditing && !pickingSubjects ? base.maskEditingPreview() : base
        if pickingSubjects {
            snapshot.subjects = nil
            snapshot.strokes = []
            snapshot.markup = []
        }
        // Never use an image keyed only by tool, dimensions or source URL.
        // A no-op switch avoids another decode/render; toggling between raw
        // mask and composed pixels reuses the bounded opposite frame.
        if alternateDisplay?.source != source || alternateDisplay?.base != base {alternateDisplay=nil}
        if !reveal, !previewFailed {
            if let current=acceptedDisplay,current.source==source,current.base==base,current.snapshot==snapshot {
                renderTask=nil;rendering=false
                return
            }
            if let alternate=alternateDisplay,alternate.snapshot==snapshot {
                let current=acceptedDisplay
                acceptedDisplay=alternate
                alternateDisplay=current?.source==source && current?.base==base ? current : nil
                preview=alternate.image
                renderTask=nil;rendering=false
                return
            }
        }
        rendering = true
#if DEBUG
        let markupBarrier=debugNextMarkupRenderBarrier
        debugNextMarkupRenderBarrier=nil
#endif
        renderTask = Task {
            do {
#if DEBUG
                if let markupBarrier {
                    for await _ in markupBarrier { break }
                    try Task.checkCancellation()
                }
                // Native UI witness: hold only the ordinary preview task,
                // not the independent full-quality export actor.
                if ProcessInfo.processInfo.arguments.contains("--angel-export-stability-ui-test") {
                    try await Task.sleep(for:.seconds(8))
                }
#endif
                let image: CGImage
                var frame: MaskRevealFrame? = nil
                if reveal && revealEnabled {
                    let rendered = try await lab.displayReveal(snapshot)
                    image = rendered.0
                    frame = rendered.1
                } else {
                    image = try await lab.display(snapshot)
                }
                try Task.checkCancellation()
                guard exportSource==source,recipe==base else{throw CancellationError()}
                if let previous, previous.width == image.width, previous.height == image.height {
                    frame?.previous = previous
                }
                if let current=acceptedDisplay,current.source==source,current.base==base,current.snapshot != snapshot {
                    alternateDisplay=current
                } else {alternateDisplay=nil}
                acceptedDisplay=DisplayFrame(source:source,base:base,snapshot:snapshot,image:image)
                preview = image
                maskReveal = revealGate.admits(epoch) ? frame : nil
                previewFailed = false
                rendering = false
            } catch {
                if !Task.isCancelled,exportSource==source,recipe==base {
                    rendering = false
                    previewFailed = true
                    issue = error.localizedDescription
                }
            }
        }
    }

    /// The shortcut is the current edit, not an unlabeled export history.
    /// Keep a cached file for exact redo, but never offer it for another
    /// source or recipe (including edits made while encoding).
    private func synchronizeReadyExport() {
        let current: StudioResult?
        if let prior = cached, prior.source == exportSource, prior.recipe == recipe,
           FileManager.default.fileExists(atPath: prior.file.url.path) {
            current = prior.file
        } else {
            current = nil
        }
        if readyExport?.url != current?.url { readyExport = current }
    }

    func presentExport() {
        guard !pickingSubjects, !previewFailed, busy == nil else { return }
        synchronizeReadyExport()
        result = readyExport
    }

    /// The full-quality export snapshots the recipe independently from
    /// transient preview renders. The one explicit tap both prepares and
    /// presents those exact bytes; a moved-on intent cannot open a sheet.
    func export() {
        guard original != nil, !pickingSubjects, !previewFailed, busy == nil else { return }
        endGesture()
        synchronizeReadyExport()
        if readyExport != nil {
            presentExport()
            return
        }
        let source = exportSource
        let revision = exportRevision
        let snapshot = recipe
        run("Preparing PNG") { [self] in
            let file = try await lab.export(snapshot)
            do { try Task.checkCancellation() }
            catch {
                try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
                throw error
            }
            guard source == exportSource, revision == exportRevision, snapshot == recipe,
                  !pickingSubjects else {
                // Never publish an obsolete export, including A→B→A while
                // the worker was suspended. Preserve the prior exact cache.
                try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
                synchronizeReadyExport()
                return
            }
            cached = (source, snapshot, file)
            readyExport = file
            result = file
        }
    }
}
