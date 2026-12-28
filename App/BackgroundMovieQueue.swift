import SwiftUI
import UIKit
import EditingCore

struct BackgroundMovieReceipt:Identifiable {
    let snapshot:BackgroundExportSnapshot
    let url:URL
    var id:UUID { snapshot.id }
}

@MainActor
final class BackgroundMovieQueue:ObservableObject {
    enum Phase:Equatable { case preparing,rendering }
    @Published private(set) var phase:Phase?
    @Published private(set) var receipts:[BackgroundMovieReceipt]=[]
    @Published private(set) var issue:String?
    @Published private(set) var active:BackgroundExportSnapshot?
    private var operation:Task<Void,Never>?
    private var background:UIBackgroundTaskIdentifier = .invalid
#if DEBUG
    var debugSnapshot:((BackgroundExportSnapshot) async -> Void)?
#endif
    var running:Bool { active != nil }

    @discardableResult func start(_ snapshot:BackgroundExportSnapshot,onFinished:(() -> Void)?=nil)->Bool {
        guard operation==nil,active==nil else { return false }
        active=snapshot;phase = .preparing;issue=nil
        background=UIApplication.shared.beginBackgroundTask(withName:"Angel background movie") { [weak self] in
            Task { @MainActor in
                self?.cancel(reason:"Background time ended. Start a new export when you return.")
                self?.finishGracePeriod()
            }
        }
        operation=Task { [self] in
            var folder:URL?
            var published=false
            defer {
                if !published,let folder { try? FileManager.default.removeItem(at:folder) }
                active=nil;phase=nil;operation=nil
                finishGracePeriod()
                onFinished?()
            }
            do {
#if DEBUG
                if let debugSnapshot { await debugSnapshot(snapshot) }
#endif
                try Task.checkCancellation()
                let caption:CaptionBurnPlan?
                if let style=snapshot.captionStyle {
                    guard let plan=try CaptionBurnPlan.make(project:snapshot.project,style:style)
                    else { throw BackgroundExportSnapshot.Issue.noCaptions }
                    caption=plan
                } else { caption=nil }
                // Independent render graph. No AVPlayer item is replaced and
                // the encoder consumes only the captured snapshot.
                let render=try await MediaPipeline.prepare(snapshot.project,fullResolutionStills:true)
                try Task.checkCancellation()
                phase = .rendering
                let temp=FileManager.default.temporaryDirectory.appendingPathComponent("ZXC-Movie-"+UUID().uuidString,isDirectory:true)
                try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:false)
                folder=temp
                let url=temp.appendingPathComponent(caption==nil ? "Angel-Clean.mp4" : "Angel-Captioned.mp4")
                try await MediaPipeline.export(render,to:url,captionPlan:caption)
                try Task.checkCancellation()
                guard active?.id==snapshot.id else { throw CancellationError() }
                receipts.append(.init(snapshot:snapshot,url:url))
                if receipts.count>4 { receipts.removeFirst(receipts.count-4) }
                published=true
            } catch is CancellationError {} catch {
                if !Task.isCancelled { issue=error.localizedDescription }
            }
        }
        return true
    }

    func cancel(reason:String?=nil) {
        guard operation != nil else { return }
        if let reason { issue=reason }
        operation?.cancel()
    }

    func dismissIssue() { issue=nil }

    func refresh() { receipts.removeAll{!FileManager.default.fileExists(atPath:$0.url.path)} }

    func removeReceipt(_ id:UUID) {
        // Do not unlink a file that a native ShareLink provider may be reading.
        // Old private export folders are reclaimed by the existing cache prune.
        receipts.removeAll{$0.id==id}
    }

    private func finishGracePeriod() {
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }

#if DEBUG
    func waitForCurrent() async { await operation?.value }
#endif
}

struct BackgroundMoviePanel:View {
    @ObservedObject var queue:BackgroundMovieQueue
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    let isCurrent:(BackgroundExportSnapshot)->Bool

    var body:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if queue.running {
                        HStack(spacing:8) {
                            ProgressView()
                            Text(queue.phase == .preparing ? "Preparing captured timeline" : "Rendering captured timeline").font(.subheadline)
                            Spacer(minLength:0)
                            Button("Cancel") { queue.cancel() }.frame(minHeight:44)
                        }
                        Text("You can continue editing. This export uses the timeline as it was when you started it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let issue=queue.issue {
                        HStack {
                            Text(issue).font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength:0)
                            Button("Dismiss") { queue.dismissIssue() }.frame(minHeight:44)
                        }
                    }
                    ForEach(queue.receipts.reversed()) { receipt in
                        HStack(spacing:8) {
                            VStack(alignment:.leading,spacing:3) {
                                Text(receipt.snapshot.captionStyle == nil ? "Clean MP4" : "Captioned MP4").font(.headline)
                                Text("\(receipt.snapshot.project.canvasWidth)×\(receipt.snapshot.project.canvasHeight) · " + (isCurrent(receipt.snapshot) ? "Current snapshot" : "Earlier snapshot"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength:0)
                            ShareLink(item:receipt.url) { Image(systemName:"square.and.arrow.up").frame(width:44,height:44) }
                                .accessibilityLabel("Share rendered snapshot")
                            Button { queue.removeReceipt(receipt.id) } label: {
                                Image(systemName:"xmark.circle").frame(width:44,height:44)
                            }.accessibilityLabel("Dismiss export receipt")
                        }.padding(9).background(palette.raised,in:RoundedRectangle(cornerRadius:10))
                    }
                    if !queue.running && queue.receipts.isEmpty && queue.issue==nil {
                        Text("No background exports. Start one from the Export menu.").foregroundStyle(.secondary)
                    }
                    Text("Background export currently supports up to 1080p. iOS may suspend long operations; use regular Export for larger canvases.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(16).frame(maxWidth:580).frame(maxWidth:.infinity)
            }.background(palette.ground.ignoresSafeArea())
                .navigationTitle("Background exports").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { dismiss() } } }
        }.preferredColorScheme(.dark)
    }
}
