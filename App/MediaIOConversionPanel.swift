// SPDX-License-Identifier: MIT
import SwiftUI
import UniformTypeIdentifiers
import EditingCore

/// Host-neutral, one explicitly selected file and one conversion lane. The
/// editor owner mounts this in the existing tools surface after media admission.
@MainActor private final class MediaIOPanelModel: ObservableObject {
    @Published private(set) var probe:MediaIOProbe?
    @Published private(set) var receipt:MediaIOReceipt?
    @Published private(set) var status="Choose a local original."
    @Published private(set) var busy=false
    private var workspace:URL?
    private var input:MediaIOInput?
    private var job:Task<Void,Never>?
    private var closed=false

    func select(_ url:URL) {
        start("Copying and inspecting selected file…") { root in
            let opened=try await MediaIOConverter.open(url,in:root)
            if Task.isCancelled || self.closed { opened.stage.discard(); throw CancellationError() }
            self.input?.stage.discard(); self.input=opened; self.probe=opened.probe; self.receipt=nil
            self.status="Original staged. Choose a conversion."
        }
    }
    func photo(_ format:MediaIOImageFormat,alpha:MediaIOAlphaPolicy) {
        guard let input else { return }
        start("Converting and checking original-size photo…") { root in
            let result=try await MediaIOConverter.convertPhoto(input,format:format,alpha:alpha,in:root)
            if self.closed { return }
            self.receipt=result; self.status="Verified result is ready to share."
        }
    }
    func video(_ container:MediaIOVideoContainer,mode:MediaIOVideoMode) {
        guard let input else { return }
        start(mode == .remux ? "Checking and remuxing compatible tracks…" : "Encoding and checking video…") { root in
            let result=try await MediaIOConverter.convertVideo(input,container:container,mode:mode,in:root)
            if self.closed { return }
            self.receipt=result; self.status="Verified result is ready to share."
        }
    }
    func report(_ error:Error) { if !closed { status=error.localizedDescription } }
    private func start(_ message:String,operation:@escaping @MainActor (URL) async throws -> Void) {
        guard !busy,!closed else{return}
        do {
            let root:URL
            if let workspace { root=workspace } else { root=try MediaIOConverter.makeWorkspace(); workspace=root }
            busy=true;status=message
            job=Task {
                defer { self.busy=false;self.job=nil;if self.closed { self.cleanup() } }
                do { try await operation(root) }
                catch is CancellationError { if !self.closed {self.status="Canceled. No partial result was published."} }
                catch { if !self.closed { self.status=error.localizedDescription } }
            }
        } catch { status=error.localizedDescription }
    }
    func cancel() { guard busy else{return}; status="Stopping…";job?.cancel() }
    func close() { closed=true;job?.cancel();if !busy{cleanup()} }
    private func cleanup() {
        input=nil;receipt=nil;probe=nil
        if let workspace { try? FileManager.default.removeItem(at:workspace) };workspace=nil
    }
}

struct MediaIOConversionPanel: View {
    let onClose:()->Void
    @StateObject private var model=MediaIOPanelModel()
    @State private var choosing=false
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
            Button {choosing=true} label:{Label("Choose from Files",systemImage:"folder")}.frame(minHeight:44).disabled(model.busy)
            if let probe=model.probe {
                Text("\(probe.type) · \(probe.width)×\(probe.height) · \(ByteCountFormatter.string(fromByteCount:probe.bytes,countStyle:.file))").font(.subheadline)
                Text(probe.detail).font(.caption).fixedSize(horizontal:false,vertical:true)
                if probe.kind == .image {
                    Picker("Photo format",selection:$imageFormat) { ForEach(MediaIOConverter.imageFormats(),id:\.self) { Text($0.rawValue.uppercased()).tag($0) } }.frame(minHeight:44)
                    Picker("Transparency",selection:$alpha) {Text("Preserve or refuse").tag(MediaIOAlphaPolicy.preserve);Text("Flatten on white").tag(MediaIOAlphaPolicy.flattenWhite)}.frame(minHeight:44)
                    Text("Full-size single SDR still, up to 24 MP. Converts to sRGB and does not copy source metadata. HDR, RAW and multi-image files are refused.").font(.caption2).foregroundStyle(.secondary)
                    Button("Convert photo") {model.photo(imageFormat,alpha:alpha)}.buttonStyle(.borderedProminent).frame(minHeight:44).disabled(model.busy || !MediaIOConverter.imageFormats().contains(imageFormat))
                } else {
                    Picker("Container",selection:$container){ForEach(MediaIOVideoContainer.allCases,id:\.self){Text($0.rawValue.uppercased()).tag($0)}}.frame(minHeight:44)
                    Picker("Video mode",selection:$mode){Text("Remux — keep codecs").tag(MediaIOVideoMode.remux);Text("H.264 — SDR encode").tag(MediaIOVideoMode.h264);Text("HEVC — SDR encode").tag(MediaIOVideoMode.hevc)}.frame(minHeight:44)
                    Text("Remux requires a compatible destination. Encoding can change compression and is limited to UHD SDR; no silent resolution downgrade. First-frame decode is not a full-stream integrity scan.").font(.caption2).foregroundStyle(.secondary)
                    Button("Convert video") {model.video(container,mode:mode)}.buttonStyle(.borderedProminent).frame(minHeight:44).disabled(model.busy)
                }
            }
            if model.busy { HStack{ProgressView();Button("Stop",role:.cancel){model.cancel()}.frame(minHeight:44)} }
            Text(model.status).font(.caption).fixedSize(horizontal:false,vertical:true).accessibilityLabel("Conversion status: \(model.status)")
            if let result=model.receipt {
                Text("\(result.detail) · \(ByteCountFormatter.string(fromByteCount:result.bytes,countStyle:.file)) · \(String(format:"%.2f",result.seconds)) s").font(.caption).fixedSize(horizontal:false,vertical:true)
                ShareLink(item:result.url){Label("Save or share converted file",systemImage:"square.and.arrow.up")}.frame(minHeight:44).disabled(model.busy)
            }
        }.fileImporter(isPresented:$choosing,allowedContentTypes:[.item],allowsMultipleSelection:false){result in
            do { if let url=try result.get().first {model.select(url)} } catch {model.report(error)}
        }.onDisappear { model.close() }.accessibilityIdentifier("workspace.mediaConverter")
    }
}
