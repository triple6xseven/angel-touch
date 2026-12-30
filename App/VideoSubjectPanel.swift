// SPDX-License-Identifier: MIT
import SwiftUI
import CoreImage
import CoreGraphics
import EditingCore

/// Select a subject on the exact first source frame, inspect its local
/// silhouette, then analyze and explicitly apply the completed matte.
struct VideoSubjectPanel:View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let request:VideoSubjectRequest
    let backgrounds:[MediaAsset]
    let apply:(URL?,UUID?) async->Bool
    @State private var seed:VideoSubjectMatte.Seed?
    @State private var foreground:CGImage?
    @State private var point:CGPoint?
    @State private var selectedBackground:UUID?
    @State private var task:Task<Void,Never>?
    @State private var completed:URL?
    @State private var progress:Double?
    @State private var issue:String?
    @State private var generation=UUID()

    private var usableBackgrounds:[MediaAsset] {
        backgrounds.filter { asset in
            asset.id != request.asset.id &&
            (asset.kind == .image || (asset.kind == .video && asset.durationTicks>=request.clip.timelineDurationTicks))
        }
    }

    var body:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Text("Tap the subject in the first source frame. Its silhouette will stay editable as a separate video matte.")
                        .font(.subheadline)
                    if let seed {
                        GeometryReader { proxy in
                            let aspect=CGFloat(seed.image.width)/CGFloat(seed.image.height)
                            let w=min(proxy.size.width,proxy.size.height*aspect),h=w/aspect
                            ZStack {
                                TransparencyGrid()
                                Image(decorative:foreground ?? seed.image,scale:1).resizable()
                            }.frame(width:w,height:h)
                                .contentShape(Rectangle())
                                .gesture(SpatialTapGesture().onEnded { value in
                                    guard task==nil,completed==nil,w>0,h>0 else{return}
                                    choose(CGPoint(x:value.location.x/w,y:value.location.y/h))
                                })
                                .position(x:proxy.size.width/2,y:proxy.size.height/2)
                        }.frame(height:230)
                            .accessibilityLabel("Tap a subject on the first source frame")
                        if foreground != nil {
                            Button("Choose another subject") {resetChoice()}
                                .buttonStyle(.bordered).disabled(task != nil || completed != nil)
                        }
                    } else if issue == nil {ProgressView().frame(maxWidth:.infinity,minHeight:140)}
                    VStack(alignment:.leading,spacing:6) {
                        Text("Background").font(.headline)
                        Picker("Background",selection:$selectedBackground) {
                            Text("Existing lower track").tag(UUID?.none)
                            ForEach(usableBackgrounds) { item in
                                Text(item.filename).tag(Optional(item.id))
                            }
                        }.pickerStyle(.menu).disabled(task != nil)
                        Text("Choose a photo or sufficiently long video from project media. The video background is muted; original sound remains.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(12).background(palette.panel,in:RoundedRectangle(cornerRadius:12))
                    HStack {
                        if let progress {
                            ProgressView(value:progress)
                            Text(progress,format:.percent.precision(.fractionLength(0))).monospacedDigit()
                        } else if task != nil {ProgressView();Text("Analyzing locally")}
                        else if completed != nil {Label("Full matte ready",systemImage:"checkmark.circle.fill").foregroundStyle(palette.mint)}
                        else {Text("Up to 30 seconds · analysis stays on this device").font(.caption).foregroundStyle(.secondary)}
                        Spacer(minLength:4)
                        if task != nil {Button("Cancel"){task?.cancel()}}
                    }.frame(minHeight:44)
                    if let issue {Text(issue).font(.caption).foregroundStyle(.orange)}
                    if request.clip.subjectMatte != nil {
                        Button("Remove subject cutout",role:.destructive) {
                            task=Task {defer{task=nil};if await apply(nil,nil){dismiss()}}
                        }.disabled(task != nil)
                    }
                    Text("Tracking can lose an object during a cut, occlusion or merged subjects. The whole operation is refused if the match is ambiguous. Review the exported result.")
                        .font(.caption2).foregroundStyle(.secondary)
                }.padding(14).frame(maxWidth:660).frame(maxWidth:.infinity)
            }
            .navigationTitle("Subject cutout").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction){Button("Close"){dismiss()}}
                ToolbarItem(placement:.confirmationAction){
                    if let completed {
                        Button("Apply") {
                            task=Task {
                                defer{task=nil}
                                if await apply(completed,selectedBackground) {dismiss()}
                                else {issue="The source changed or the matte could not be applied. The project is unchanged."}
                            }
                        }.disabled(task != nil)
                    } else {
                        Button("Analyze"){analyze()}.disabled(task != nil || point==nil || foreground==nil || seed==nil)
                    }
                }
            }
        }
        .task {
            do {seed=try await VideoSubjectMatte.seed(request)}
            catch is CancellationError {} catch{issue=error.localizedDescription}
        }
        .onDisappear {
            generation=UUID();task?.cancel()
            if let completed {try? FileManager.default.removeItem(at:completed.deletingLastPathComponent())}
        }
        .presentationDetents([.large])
    }

    private func resetChoice() {
        generation=UUID();point=nil;foreground=nil;issue=nil
    }
    private func choose(_ location:CGPoint) {
        guard let seed,(0...1).contains(location.x),(0...1).contains(location.y) else{return}
        let token=UUID();generation=token;issue=nil;foreground=nil;point=nil
        task=Task {
            defer{task=nil}
            let worker=Task.detached(priority:.userInitiated) { () async throws->CGImage in
                let inference=try await MagneticCutout(image:seed.image)
                let grid=try await inference.associationGrid()
                guard let chosen=grid.select(x:location.x,y:location.y) else{throw VideoSubjectMatte.Issue.lost(0)}
                let mask=try await inference.mask(forFrameLabel:chosen.label)
                let image=CIImage(cgImage:seed.image)
                let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:0)).cropped(to:image.extent)
                let result=image.applyingFilter("CIBlendWithMask",parameters:[kCIInputBackgroundImageKey:clear,kCIInputMaskImageKey:mask])
                guard let output=CIContext(options:[.cacheIntermediates:false]).createCGImage(result,from:image.extent)
                else{throw VideoSubjectMatte.Issue.source}
                return output
            }
            do {
                let output=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
                guard !Task.isCancelled,generation==token else{return}
                foreground=output;point=location
            } catch is CancellationError {} catch {if generation==token {issue=error.localizedDescription}}
        }
    }

    private func analyze() {
        guard task==nil,let seed,let point,foreground != nil else{return}
        let token=UUID();generation=token;issue=nil;progress=0
        task=Task {
            defer{task=nil;progress=nil}
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Angel-subject-"+UUID().uuidString,isDirectory:true)
            do {
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
                let url=folder.appendingPathComponent("subject-matte.mov")
                try await VideoSubjectMatte.build(request,point:point,reviewed:seed.actual,to:url){fraction in
                    if generation==token,!Task.isCancelled {progress=fraction}
                }
                try Task.checkCancellation()
                guard generation==token else{throw CancellationError()}
                completed=url
            } catch is CancellationError {try? FileManager.default.removeItem(at:folder)}
            catch {try? FileManager.default.removeItem(at:folder);if generation==token {issue=error.localizedDescription}}
        }
    }
}
