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
    @Published var issue:String?
    private let store=FastCropStore()
    private var operation:Task<Void,Never>?
    private var pending:[UUID:PhotosPickerItem]=[:]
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

    func start(_ selection:[PhotosPickerItem]) {
        guard !selection.isEmpty,selection.count<=FastCropBatch.maximumItems,
              batch==nil,operation==nil,!saving else { return }
        issue=nil;running=true;resumeAfterForeground=false
        beginGracePeriod()
        operation=Task { [self] in
            defer { running=false;operation=nil;endGracePeriod();resumeIfForeground() }
            do {
                let initial=try await store.create(count:selection.count)
                batch=initial
                pending=Dictionary(uniqueKeysWithValues:zip(initial.items.map(\.id),selection))
                try await work()
            } catch is CancellationError {} catch { issue=error.localizedDescription }
        }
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
                    guard let photo=try await provider.loadTransferable(type:PickedPhoto.self) else {
                        throw FastCropStore.Issue.missing
                    }
                    try Task.checkCancellation()
                    batch=try await store.stage(id,source:photo.file.url)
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
    func saveCopies() {
        guard operation==nil,!saving,batch?.readyIDs.isEmpty==false else { return }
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
                let (marked,ids,urls)=try await store.prepareSave()
                batch=marked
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

    func clear() {
        guard operation==nil,!saving,batch != nil else { return }
        operation=Task { [self] in
            defer { operation=nil }
            do {
                try await store.clear()
                batch=nil;files=[:];pending=[:];issue=nil
            } catch { issue=error.localizedDescription }
        }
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
    @State private var confirmClear=false
    let editSource:(URL)->Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if let batch=queue.batch {
                        Text("Fast crop queue").font(.title2.bold())
                        ProgressView(value:Double(batch.scannedCount),total:Double(batch.items.count))
                        Text("\(batch.scannedCount) / \(batch.items.count) checked")
                            .font(.subheadline.monospacedDigit())
                        Text("Safe borders only. Uncertain images are left unchanged.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing:8) {
                            if queue.running {
                                Button("Pause",systemImage:"pause.fill") { queue.pause() }.buttonStyle(.bordered)
                            } else if !batch.stagedIDs.isEmpty || !batch.awaitingIDs.isEmpty {
                                Button("Resume",systemImage:"play.fill") { queue.resume() }.buttonStyle(.bordered)
                            }
                            if !batch.readyIDs.isEmpty {
                                Button("Save \(batch.readyIDs.count) copies",systemImage:"photo.badge.plus") { queue.saveCopies() }
                                    .buttonStyle(.borderedProminent).disabled(queue.running || queue.saving)
                            }
                            Spacer(minLength:0)
                        }
                        if batch.items.contains(where:{$0.phase == .saveUnknown || $0.phase == .saving}) && !queue.saving {
                            Text("A previous Photos save was interrupted. Check Photos before repeating it; the app will not duplicate those outputs automatically.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if batch.items.contains(where:{$0.phase == .failed}) {
                            Text("Some images could not be loaded or verified. Select them again in a new batch if needed.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(Array(batch.items.enumerated()),id:\.element.id) { index,item in
                            row(index:index,item:item)
                        }
                        Button(role:.destructive) { confirmClear=true } label: {
                            Label("Clear local batch",systemImage:"trash")
                        }.frame(minHeight:44).disabled(queue.running || queue.saving)
                    } else {
                        Label("Fast Crop Screenshot Borders",systemImage:"crop").font(.title2.bold())
                        Text("Choose up to 50 images. Angel Touch checks their real pixels and prepares only reliable border crops.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        PhotosPicker(selection:$selected,maxSelectionCount:FastCropBatch.maximumItems,
                                     selectionBehavior:.ordered,matching:.images,preferredItemEncoding:.current) {
                            Label(selected.isEmpty ? "Choose photos" : "\(selected.count) selected",systemImage:"photo.on.rectangle.angled")
                                .font(.headline).frame(maxWidth:.infinity,minHeight:50)
                        }.buttonStyle(.bordered)
                        Button {
                            let items=selected;selected=[]
                            queue.start(items);dismiss()
                        } label: {
                            Label("Start background crop",systemImage:"sparkles")
                                .font(.headline).frame(maxWidth:.infinity,minHeight:50)
                        }.buttonStyle(.borderedProminent).disabled(selected.isEmpty)
                        Text("Your original photos stay untouched. Review the results and save new copies when ready.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let issue=queue.issue {
                        Text(issue).font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(16).frame(maxWidth:580).frame(maxWidth:.infinity)
            }.background(palette.ground.ignoresSafeArea())
                .navigationTitle("Fast crop").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { dismiss() } } }
        }.confirmationDialog("Clear this local queue and unsaved cropped files?",isPresented:$confirmClear,titleVisibility:.visible) {
            Button("Clear local batch",role:.destructive) { queue.clear() }
            Button("Cancel",role:.cancel){}
        } message: { Text("Photos originals and previously saved copies will not be deleted.") }
        .preferredColorScheme(.dark)
    }

    private func row(index:Int,item:FastCropBatch.Item)->some View {
        HStack(spacing:8) {
            Text(String(format:"%02d",index+1)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            VStack(alignment:.leading,spacing:3) {
                Text(title(item.phase)).font(.subheadline.weight(.medium))
                if let w=item.sourceWidth,let h=item.sourceHeight,let r=item.crop {
                    Text("\(w)×\(h) → \(r.width)×\(r.height)").font(.caption2.monospacedDigit())
                }
            }
            Spacer(minLength:0)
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
