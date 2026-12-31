// SPDX-License-Identifier: MIT
import SwiftUI
import CoreImage
import CoreGraphics
import EditingCore
import PhotosUI
import UniformTypeIdentifiers

/// Select a subject on the exact first source frame, inspect its local
/// silhouette, then analyze and explicitly apply the completed matte.
enum SubjectBackgroundSelection {
    case lowerTrack
    case existing(UUID)
    case photos(PhotosPickerItem)
    case file(URL)
}

struct VideoSubjectPanel:View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let request:VideoSubjectRequest
    let backgrounds:[MediaAsset]
    let apply:(URL?,SubjectBackgroundSelection) async->String?
    @State private var seed:VideoSubjectMatte.Seed?
    @State private var foreground:CGImage?
    @State private var point:CGPoint?
    @State private var selectedBackground:UUID?
    @State private var importedBackground:SubjectBackgroundSelection?
    @State private var photoItem:PhotosPickerItem?
    @State private var filesPresented=false
    @State private var applying=false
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
                        Text("Add a new lower clip, or keep the current lower tracks.")
                            .font(.caption).foregroundStyle(.secondary)
                        if let importedBackground {
                            HStack {
                                Label(backgroundLabel(importedBackground),systemImage:"checkmark.circle.fill")
                                    .foregroundStyle(palette.mint).lineLimit(1)
                                Spacer()
                                Button("Clear"){self.importedBackground=nil}
                                    .frame(minHeight:44).disabled(task != nil)
                            }
                        } else {
                            Picker("Background",selection:$selectedBackground) {
                                Text("Existing lower track").tag(UUID?.none)
                                ForEach(usableBackgrounds) { item in
                                    Text(item.filename).tag(Optional(item.id))
                                }
                            }.pickerStyle(.menu).disabled(task != nil)
                        }
                        HStack(spacing:8) {
                            PhotosPicker(selection:$photoItem,matching:.any(of:[.images,.videos])) {
                                Label("Photos & video",systemImage:"photo.on.rectangle")
                                    .frame(maxWidth:.infinity,minHeight:44)
                            }.buttonStyle(.bordered)
                            Button {filesPresented=true} label:{
                                Label("Files",systemImage:"folder")
                                    .frame(maxWidth:.infinity,minHeight:44)
                            }.buttonStyle(.bordered)
                        }.disabled(task != nil)
                        Text("Choose project media, Photos or Files. A video background must cover the clip. Its audio is muted; original sound remains.")
                            .font(.caption).foregroundStyle(.secondary)
                        if request.clip.subjectMatte != nil {
                            Text("Adding another background creates another lower clip. Removing the subject cutout keeps the separate background tracks.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(12).background(palette.panel,in:RoundedRectangle(cornerRadius:12))
                    HStack {
                        if let progress {
                            ProgressView(value:progress)
                            Text(progress,format:.percent.precision(.fractionLength(0))).monospacedDigit()
                        } else if applying {ProgressView();Text("Applying subject cutout")}
                        else if task != nil {ProgressView();Text("Analyzing locally")}
                        else if completed != nil {Label("Full matte ready",systemImage:"checkmark.circle.fill").foregroundStyle(palette.mint)}
                        else {Text("Up to 30 seconds · analysis stays on this device").font(.caption).foregroundStyle(.secondary)}
                        Spacer(minLength:4)
                        if task != nil {Button("Cancel"){task?.cancel()}}
                    }.frame(minHeight:44)
                    if let issue {Text(issue).font(.caption).foregroundStyle(.orange)}
                    if request.clip.subjectMatte != nil {
                        Button("Remove subject cutout",role:.destructive) {
                            applying=true
                            task=Task {
                                defer{task=nil;applying=false}
                                if let failure=await apply(nil,.lowerTrack){issue=failure}
                                else{dismiss()}
                            }
                        }.disabled(task != nil)
                    }
                    Text("Tracking can lose an object during a cut, occlusion or merged subjects. The whole operation is refused if the match is ambiguous. Review the exported result.")
                        .font(.caption2).foregroundStyle(.secondary)
                }.padding(14).frame(maxWidth:660).frame(maxWidth:.infinity)
            }
            .navigationTitle("Subject cutout").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction){Button("Close"){dismiss()}.disabled(applying)}
                ToolbarItem(placement:.confirmationAction){
                    if let completed {
                        Button("Apply") {
                            let background=importedBackground ?? selectedBackground.map(SubjectBackgroundSelection.existing) ?? .lowerTrack
                            applying=true;issue=nil
                            task=Task {
                                defer{task=nil;applying=false}
                                if let failure=await apply(completed,background){issue=failure}
                                else{dismiss()}
                            }
                        }.disabled(task != nil)
                    } else {
                        Button("Analyze"){analyze()}.disabled(task != nil || point==nil || foreground==nil || seed==nil)
                    }
                }
            }
        }
        .onChange(of:photoItem) { _,item in
            guard let item,task==nil else{return}
            importedBackground = .photos(item);photoItem=nil;issue=nil
        }
        .fileImporter(isPresented:$filesPresented,allowedContentTypes:[.image,.movie]) { result in
            guard task==nil else{return}
            switch result {
            case .success(let url):importedBackground = .file(url);issue=nil
            case .failure(let error):issue=error.localizedDescription
            }
        }
        .interactiveDismissDisabled(applying)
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

    private func backgroundLabel(_ selection:SubjectBackgroundSelection)->String {
        switch selection {
        case .photos:return String(localized:"Selected from Photos")
        case .file(let url):return url.lastPathComponent
        case .lowerTrack:return String(localized:"Existing lower track")
        case .existing(let id):return backgrounds.first{$0.id==id}?.filename ?? ""
        }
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
