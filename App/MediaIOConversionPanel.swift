// SPDX-License-Identifier: MIT
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import EditingCore

/// Host-neutral, one explicitly selected file and one conversion lane. The
/// editor owner mounts this in the existing tools surface after media admission.
@MainActor private final class MediaIOPanelModel: ObservableObject {
    @Published private(set) var probe:MediaIOProbe?
    @Published private(set) var receipt:MediaIOReceipt?
    @Published private(set) var status="Choose a local original."
    @Published private var ownership=MediaIOResultOwnership()
    var busy:Bool { ownership.busy }
    var sharing:Bool { ownership.sharing }
    var canStart:Bool { ownership.canStart && pendingRetirement==nil }
    var hasPendingRetirement:Bool {pendingRetirement != nil}
    var canDiscard:Bool { ownership.canDiscard }
    private var closed:Bool { ownership.closed }
    @Published private var pendingRetirement:MediaIOOwnedStage?
    private var workspace:URL?
    private var input:MediaIOInput?
    private var job:Task<Void,Never>?

    func select(_ url:URL) {
        start("Copying and inspecting selected file…") { root in
            var refusal: MediaIOEBMLProbe.Evidence?
            let opened: MediaIOInput
            do {
                opened=try await MediaIOConverter.open(url,in:root,onVideoRefusal:{refusal=$0.evidence})
            } catch {
                if error is MediaIOStageRetirementFailure { throw error }
                if Task.isCancelled || self.closed { throw CancellationError() }
                guard let refusal else { throw error }
                // Header declarations are not playback or codec support.
                let format=refusal.documentType == .webm ? "WebM" : "Matroska"
                let detail: String
                if let tracks=refusal.tracks {
                    let shown=tracks.prefix(4).map { track in
                        track.declaredVFWFourCC.map { "\(track.codecID) (\($0))" } ?? track.codecID
                    }.joined(separator:", ")
                    detail="\(format) header declares \(shown)" + (tracks.count>4 ? " (+\(tracks.count-4) more)." : ".")
                } else { detail="\(format) header seen; track declarations not established in the first 64 KiB." }
                self.status="\(error.localizedDescription) \(detail) Playback compatibility is not established." + (self.input != nil ? " Previous original remains selected." : "")
                return
            }
            if Task.isCancelled || self.closed {
                do {try opened.stage.discardChecked()}
                catch {throw MediaIOStageRetirementFailure(stage:opened.stage,message:"Canceled; temporary cleanup requires retry.")}
                throw CancellationError()
            }
            let previous=self.input
            self.input=opened;self.probe=opened.probe;self.receipt=nil
            if let previous {
                do {try previous.stage.discardChecked()}
                catch {throw MediaIOStageRetirementFailure(stage:previous.stage,message:"New original is ready; previous temporary file cleanup requires retry.")}
            }
            self.status="Original staged. Choose a conversion."
        }
    }
    func photo(_ format:MediaIOImageFormat,alpha:MediaIOAlphaPolicy) {
        guard let input else { return }
        start("Converting and checking original-size photo…") { root in
            let result=try await MediaIOConverter.convertPhoto(input,format:format,alpha:alpha,in:root)
            if self.closed { return }
            self.receipt=result; self.pendingRetirement=result.pendingRetirement
            self.status=result.pendingRetirement==nil ? "Verified result is ready to share." : "Verified result is ready; retry temporary cleanup before starting another conversion."
        }
    }
    func video(_ container:MediaIOVideoContainer,mode:MediaIOVideoMode) {
        guard let input else { return }
        start(mode == .remux ? "Checking and remuxing compatible tracks…" : "Encoding and checking video…") { root in
            let result=try await MediaIOConverter.convertVideo(input,container:container,mode:mode,in:root)
            if self.closed { return }
            self.receipt=result; self.pendingRetirement=result.pendingRetirement
            self.status=result.pendingRetirement==nil ? "Verified result is ready to share." : "Verified result is ready; retry temporary cleanup before starting another conversion."
        }
    }
    func report(_ error:Error) { if !closed { status=error.localizedDescription } }
    private func start(_ message:String,operation:@escaping @MainActor (URL) async throws -> Void) {
        guard canStart else{return}
        do {
            let root:URL
            if let workspace { root=workspace } else { root=try MediaIOConverter.makeWorkspace(); workspace=root }
            guard ownership.beginWork() else{return};status=message
            job=Task {
                defer {
                    self.ownership.finishWork(published:self.receipt != nil)
                    self.job=nil
                    self.cleanupIfClosed()
                }
                do { try await operation(root) }
                catch let failure as MediaIOStageRetirementFailure {self.pendingRetirement=failure.stage;if !self.closed {self.status=failure.localizedDescription}}
                catch is CancellationError { if !self.closed {self.status="Canceled. No partial result was published."} }
                catch { if !self.closed { self.status=error.localizedDescription } }
            }
        } catch { status=error.localizedDescription }
    }
    func cancel() { guard busy else{return}; status="Stopping…";job?.cancel() }
    func discardResult() {
        guard ownership.canDiscard,let result=receipt,let workspace,
              result.url.deletingLastPathComponent().standardizedFileURL==workspace.standardizedFileURL else{return}
        do {
            // Do not admit another output after a failed removal.
            let released=try result.output.release()
            guard ownership.acknowledgeDiscard() else{return}
            receipt=nil;status=pendingRetirement != nil ? "Result released. Retry temporary cleanup before converting again." : (released == .alreadyAbsent ? "Temporary result is no longer available. You can convert again." : "Temporary result released. Choose another conversion.")
        } catch { status="Could not remove the temporary result: \(error.localizedDescription)" }
    }
    func retryRetirement() {
        guard !busy,!sharing,!closed,let stage=pendingRetirement else{return}
        do {try stage.discardChecked();pendingRetirement=nil;status="Temporary cleanup completed. You can continue."}
        catch {status="Temporary cleanup still blocked: \(error.localizedDescription)"}
    }
    func beginShare()->MediaIOShareRequest? {
        guard let result=receipt,ownership.canDiscard else{return nil}
        do {
            guard try result.output.isPresent() else {discardResult();return nil}
        } catch { status="Temporary output cannot be verified: \(error.localizedDescription)";return nil }
        let token=UUID()
        guard ownership.beginShare(token:token) else{return nil}
        status="Sharing the verified result…"
        return .init(token:token,url:result.url)
    }
    func endShare(_ token:UUID,completed:Bool,error:String?) {
        guard ownership.finishShare(token:token) else{return}
        if !closed { status=error ?? (completed ? "Share completed. You can release the temporary result." : "Share canceled. The verified result is still available.") }
        cleanupIfClosed()
    }
    func close() { ownership.close();job?.cancel();cleanupIfClosed() }
    // Native share can cover the panel temporarily. Actual dismantling of the
    // share anchor separately requests close when a lease is outstanding.
    func disappeared() { if !sharing { close() } }
    private func cleanupIfClosed() {
        guard ownership.mayCleanup else{return}
        input=nil;receipt=nil;probe=nil;pendingRetirement=nil
        if let workspace { try? FileManager.default.removeItem(at:workspace) };workspace=nil
    }
}

private struct MediaIOShareRequest: Sendable { let token:UUID;let url:URL }

/// The native activity controller has an actual completion callback, unlike
/// ShareLink. Present from this specific mounted anchor, not a global window.
/// iPad is explicitly anchored as a popover. A stale completion is ignored.
@MainActor private struct MediaIOShareButton: UIViewControllerRepresentable {
    let enabled:Bool
    let begin:@MainActor ()->MediaIOShareRequest?
    let finish:@MainActor @Sendable (UUID,Bool,String?)->Void
    let unmount:@MainActor ()->Void
    func makeUIViewController(context:Context)->Controller { Controller() }
    func updateUIViewController(_ controller:Controller,context:Context) {
        controller.begin=begin;controller.finish=finish;controller.unmount=unmount
        controller.button.isEnabled=enabled
    }
    static func dismantleUIViewController(_ controller:Controller,coordinator:()) {
        // If a real mounted host disappears during sharing, defer workspace
        // deletion until the callback rather than clearing borrowed bytes.
        if controller.activeToken != nil, let unmount=controller.unmount {
            Task { @MainActor in unmount() }
        }
    }
    @MainActor final class Controller:UIViewController {
        let button=UIButton(type:.system)
        var begin:(@MainActor ()->MediaIOShareRequest?)?
        var finish:(@MainActor @Sendable (UUID,Bool,String?)->Void)?
        var unmount:(@MainActor ()->Void)?
        private(set) var activeToken:UUID?
        override func loadView() {
            view=UIView()
            button.setTitle("Save or share converted file",for:.normal)
            button.setImage(UIImage(systemName:"square.and.arrow.up"),for:.normal)
            button.titleLabel?.font=UIFont.preferredFont(forTextStyle:.body)
            button.titleLabel?.adjustsFontForContentSizeCategory=true
            button.titleLabel?.numberOfLines=0
            button.accessibilityLabel="Save or share converted file"
            button.translatesAutoresizingMaskIntoConstraints=false;view.addSubview(button)
            NSLayoutConstraint.activate([button.leadingAnchor.constraint(equalTo:view.leadingAnchor),button.trailingAnchor.constraint(equalTo:view.trailingAnchor),button.topAnchor.constraint(equalTo:view.topAnchor),button.bottomAnchor.constraint(equalTo:view.bottomAnchor)])
            button.addTarget(self,action:#selector(shareResult),for:.touchUpInside)
        }
        @objc private func shareResult() {
            guard view.window != nil,presentedViewController==nil,activeToken==nil,let finish,let request=begin?() else{return}
            activeToken=request.token
            let controller=UIActivityViewController(activityItems:[request.url],applicationActivities:nil)
            if let popover=controller.popoverPresentationController {popover.sourceView=button;popover.sourceRect=button.bounds}
            controller.completionWithItemsHandler={ [weak self] _, completed, _, error in
                let message=error?.localizedDescription
                Task { @MainActor in
                    if self?.activeToken==request.token { self?.activeToken=nil }
                    finish(request.token,completed,message)
                }
            }
            present(controller,animated:true)
        }
    }
}

struct MediaIOConversionPanel: View {
    let onClose:()->Void
    @StateObject private var model=MediaIOPanelModel()
    @State private var choosing=false
    @State private var confirmRelease=false
    @State private var imageFormat=MediaIOImageFormat.png
    @State private var alpha=MediaIOAlphaPolicy.preserve
    @State private var container=MediaIOVideoContainer.mp4
    @State private var mode=MediaIOVideoMode.remux
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("Media Converter").font(.headline)
                Spacer()
                Button {model.close();onClose()} label:{Image(systemName:"xmark.circle").frame(width:44,height:44)}.accessibilityLabel("Close media converter")
            }
            Text("Convert a selected local original, not the current edit. Originals remain unchanged. No uploads.").font(.caption).foregroundStyle(.secondary)
            Button {choosing=true} label:{Label("Choose from Files",systemImage:"folder")}.frame(minHeight:44).disabled(!model.canStart)
            if let probe=model.probe {
                Text("\(probe.type) · \(probe.width)×\(probe.height) · \(ByteCountFormatter.string(fromByteCount:probe.bytes,countStyle:.file))").font(.subheadline)
                Text(probe.detail).font(.caption).fixedSize(horizontal:false,vertical:true)
                if probe.kind == .image {
                    Picker("Photo format",selection:$imageFormat) { ForEach(MediaIOConverter.imageFormats(),id:\.self) { Text($0.rawValue.uppercased()).tag($0) } }.frame(minHeight:44)
                    Picker("Transparency",selection:$alpha) {Text("Preserve or refuse").tag(MediaIOAlphaPolicy.preserve);Text("Flatten on white").tag(MediaIOAlphaPolicy.flattenWhite)}.frame(minHeight:44)
                    Text("Full-size single SDR still, up to 24 MP. Converts to sRGB and does not copy source metadata. HDR, RAW and multi-image files are refused.").font(.caption2).foregroundStyle(.secondary)
                    Button("Convert photo") {model.photo(imageFormat,alpha:alpha)}.buttonStyle(.borderedProminent).frame(minHeight:44).disabled(!model.canStart || !MediaIOConverter.imageFormats().contains(imageFormat))
                } else {
                    Picker("Container",selection:$container){ForEach(MediaIOVideoContainer.allCases,id:\.self){Text($0.rawValue.uppercased()).tag($0)}}.frame(minHeight:44)
                    Picker("Video mode",selection:$mode){Text("Remux — keep codecs").tag(MediaIOVideoMode.remux);Text("H.264 — SDR encode").tag(MediaIOVideoMode.h264);Text("HEVC — SDR encode").tag(MediaIOVideoMode.hevc)}.frame(minHeight:44)
                    Text("Remux requires a compatible destination. Encoding can change compression and is limited to UHD SDR; no silent resolution downgrade. First-frame decode is not a full-stream integrity scan.").font(.caption2).foregroundStyle(.secondary)
                    Button("Convert video") {model.video(container,mode:mode)}.buttonStyle(.borderedProminent).frame(minHeight:44).disabled(!model.canStart)
                }
            }
            if model.busy { HStack{ProgressView();Button("Stop",role:.cancel){model.cancel()}.frame(minHeight:44)} }
            if model.hasPendingRetirement { Button("Retry temporary cleanup") {model.retryRetirement()}.frame(minHeight:44).disabled(model.busy || model.sharing) }
            Text(model.status).font(.caption).fixedSize(horizontal:false,vertical:true).accessibilityLabel("Conversion status: \(model.status)")
            if let result=model.receipt {
                Text("\(result.detail) · \(ByteCountFormatter.string(fromByteCount:result.bytes,countStyle:.file)) · \(String(format:"%.2f",result.seconds)) s").font(.caption).fixedSize(horizontal:false,vertical:true)
                MediaIOShareButton(enabled:model.canDiscard,begin:{model.beginShare()},finish:{model.endShare($0,completed:$1,error:$2)},unmount:{model.close()}).frame(minHeight:44)
                Button("Release temporary result",role:.destructive){confirmRelease=true}.frame(minHeight:44).disabled(!model.canDiscard)
                Text("Save or share before releasing this temporary file. Only one result is retained per open converter.").font(.caption2).foregroundStyle(.secondary)
            }
        }.fileImporter(isPresented:$choosing,allowedContentTypes:[.item],allowsMultipleSelection:false){result in
            do { if let url=try result.get().first {model.select(url)} } catch {model.report(error)}
        }.confirmationDialog("Release temporary conversion?",isPresented:$confirmRelease,titleVisibility:.visible) {
            Button("Release temporary file",role:.destructive) {model.discardResult()}
            Button("Cancel",role:.cancel) {}
        } message: {Text("Save or share first if you need to keep a copy. The selected original is not removed.")}
        .onDisappear { model.disappeared() }.accessibilityIdentifier("workspace.mediaConverter")
    }
}
