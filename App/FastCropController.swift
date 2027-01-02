import SwiftUI
import PhotosUI
@preconcurrency import Photos
import UIKit
import EditingCore

/// App-owned rather than sheet-owned. Dismissing the picker or going into
/// another editor does not cancel the single bounded local worker.
@MainActor
final class FastCropController: ObservableObject {
    @Published private(set) var batch: FastCropBatch?
    @Published private(set) var files: [UUID:URL]=[:]
    @Published private(set) var running=false
    @Published private(set) var saving=false
    @Published private(set) var excludedCopyIDs:Set<UUID>=[]
    @Published var issue:String?
    private let store:FastCropStore
    init() {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--angel-fast-crop-review-ui-test") ||
            ProcessInfo.processInfo.arguments.contains("--angel-picker-ui-test") {
            // Disposable fixture has its own queue, never read or replace a
            // real batch even if this launch argument is used on a device.
            let root=FileManager.default.temporaryDirectory.appendingPathComponent("crop-review-"+UUID().uuidString,isDirectory:true)
            store=FastCropStore(root:root)
            return
        }
#endif
        store=FastCropStore()
    }
    private var operation:Task<Void,Never>?
    private enum Input { case picker(PhotosPickerItem), recent(String) }
    private var pending:[UUID:Input]=[:]
    // Current session only. A durable manifest deliberately contains no
    // Photos identity after an app relaunch. Copy save remains available.
    private var originalRefs:[UUID:String]=[:]
    private var loaded=false
    private var background:UIBackgroundTaskIdentifier = .invalid
    private var resumeAfterForeground=false

    func restore() async {
        guard !loaded else { return }
        loaded=true
        do {
            batch=try await store.restore()
            files=try await store.publicFiles()
        } catch { issue=error.localizedDescription }
    }

    private func beginGracePeriod() {
        guard background == .invalid else { return }
        background=UIApplication.shared.beginBackgroundTask(withName:"Angel Fast Crop") { [weak self] in
            Task { @MainActor in
                self?.pause(userInitiated:false)
                self?.endGracePeriod()
            }
        }
    }

    private func endGracePeriod() {
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }

    @discardableResult
    func start(_ selection:[PhotosPickerItem]) -> Bool {
        startInputs(selection.map { .picker($0) })
    }

    @discardableResult
    func startRecent(_ ids:[String]) -> Bool {
        guard !ids.isEmpty,ids.count<=RecentScreenshotSelection.capacity,
              Set(ids).count==ids.count else { return false }
        return startInputs(ids.map { .recent($0) })
    }

    private func startInputs(_ selection:[Input]) -> Bool {
        guard !selection.isEmpty,selection.count<=FastCropBatch.maximumItems,
              batch==nil,operation==nil,!saving else { return false }
        issue=nil;running=true;resumeAfterForeground=false;excludedCopyIDs=[]
        beginGracePeriod()
        operation=Task { [self] in
            defer { running=false;operation=nil;endGracePeriod();resumeIfForeground() }
            do {
                let initial=try await store.create(count:selection.count)
                batch=initial
                pending=Dictionary(uniqueKeysWithValues:zip(initial.items.map(\.id),selection))
                originalRefs=[:]
                for (entry,choice) in zip(initial.items,selection) {
                    switch choice {
                    case .picker(let item):
                        if let id=item.itemIdentifier,!id.isEmpty { originalRefs[entry.id]=id }
                    case .recent(let id): originalRefs[entry.id]=id
                    }
                }
                try await work()
            } catch is CancellationError {} catch { issue=error.localizedDescription }
        }
        return true
    }

    var canReselectMissing: Bool {
        guard operation == nil, !running, !saving, pending.isEmpty, let batch else { return false }
        return batch.awaitingIDs.isEmpty && batch.stagedIDs.isEmpty && !batch.reselectableIDs.isEmpty &&
            !batch.items.contains { $0.phase == .saving }
    }

    /// The user explicitly chooses new inputs for empty failed slots. Old
    /// Photos provider identity cannot be recovered, and prior results stay.
    @discardableResult
    func reselectMissing(_ selection: [PhotosPickerItem], expected: FastCropBatch) -> Bool {
        guard canReselectMissing, batch == expected, !selection.isEmpty,
              selection.count <= expected.reselectableIDs.count else { return false }
        issue=nil;running=true;resumeAfterForeground=false
        beginGracePeriod()
        operation=Task { [self] in
            defer { running=false;operation=nil;endGracePeriod();resumeIfForeground() }
            do {
                let (revised,ids)=try await store.replaceMissing(count:selection.count,expected:expected)
                batch=revised
                pending=Dictionary(uniqueKeysWithValues:zip(ids,selection.map { Input.picker($0) }))
                for id in expected.reselectableIDs { originalRefs.removeValue(forKey:id) }
                for (id,item) in zip(ids,selection) {
                    if let original=item.itemIdentifier,!original.isEmpty { originalRefs[id]=original }
                }
                try await work()
            } catch is CancellationError {} catch { issue=error.localizedDescription }
        }
        return true
    }

    /// The unprocessed provider handles remain in memory during an in-app
    /// pause. Restart after a process kill resumes already-staged local files.
    func resume() {
        guard operation==nil,!saving,let batch,
              !batch.stagedIDs.isEmpty || !pending.isEmpty else { return }
        running=true;issue=nil;resumeAfterForeground=false
        beginGracePeriod()
        operation=Task { [self] in
            defer { running=false;operation=nil;endGracePeriod();resumeIfForeground() }
            do { try await work() }
            catch is CancellationError {} catch { issue=error.localizedDescription }
        }
    }

    private func work() async throws {
        if let sourceIDs=batch?.awaitingIDs {
            // Stage all provider deliveries into the durable local queue
            // before decoding; never hold fifty live raster buffers.
            for id in sourceIDs {
                try Task.checkCancellation()
                guard let provider=pending[id] else { continue }
                do {
                    let file:PickerOwnedFile
                    switch provider {
                    case .picker(let item):
                        guard let photo=try await item.loadTransferable(type:PickedPhoto.self) else {
                            throw FastCropStore.Issue.missing
                        }
                        file=photo.file
                    case .recent(let selectedID):
                        file=try await RecentScreenshotReader.localFile(selectedID)
                    }
                    try Task.checkCancellation()
                    batch=try await store.stage(id,source:file.url)
                    pending.removeValue(forKey:id)
                } catch is CancellationError { throw CancellationError() } catch {
                    try Task.checkCancellation()
                    batch=try await store.fail(id)
                    pending.removeValue(forKey:id)
                }
            }
        }
        for id in batch?.stagedIDs ?? [] {
            try Task.checkCancellation()
            do { batch=try await store.process(id) }
            catch is CancellationError { throw CancellationError() } catch {
                try Task.checkCancellation()
                batch=try await store.fail(id)
            }
            files=try await store.publicFiles()
        }
    }

    func pause(userInitiated:Bool=true) {
        resumeAfterForeground = !userInitiated && running && !saving
        operation?.cancel()
    }

    func resumeIfForeground() {
        guard resumeAfterForeground,operation==nil,
              UIApplication.shared.applicationState == .active else { return }
        resumeAfterForeground=false
        resume()
    }

    /// Save only verified new PNGs. One authorized Photos transaction; no
    /// change requests for original asset IDs exist in this default mode.
    var selectedCopyIDs:[UUID] { (batch?.readyIDs ?? []).filter { !excludedCopyIDs.contains($0) } }

    func setCopyIncluded(_ included:Bool,id:UUID,expected:FastCropBatch) {
        guard canReview,batch==expected,expected.readyIDs.contains(id) else { return }
        if included { excludedCopyIDs.remove(id) } else { excludedCopyIDs.insert(id) }
    }

    func includeAllCopies(expected:FastCropBatch) {
        guard canReview,batch==expected else { return }
        excludedCopyIDs=[]
    }

    func saveCopies(confirmed:[UUID],expected:FastCropBatch) {
        guard canReview,batch==expected,selectedCopyIDs==confirmed,
              let admission=FastCropCopyAdmission(expected:expected,ids:confirmed) else { return }
        saving=true;issue=nil
        beginGracePeriod()
        operation=Task { [self] in
            defer { saving=false;operation=nil;endGracePeriod() }
            do {
                var permission=PHPhotoLibrary.authorizationStatus(for:.addOnly)
                if permission == .notDetermined { permission=await PHPhotoLibrary.requestAuthorization(for:.addOnly) }
                try Task.checkCancellation()
                guard permission == .authorized || permission == .limited else {
                    throw FastCropStore.Issue.unsupported
                }
                guard batch==admission.expected,selectedCopyIDs==admission.ids else { throw FastCropStore.Issue.invalid }
                let (marked,ids,urls)=try await store.prepareSave(admission)
                batch=marked
                // No Photos change block has been called yet. Cancellation
                // here is a known no-write, so release exactly this admission.
                do { try Task.checkCancellation() }
                catch {
                    batch=try await store.finishSave(ids,success:false)
                    throw error
                }
                // After admission, completion of the Photos transaction must
                // be journaled even if the app receives cancellation.
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        for url in urls { PHAssetCreationRequest.forAsset().addResource(with:.photo,fileURL:url,options:nil) }
                    }
                } catch {
                    // Only a known failed transaction returns to ready. If
                    // expiration interrupts the completion, the journal remains
                    // uncertain and the app never automatically duplicates it.
                    if !Task.isCancelled {
                        batch=try await store.finishSave(ids,success:false)
                    }
                    throw error
                }
                // A journal error after a successful Photos write cannot be
                // treated as a failed Photos transaction.
                batch=try await store.finishSave(ids,success:true)
                files=try await store.publicFiles()
            } catch is CancellationError {} catch { issue=error.localizedDescription }
        }
    }

    var eligibleOriginalIDs:[UUID] {
        var seen=Set<String>(),ids:[UUID]=[]
        for id in batch?.readyIDs ?? [] {
            guard ids.count<FastCropOriginalGuard.maximumEdits else { break }
            if let original=originalRefs[id],seen.insert(original).inserted { ids.append(id) }
        }
        return ids
    }

    /// Requires the panel's explicit per-transaction confirmation. A preference
    /// merely changes which action is offered; it never starts a Photos write.
    func editOriginals(confirmed:[UUID]) {
        guard operation==nil,!running,!saving,!confirmed.isEmpty,confirmed==eligibleOriginalIDs else { return }
        let map=Dictionary(uniqueKeysWithValues:confirmed.compactMap { id in originalRefs[id].map{ (id,$0) } })
        guard map.count==confirmed.count else { return }
        saving=true;issue=nil
        beginGracePeriod()
        operation=Task { [self] in
            defer { saving=false;operation=nil;endGracePeriod() }
            do {
                let (marked,inputs)=try await store.prepareOriginalEdit(map)
                batch=marked
                let prepared:[FastCropPhotosEditor.Prepared]
                do {
                    prepared=try await FastCropPhotosEditor.prepare(inputs)
                    try FastCropPhotosEditor.validateCurrent(prepared)
                    try Task.checkCancellation()
                } catch {
                    // No PhotoKit change block was called: safe to retry.
                    batch=try await store.finishSave(confirmed,success:false)
                    throw error
                }
                do { try await FastCropPhotosEditor.commit(prepared) }
                catch {
                    if !Task.isCancelled { batch=try await store.finishSave(confirmed,success:false) }
                    throw error
                }
                // If the process is lost after the commit, .saving is recovered
                // as saveUnknown. We never repeat a possible edit automatically.
                batch=try await store.finishSave(confirmed,success:true)
                files=try await store.publicFiles()
            } catch is CancellationError {} catch { issue=error.localizedDescription }
        }
    }

    func clear() {
        guard operation==nil,!saving,batch != nil else { return }
        operation=Task { [self] in
            defer { operation=nil }
            do {
                try await store.clear()
                batch=nil;files=[:];pending=[:];originalRefs=[:];excludedCopyIDs=[];issue=nil
            } catch { issue=error.localizedDescription }
        }
    }

#if DEBUG
    func debugInstallReviewFixture() async throws {
        guard ProcessInfo.processInfo.arguments.contains("--angel-fast-crop-review-ui-test") else { throw FastCropStore.Issue.invalid }
        batch=try await store.debugReviewFixture()
        files=try await store.publicFiles()
        loaded=true
    }
#endif

    var canReview:Bool { operation==nil && !running && !saving && batch != nil }

    func review(_ id:UUID,expected:FastCropBatch) async throws->FastCropReviewFrame {
        guard canReview,batch==expected else { throw FastCropStore.Issue.invalid }
        let frame=try await store.review(id,expected:expected)
        try Task.checkCancellation()
        guard canReview,batch==expected,frame.id==id else { throw FastCropStore.Issue.invalid }
        return frame
    }

    func openSource(_ id:UUID,handler:@escaping (URL)->Void) {
        Task { [self] in
            do { if let url=try await store.sourceFile(id) { handler(url) } }
            catch { issue=error.localizedDescription }
        }
    }
}

struct FastCropPanel: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var queue:FastCropController
    @State private var selected:[PhotosPickerItem]=[]
    @State private var replacement:[PhotosPickerItem]=[]
    @State private var screenshotsOnly=true
    @State private var recentCandidates:[RecentScreenshotCandidate]=[]
    @State private var recentSelection=RecentScreenshotSelection([])
    @State private var recentLoading=false
    @State private var recentMessage:String?
    @State private var recentEpoch=UUID()
    @State private var recentTask:Task<Void,Never>?

    @State private var reviewRequest:FastCropReviewRequest?
    @State private var confirmClear=false
    @State private var confirmEdit=false
    @State private var confirmedEditIDs:[UUID]=[]
    @AppStorage(FastCropOutputMode.storageKey) private var preferredOutput=FastCropOutputMode.copies.rawValue
    let allowsNewWork:Bool
    let editSource:(URL)->Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if let batch=queue.batch {
                        Text("Fast crop queue").font(.title2.bold())
                        ProgressView(value:Double(batch.resolvedCount),total:Double(batch.items.count)) {
                            Text("\(batch.resolvedCount) / \(batch.items.count) resolved").font(.caption.monospacedDigit())
                        }
                        Text("\(batch.scannedCount) / \(batch.items.count) checked")
                            .font(.subheadline.monospacedDigit())
                        Text("\(batch.readyIDs.count) ready to save · \(batch.failedCount) not verified")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if batch.noBorderCount > 0 {
                            Text("\(batch.noBorderCount) photos need no border crop")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("fastcrop.noBorders")
                        }
                        Text("Safe borders only. Uncertain images are left unchanged.")
                            .font(.caption).foregroundStyle(.secondary)
                        if queue.canReview,let first=batch.reviewableIDs.first {
                            Button {
                                reviewRequest=FastCropReviewRequest(batch:batch,start:first)
                            } label: {
                                Label("Review \(batch.reviewableIDs.count) photos",systemImage:"eye")
                                    .frame(maxWidth:.infinity,minHeight:44)
                            }.buttonStyle(.bordered).accessibilityIdentifier("fastcrop.review.all")
                        }
                        HStack(spacing:8) {
                            if queue.running {
                                Button("Pause",systemImage:"pause.fill") { queue.pause() }.buttonStyle(.bordered)
                            } else if !batch.stagedIDs.isEmpty || !batch.awaitingIDs.isEmpty {
                                Button("Resume",systemImage:"play.fill") { queue.resume() }.buttonStyle(.bordered).disabled(!allowsNewWork)
                            }
                            Spacer(minLength:0)
                        }
                        if !batch.readyIDs.isEmpty {
                            if FastCropOutputMode.read(preferredOutput) == .reversibleEdit && !queue.eligibleOriginalIDs.isEmpty {
                                Button("Edit \(queue.eligibleOriginalIDs.count) originals",systemImage:"photo.badge.checkmark") {
                                    confirmedEditIDs=queue.eligibleOriginalIDs;confirmEdit=true
                                }.buttonStyle(.borderedProminent).disabled(queue.running || queue.saving || !allowsNewWork)
                                copySaveButton(batch:batch).buttonStyle(.bordered)
                            } else {
                                copySaveButton(batch:batch).buttonStyle(.borderedProminent)
                            }
                        }
                        if queue.selectedCopyIDs.count<batch.readyIDs.count {
                            HStack {
                                Text("\(batch.readyIDs.count-queue.selectedCopyIDs.count) excluded from copy save")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer(minLength:0)
                                Button("Include all copies") { queue.includeAllCopies(expected:batch) }
                                    .frame(minHeight:44).disabled(!queue.canReview)
                            }
                            Text("Copy selection lasts during this session. Original edits are a separate action.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !batch.readyIDs.isEmpty,FastCropOutputMode.read(preferredOutput) == .copies,
                           !queue.eligibleOriginalIDs.isEmpty {
                            Button("Edit originals in Photos instead",systemImage:"photo.badge.checkmark") {
                                confirmedEditIDs=queue.eligibleOriginalIDs;confirmEdit=true
                            }.buttonStyle(.bordered).disabled(queue.running || queue.saving || !allowsNewWork)
                        }
                        if !batch.readyIDs.isEmpty {
                            Text("Reversible edits require exact current-session screenshot identity and Photos access; JPEG render keeps an original for Revert. A changed or unavailable source is refused.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if batch.items.contains(where:{$0.phase == .saveUnknown || $0.phase == .saving}) && !queue.saving {
                            Text("A previous Photos save was interrupted. Check Photos before repeating it; the app will not duplicate those outputs automatically.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if batch.items.contains(where:{$0.phase == .failed}) {
                            Text("Unverified images were not counted as checked. Local source copies can be edited manually.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !batch.reselectableIDs.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("\(batch.reselectableIDs.count) missing photos can be replaced")
                                    .font(.subheadline.weight(.semibold))
                                Text("Choose the missing images again, or choose different ones. Checked results and prior saves stay in this queue.")
                                    .font(.caption).foregroundStyle(.secondary)
                                PhotosPicker(selection:$replacement,maxSelectionCount:batch.reselectableIDs.count,
                                             selectionBehavior:.ordered,matching:.images,preferredItemEncoding:.current) {
                                    Label(replacement.isEmpty ? "Choose missing photos again" : "\(replacement.count) selected",systemImage:"photo.on.rectangle.angled")
                                        .frame(minHeight:44)
                                }.buttonStyle(.bordered).disabled(!queue.canReselectMissing || !allowsNewWork)
                                if !replacement.isEmpty {
                                    Button {
                                        let choices=replacement
                                        if queue.reselectMissing(choices,expected:batch) { replacement=[] }
                                    } label: {
                                        Label("Check selected replacements",systemImage:"sparkles").frame(minHeight:44)
                                    }.buttonStyle(.borderedProminent)
                                        .disabled(!queue.canReselectMissing || !allowsNewWork || replacement.count>batch.reselectableIDs.count)
                                }
                            }.padding(10).background(palette.raised,in:RoundedRectangle(cornerRadius:12))
                        }
                        ForEach(Array(batch.items.enumerated()),id:\.element.id) { index,item in
                            row(index:index,item:item)
                        }
                        Button(role:.destructive) { confirmClear=true } label: {
                            Label("Clear local batch",systemImage:"trash")
                        }.frame(minHeight:44).disabled(queue.running || queue.saving || !allowsNewWork)
                            .confirmationDialog("Clear this local queue and unsaved cropped files?",isPresented:$confirmClear,titleVisibility:.visible) {
                                Button("Clear local batch",role:.destructive) { queue.clear() }
                                Button("Cancel",role:.cancel){}
                            } message: { Text("Photos originals and previously saved copies will not be deleted.") }
                    } else if queue.running {
                        ProgressView("Preparing crop queue")
                            .frame(maxWidth:.infinity,minHeight:70)
                            .accessibilityIdentifier("fastcrop.preparing")
                    } else {
                        Label("Fast Crop Screenshot Borders",systemImage:"crop").font(.title2.bold())
                        Text("Choose up to 50 images. Angel Touch checks their real pixels and prepares only reliable border crops.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Picker("Photo filter",selection:$screenshotsOnly) {
                            Text("Screenshots").tag(true)
                            Text("All images").tag(false)
                        }.pickerStyle(.segmented)
                            .onChange(of:screenshotsOnly) { _,_ in selected=[] }
                        PhotosPicker(selection:$selected,maxSelectionCount:FastCropBatch.maximumItems,
                                     selectionBehavior:.ordered,matching:screenshotsOnly ? .screenshots : .images,preferredItemEncoding:.current) {
                            Label(selected.isEmpty ? "Choose photos" : "\(selected.count) selected",systemImage:"photo.on.rectangle.angled")
                                .font(.headline).frame(maxWidth:.infinity,minHeight:50)
                        }.buttonStyle(.bordered)
                        Button {
                            let items=selected
                            if queue.start(items) { selected=[] }
                        } label: {
                            Label("Check \(selected.count) photos",systemImage:"sparkles")
                                .font(.headline).frame(maxWidth:.infinity,minHeight:50)
                        }.buttonStyle(.borderedProminent).disabled(selected.isEmpty || queue.running || !allowsNewWork)
                            .accessibilityIdentifier("fastcrop.start")
                        Divider()
                        recentSection
                        Text("Your original photos stay untouched. Review the results and save new copies when ready.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let issue=queue.issue {
                        Text(issue).font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(16).frame(maxWidth:580).frame(maxWidth:.infinity)
            }.background(palette.ground.ignoresSafeArea())
                .navigationTitle("Fast crop").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) {
                    Button(queue.running || queue.saving ? "Continue in background" : "Done") { dismiss() }
                        .accessibilityIdentifier("fastcrop.close")
                } }
        }
        .fullScreenCover(item:$reviewRequest) { request in
            FastCropReviewPanel(queue:queue,request:request,close:{
                guard reviewRequest?.id == request.id else { return }
                reviewRequest=nil
            })
        }
        .confirmationDialog("Edit selected originals in Photos?",isPresented:$confirmEdit,titleVisibility:.visible) {
            Button("Edit \(confirmedEditIDs.count) screenshots") { queue.editOriginals(confirmed:confirmedEditIDs) }
            Button("Cancel",role:.cancel){}
        } message: {
            Text("Photos stores a rendered JPEG and preserves the original for Revert. No original is deleted. Every selected screenshot must still match its verified source.")
        }
        .preferredColorScheme(.dark)
        .onChange(of: queue.batch?.id) { _,_ in replacement=[] }
        .onDisappear {
            // A full-screen review temporarily hides this queue; it is not
            // a dismissal of the source-selection workspace.
            if reviewRequest != nil { return }
            recentEpoch=UUID()
            recentTask?.cancel();recentTask=nil
            recentLoading=false;recentCandidates=[]
            recentSelection=RecentScreenshotSelection([])
        }
    }

    private var recentSection:some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Label("Recent screenshots",systemImage:"clock").font(.headline)
                Spacer(minLength:0)
                if recentLoading { ProgressView().controlSize(.small) }
                Button(recentCandidates.isEmpty ? "Show" : "Refresh") { requestRecent() }
                    .buttonStyle(.bordered).disabled(recentLoading)
            }
            Text("Optional. Only looks at up to six allowed screenshots after you tap Show; the normal picker needs no library access.")
                .font(.caption).foregroundStyle(.secondary)
            if let recentMessage { Text(recentMessage).font(.caption).foregroundStyle(.secondary) }
            if !recentCandidates.isEmpty {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:8) {
                        ForEach(Array(recentCandidates.enumerated()),id:\.element.id) { index,candidate in
                            Button {
                                recentSelection.toggle(candidate.id)
                            } label: {
                                VStack(spacing:4) {
                                    ZStack(alignment:.topTrailing) {
                                        Group {
                                            if let bytes=candidate.preview,let photo=UIImage(data:bytes) {
                                                Image(uiImage:photo).resizable().scaledToFit()
                                            } else {
                                                Image(systemName:"photo").font(.title2).foregroundStyle(.secondary)
                                            }
                                        }.frame(width:80,height:80).background(palette.ground,in:RoundedRectangle(cornerRadius:8))
                                        Image(systemName:recentSelection.contains(candidate.id) ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(palette.mint).background(.black.opacity(0.5),in:Circle()).padding(4)
                                    }
                                    Text(index==0 ? "Latest" : "Previous \(index)").font(.caption2)
                                }.padding(4)
                            }.buttonStyle(.plain)
                                .accessibilityLabel(index==0 ? "Latest screenshot" : "Previous screenshot \(index)")
                                .accessibilityAddTraits(recentSelection.contains(candidate.id) ? .isSelected : [])
                        }
                    }
                }
                HStack(spacing:6) {
                    Button("Latest only") { recentSelection.selectLatest() }.buttonStyle(.bordered)
                    Button("Include all \(recentCandidates.count)") { recentSelection.includeAll() }.buttonStyle(.bordered)
                    Spacer(minLength:0)
                }
                Button {
                    let ids=recentSelection.orderedIDs
                    if queue.startRecent(ids) { recentCandidates=[];recentSelection=RecentScreenshotSelection([]) }
                } label: {
                    Label("Crop \(recentSelection.orderedIDs.count) selected",systemImage:"crop")
                        .font(.headline).frame(maxWidth:.infinity,minHeight:44)
                }.buttonStyle(.borderedProminent).disabled(recentSelection.orderedIDs.isEmpty || !allowsNewWork)
            }
        }
    }

    private func requestRecent() {
        let epoch=UUID()
        recentEpoch=epoch;recentTask?.cancel()
        recentCandidates=[];recentSelection=RecentScreenshotSelection([])
        recentMessage=nil;recentLoading=true
        recentTask=Task {
            defer { if recentEpoch==epoch { recentLoading=false;recentTask=nil } }
            do {
                let found=try await RecentScreenshotReader.requestCandidates()
                try Task.checkCancellation()
                guard recentEpoch==epoch else { return }
                recentCandidates=found
                recentSelection=RecentScreenshotSelection(found.map(\.id))
                if found.isEmpty { recentMessage="No accessible recent screenshots. Use the system picker instead." }
            } catch is CancellationError {} catch {
                if recentEpoch==epoch { recentMessage=error.localizedDescription }
            }
        }
    }

    private func row(index:Int,item:FastCropBatch.Item)->some View {
        HStack(spacing:8) {
            Text(String(format:"%02d",index+1)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if queue.canReview,let batch=queue.batch,batch.reviewableIDs.contains(item.id) {
                Button {
                    reviewRequest=FastCropReviewRequest(batch:batch,start:item.id)
                } label: {
                    HStack(spacing:6) {
                        rowDetails(item)
                        Spacer(minLength:0)
                        Image(systemName:"eye").foregroundStyle(palette.mint)
                    }.frame(minHeight:44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Review photo before saving")
                    .accessibilityIdentifier("fastcrop.review.row.\(index+1)")
            } else {
                rowDetails(item)
                Spacer(minLength:0)
            }
            if let file=queue.files[item.id] {
                ShareLink(item:file) { Image(systemName:"square.and.arrow.up").frame(width:44,height:44) }
                    .accessibilityLabel("Share cropped copy")
            }
            if item.bytes>0,!queue.running,!queue.saving {
                Button {
                    queue.openSource(item.id) { url in dismiss();editSource(url) }
                } label: { Image(systemName:"slider.horizontal.3").frame(width:44,height:44) }
                .accessibilityLabel("Edit original copy manually")
            }
        }.padding(8).background(palette.raised,in:RoundedRectangle(cornerRadius:10))
    }

    private func copySaveButton(batch:FastCropBatch)->some View {
        let ids=queue.selectedCopyIDs
        return Button {
            queue.saveCopies(confirmed:ids,expected:batch)
        } label: {
            Label("Save \(ids.count) selected copies",systemImage:"photo.badge.plus")
                .frame(maxWidth:.infinity,minHeight:44)
        }.disabled(ids.isEmpty || !queue.canReview || !allowsNewWork)
            .accessibilityIdentifier("fastcrop.save.selected")
    }

    private func rowDetails(_ item:FastCropBatch.Item)->some View {
        VStack(alignment:.leading,spacing:3) {
            Text(title(item.phase)).font(.subheadline.weight(.medium))
            if let w=item.sourceWidth,let h=item.sourceHeight,let r=item.crop {
                Text("\(w)×\(h) → \(r.width)×\(r.height)").font(.caption2.monospacedDigit())
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func title(_ status:FastCropBatch.Phase)->LocalizedStringKey {
        switch status {
        case .awaitingSource:"Waiting for photo"
        case .staged:"Ready to check"
        case .cropped:"Cropped"
        case .noBorder:"No reliable border"
        case .failed:"Needs review"
        case .saving:"Saving"
        case .saved:"Saved to Photos"
        case .saveUnknown:"Check Photos"
        }
    }
}
