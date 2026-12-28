import SwiftUI
import CoreImage
import EditingCore
import PhotosUI

struct StudioRequest: Identifiable {
    let id = UUID()
    var assetURL: URL?
    var frameTime: Double?
}

@MainActor
final class StudioSession: ObservableObject {
    private let lab = StudioLab()
    @Published private(set) var original: CGImage?
    @Published private(set) var preview: CGImage?
    @Published private(set) var thumbnails: [PhotoLook:CGImage] = [:]
    @Published private(set) var recipe = StudioRecipe()
    @Published private(set) var busy: String?
    @Published private(set) var pickingMore = false
    @Published private(set) var rendering = false
    @Published private(set) var previewFailed = false
    @Published var issue: String?
    @Published var result: StudioResult?
    @Published private(set) var readyExport: StudioResult?
    private var maskIntent = UUID()
    private var operation: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    private var back: [StudioRecipe] = []
    private var forward: [StudioRecipe] = []
    private var gestureStart: StudioRecipe?
    private var cached: (StudioRecipe, StudioResult)?

    var canUndo: Bool { !back.isEmpty }
    var canRedo: Bool { !forward.isEmpty }
    var changed: Bool { recipe != StudioRecipe() }
    var edit: PhotoEdit { recipe.edit }

    func cancelOperation() {
        operation?.cancel()
    }

    func close() {
        cancelOperation()
        renderTask?.cancel()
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
                try await load(file.url, owner: file)
            } else {
                try await load(url, owner: nil)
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
        guard recipe.hasMask else { return }
        let intent = maskIntent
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
            guard maskIntent == intent, recipe.hasMask else { return }
            change { $0.background = next }
        }
    }

    private func load(_ url: URL, owner: PickerOwnedFile?) async throws {
        let image = try await lab.open(url: url, owner: owner)
        let swatches = try? await lab.thumbnails()
        try Task.checkCancellation()
        original = image
        preview = image
        thumbnails = swatches ?? [:]
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--angel-photo-demo") {
            guard thumbnails.count == PhotoLook.allCases.count else { throw StudioIssue.input }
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

    /// The selection is only committed once Vision returns a valid mask.
    /// A tap on empty space leaves the previous edit and undo stack intact.
    func select(_ point: CGPoint?) {
        let existing = pickingMore ? recipe.subjects ?? [] : []
        let next = point.map { existing + [$0] } ?? []
        let intent = maskIntent
        run("Finding subjects on device") { [self] in
            _ = try await lab.select(next)
            try Task.checkCancellation()
            guard maskIntent == intent else { return }
            pickingMore = false
            if recipe.subjects == next { refresh() }
            else { change { $0.subjects = next } }
        }
    }

    func showAllForPicking(_ show: Bool) {
        if pickingMore != show { maskIntent = UUID() }
        pickingMore = show
        refresh()
    }

    func change(_ update: (inout StudioRecipe) -> Void) {
        var next = recipe
        update(&next)
        next.edit = next.edit.normalized
        guard next != recipe else { return }
        if next.subjects != recipe.subjects || next.strokes != recipe.strokes ||
            next.background != recipe.background || next.edit.backdrop != recipe.edit.backdrop ||
            next.edit.edge != recipe.edit.edge || next.edit.outline != recipe.edit.outline {
            maskIntent = UUID()
        }
        if gestureStart == nil {
            back.append(recipe)
            if back.count > 40 { back.removeFirst() }
        }
        forward.removeAll()
        recipe = next
        refresh()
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
        maskIntent = UUID()
        pickingMore = false
        if redo {
            guard let next = forward.popLast() else { return }
            back.append(recipe)
            recipe = next
        } else {
            guard let previous = back.popLast() else { return }
            forward.append(recipe)
            recipe = previous
        }
        refresh()
    }

    func draw(_ stroke: MaskStroke) {
        guard recipe.strokes.count < 200 else { issue = StudioIssue.strokeLimit.localizedDescription; return }
        change { $0.strokes.append(stroke) }
    }

    func clearMask() {
        maskIntent = UUID()
        pickingMore = false
        change {
            $0.strokes = []
            $0.subjects = nil
            $0.background = nil
            $0.edit.backdrop = .clear
            $0.edit.edge = 0
            $0.edit.outline = 0
        }
    }

    private func refresh() {
        renderTask?.cancel()
        var snapshot = recipe
        if pickingMore {
            snapshot.subjects = nil
            snapshot.strokes = []
        }
        rendering = true
        renderTask = Task {
            do {
                let image = try await lab.display(snapshot)
                try Task.checkCancellation()
                preview = image
                previewFailed = false
                rendering = false
            } catch {
                if !Task.isCancelled {
                    rendering = false
                    previewFailed = true
                    issue = error.localizedDescription
                }
            }
        }
    }

    func presentExport() {
        if let file = readyExport, FileManager.default.fileExists(atPath: file.url.path) { result = file }
    }

    func export() {
        if let (prior, file) = cached, prior == recipe, FileManager.default.fileExists(atPath: file.url.path) {
            readyExport = file
            presentExport()
            return
        }
        let snapshot = recipe
        run("Preparing PNG") { [self] in
            let file = try await lab.export(snapshot)
            do { try Task.checkCancellation() }
            catch {
                try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
                throw error
            }
            cached = (snapshot, file)
            readyExport = file
        }
    }
}
