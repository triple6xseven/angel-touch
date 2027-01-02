// SPDX-License-Identifier: MIT
import SwiftUI
import PhotosUI
import Photos
import UIKit
import CoreTransferable
import UniformTypeIdentifiers
import EditingCore

/// Home launches directly into an ordered system picker. An empty/cancelled
/// selection never opens an empty markup workspace.
struct FastMarkupLauncher: ViewModifier {
    @Binding var choosing: Bool
    @State private var picked: [PhotosPickerItem]=[]
    @State private var batch: [PhotosPickerItem]=[]
    @State private var editing=false
    func body(content:Content)->some View {
        content.photosPicker(isPresented:$choosing,selection:$picked,maxSelectionCount:10,
            selectionBehavior:.ordered,matching:.images,preferredItemEncoding:.current,photoLibrary:PHPhotoLibrary.shared())
            .onChange(of:choosing) { _,_ in openSelection() }
            .onChange(of:picked) { _,_ in openSelection() }
            .fullScreenCover(isPresented:$editing) { FastMarkup(items:batch) }
    }
    private func openSelection() {
        guard !choosing,!picked.isEmpty,!editing else {return}
        batch=Array(picked.prefix(10));picked=[];editing=true
    }
}

/// Check the provider file while its lease is valid, before making an
/// app-owned copy. Reuse the existing copier and its cleanup semantics.
private struct QuickPhotoPickedFile:Transferable {
    let file:PickerOwnedFile
    static var transferRepresentation:some TransferRepresentation {
        FileRepresentation(importedContentType:.image) { received in
            _ = try checkedSize(received.file)
            let owned=try PickerOwnedFile.copy(received.file,image:true)
            _ = try checkedSize(owned.url)
            return Self(file:owned)
        }
    }
    static func checkedSize(_ url:URL)throws->Int64 {
        let v=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard v.isRegularFile==true,v.isSymbolicLink != true,let bytes=v.fileSize,bytes>0,
              Int64(bytes)<=FastCropBatch.maximumItemBytes else {throw Issue.limit}
        return Int64(bytes)
    }
    enum Issue:LocalizedError {
        case limit
        var errorDescription:String? {"Quick Photo supports local sources up to 64 MiB each and 512 MiB per session."}
    }
}

private enum QuickPhotoTool: String, CaseIterable {
    case crop, markup, cutout
    var icon: String {
        switch self { case .crop: "crop"; case .markup: "pencil.tip"; case .cutout: "scissors" }
    }
}

struct FastMarkup:View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var index=0
    @State private var activeTool:QuickPhotoTool = .crop
    @State private var selectedCutout:QuickPhotoCutout = .transparent
    @State private var choosingSubject=false
    @State private var comparison=QuickPhotoComparison()
    @State private var comparisonViewport=MarkupViewport()
    @State private var subjectViewport=MarkupViewport()
    @State private var cutoutImage:CGImage?
    @State private var cutoutKey:CutoutPreviewKey?
    @State private var cutoutError:String?
    @State private var cutoutRetry=0
    private struct CutoutPreviewKey:Equatable {
        let index:Int
        let loadingToken:UUID
        let style:QuickPhotoCutout?
        let subject:QuickPhotoSubject
        let retry:Int
    }
    @State private var owners:[Int:PickerOwnedFile]=[:]
    @State private var sourceBytes:[Int:Int64]=[:]
    @State private var pendingLoads:[Int:PendingSource]=[:]
    private struct PendingSource {
        let id:UUID
        let task:Task<PickerOwnedFile,Error>
    }
    @State private var documents:[Int:MarkupDocument]=[:]
    @State private var saved:[Int:MarkupDocument]=[:]
    @State private var preview:CGImage?
    @State private var sourceSize:EditingSize?
    @State private var viewports:[Int:MarkupViewport]=[:]
    @State private var manualCrop:PhotoEdit?
    @State private var manualSnap:UnitRegion?
    @State private var manualSnapToken=UUID()
    @State private var manualSnapLoading=false
    @State private var manualIndex:Int?
    @State private var scanning=false
    @State private var scanProgress=""
    @State private var scanToken=UUID()
    @State private var scanTask:Task<Void,Never>?
    @AppStorage(MarkupOutputMode.storageKey) private var outputMode=MarkupOutputMode.copies.rawValue
    @State private var pendingOriginals:[MarkupOriginalJob]=[]
    @State private var confirmOriginals=false
    @State private var originalEdited=Set<Int>()
    @State private var loadedIndex:Int?
    @State private var loading=false
    @State private var savingOriginals=false
    @State private var copyBatch:QuickPhotoCopyBatch?
    private var saving:Bool {savingOriginals || copyBatch != nil}
    @State private var loadingToken=UUID()
    @State private var retry=0
    @State private var notice:String?
    @State private var confirmClose=false
    @State private var tool=MarkupKind.ink
    @State private var color=MarkupColor.pink
    @State private var width=0.012
    private let items:[PhotosPickerItem]
    private let localSources:[PickerOwnedFile]
    @State private var lab=MarkupLab()

    init(items:[PhotosPickerItem]) { self.items=Array(items.prefix(10));localSources=[] }
    init(source:PickerOwnedFile,seed:MarkupDocument?=nil) {
        items=[];localSources=[source]
        _activeTool=State(initialValue:.markup)
        if let seed {_documents=State(initialValue:[0:seed])}
    }

#if DEBUG
    init(qualificationCropSource:PickerOwnedFile) {items=[];localSources=[qualificationCropSource]}
    init(qualificationSources:[PickerOwnedFile],seed:MarkupDocument) {
        items=[];localSources=qualificationSources
        _activeTool=State(initialValue:.markup)
        _documents=State(initialValue:[0:seed,2:seed,3:seed])
        _saved=State(initialValue:[2:seed])
    }
#endif
    private var count:Int {localSources.isEmpty ? items.count : localSources.count}
    private var doc:MarkupDocument {documents[index] ?? MarkupDocument()}
    private func reviewStatus(_ i:Int)->QuickPhotoReviewStatus {
        .read(document:documents[i] ?? MarkupDocument(),saved:saved[i],editedOriginal:originalEdited.contains(i))
    }
    private var unsaved:[Int] {documents.keys.sorted().filter {reviewStatus($0) == .pending}}
    private var batchOutput:MarkupOutputMode {
        .batch(for:MarkupOutputMode.read(outputMode),allowsOriginals:localSources.isEmpty,
               documents:unsaved.compactMap{documents[$0]})
    }
    private var documentBinding:Binding<MarkupDocument> {
        let owner=index
        return Binding(get:{documents[owner] ?? MarkupDocument()},set:{documents[owner]=$0})
    }

    private var viewportBinding:Binding<MarkupViewport> {
        let owner=index
        return Binding(get:{viewports[owner] ?? MarkupViewport()},set:{viewports[owner]=$0})
    }
    private var editOriginals:Bool {
        localSources.isEmpty && doc.cutout == nil && MarkupOutputMode(rawValue:outputMode) == .editOriginal
    }
    private var requestedCutout:CutoutPreviewKey {
        CutoutPreviewKey(index:index,loadingToken:loadingToken,style:doc.cutout,subject:doc.subject,retry:cutoutRetry)
    }
    private var comparisonActive:Bool { loadedIndex==index && comparison.isShowingOriginal(for:loadingToken) }
    private var visiblePreview:CGImage? {
        doc.cutout == nil ? preview : (cutoutKey == requestedCutout ? cutoutImage : nil)
    }

    var body:some View {
        GeometryReader { area in
            if area.size.width>area.size.height && area.size.width>=680 {
                // In landscape, let the photo use the entire available height.
                // Keep all headers, tools and batch navigation in one reachable
                // side panel instead of spending two full-width rows on chrome.
                HStack(spacing:10) {
                    AnyView(statusPicture).frame(maxWidth:.infinity,maxHeight:.infinity)
                    VStack(spacing:6) {
                        AnyView(header)
                        ScrollView { AnyView(controls) }.frame(maxHeight:.infinity)
                        AnyView(navigation)
                    }.frame(width:min(350,max(280,area.size.width*0.42)))
                }.padding(.horizontal,10)
            } else {
                VStack(spacing:6) {
                    AnyView(header)
                    GeometryReader { available in
                        VStack(spacing:8) {
                            AnyView(statusPicture).frame(maxHeight:.infinity)
                            ViewThatFits(in:.vertical) {
                                AnyView(controls).fixedSize(horizontal:false,vertical:true)
                                ScrollView { AnyView(controls) }.frame(maxHeight:max(112,available.size.height*0.52))
                            }
                        }
                    }.padding(.horizontal,10)
                    AnyView(navigation)
                }
            }
        }.padding(.vertical,6)
            .foregroundStyle(.white).background(palette.ground.ignoresSafeArea())
            .tint(palette.mint).preferredColorScheme(.dark)
            .task(id:"\(index):\(retry)") { await openCurrent() }
            .task(id:requestedCutout) { await updateCutoutPreview() }
            .task(id:manualSnapToken) { await scanManualGuide() }
            .onChange(of:loadedIndex) { _,_ in cutoutRetry += 1 }
            .onChange(of:doc.cutout) { _,style in
                if let style { selectedCutout=style }
            }
            .interactiveDismissDisabled(!unsaved.isEmpty || saving || scanning || manualCrop != nil)
            .onDisappear { cancelScan();for load in pendingLoads.values {load.task.cancel()} }
            .confirmationDialog("Edit selected photos in Photos?",isPresented:$confirmOriginals,titleVisibility:.visible) {
                Button("Edit in Photos") { let jobs=pendingOriginals; pendingOriginals=[]; Task { await saveOriginals(jobs) } }
                Button("Cancel",role:.cancel) {pendingOriginals=[]}
            } message: {Text("The same photo stays in your library. Photos retains the original for Revert. Unsupported formats or changed sources are refused, never converted to a new copy automatically.") }
            .confirmationDialog("Discard unsaved markup?",isPresented:$confirmClose,titleVisibility:.visible) {
                Button("Discard unsaved edits",role:.destructive){dismiss()}
                Button("Keep editing",role:.cancel){}
            } message: {Text("Originals and saved copies stay intact.")}
    }

    private var statusPicture: some View {
        picture.modifier(PhotoFloatingStatus { floatingStatus })
    }

    @ViewBuilder private var floatingStatus: some View {
        if scanning {
            EditorTaskBar(title: scanProgress, cancel: cancelScan)
        } else if let batch = copyBatch {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(batch.stopRequested ? "Finishing current photo…" : "Saving photo copies")
                        .font(.caption.weight(.semibold)).lineLimit(1)
                    ProgressView(value: Double(batch.completed), total: Double(batch.total))
                }
                Text("\(batch.completed) / \(batch.total)").font(.caption.monospacedDigit())
                Button("Stop") { copyBatch?.requestStop() }
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(batch.stopRequested)
                    .accessibilityLabel("Stop after current photo")
            }.padding(.leading, 12).padding(.trailing, 6)
                .modifier(EditorGlass(radius: 22))
        } else if let notice {
            PhotoNoticeBubble(message: notice) { self.notice = nil }
        }
    }

    private var header:some View {
        HStack(spacing:4) {
            Button {if scanning {cancelScan()}; if unsaved.isEmpty {dismiss()} else {confirmClose=true}} label: {
                Image(systemName:"xmark").frame(width:44,height:44).contentShape(Rectangle())
            }.accessibilityLabel("Close Fast Photo").disabled(saving)
            VStack(alignment:.leading,spacing:2) {
                Text("Fast Photo").font(.headline)
                Text("\(index+1) / \(count) · \(unsaved.count) unsaved").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer(minLength:0)
            Button { let i=index; requestSave([i],originals:editOriginals) } label: {
                Text(editOriginals ? "Edit in Photos" : "Save copy").font(.caption.weight(.bold)).padding(.horizontal,10)
                    .frame(minHeight:44).foregroundStyle(palette.ground).background(palette.mint,in:Capsule()).contentShape(Capsule())
            }.disabled(loading || saving || scanning || manualCrop != nil || choosingSubject || comparisonActive || visiblePreview == nil || !unsaved.contains(index))
            Menu {
                Text("PNG copies, up to 4096 px. Originals unchanged.")
                if doc.cutout != nil { Text("Cutouts are saved as separate transparent PNGs.") }
                Button("Save copy",systemImage:"square.and.arrow.down") {requestSave([index],originals:false)}.disabled(!unsaved.contains(index))
                Button(batchOutput == .editOriginal ? "Edit all marked photos" : "Save all marked copies",systemImage:"square.and.arrow.down.on.square") {
                    requestSave(unsaved,originals:batchOutput == .editOriginal)
                }.disabled(unsaved.isEmpty)
            } label: {Image(systemName:"ellipsis.circle").frame(width:44,height:44).contentShape(Rectangle())}
            .disabled(saving || scanning || loading || manualCrop != nil || choosingSubject || comparisonActive).accessibilityLabel("Markup output options")
        }.buttonStyle(.plain).padding(.horizontal,8)
    }

    @ViewBuilder private var picture:some View {
        if let preview,let sourceSize,!loading,loadedIndex==index {
            if let edit=manualCrop,manualIndex==index {
                PhotoCropFrameCanvas(edit:edit,original:preview,sourceSize:sourceSize,snapTarget:manualSnap) { value in
                    guard manualIndex==index else { return };manualCrop=value
                }.id(index)
            } else if comparisonActive,let original=comparison.originalRecipe(for:loadingToken) {
                MarkupSurface(image:preview,source:sourceSize,document:.constant(original),viewport:$comparisonViewport,
                              tool:.ink,color:color,width:width,drawingEnabled:false)
                    .id("original-\(index)")
                    .overlay(alignment:.topLeading) {
                        Label("Original",systemImage:"eye")
                            .font(.caption.bold()).padding(8)
                            .background(.black.opacity(0.7),in:Capsule()).padding(8)
                            .allowsHitTesting(false)
                    }
            } else if choosingSubject {
                // Pick from the entire original, not the current crop or
                // the already-transparent result. Navigation in this mode
                // must never modify the saved editing viewport.
                MarkupSurface(image:preview,source:sourceSize,document:.constant(MarkupDocument()),viewport:$subjectViewport,
                              tool:.ink,color:color,width:width,drawingEnabled:false,selectSubject:{ point in
                    guard choosingSubject,!scanning,loadedIndex==index else {return}
                    let i=index;choosingSubject=false
                    beginCutoutScan([i],style:selectedCutout,subject:.point(point))
                }).id("subject-\(index)")
            } else if let image=visiblePreview {
                MarkupSurface(image:image,source:sourceSize,document:documentBinding,viewport:viewportBinding,
                              tool:tool,color:color,width:width,drawingEnabled:activeTool == .markup)
                    .id(index).disabled(savingOriginals || originalEdited.contains(index)).allowsHitTesting(!savingOriginals && !originalEdited.contains(index))
            } else {
                VStack(spacing:8) {
                    if let cutoutError {
                        Text(cutoutError).font(.caption).multilineTextAlignment(.center)
                        Button("Retry") {cutoutRetry += 1}.frame(minHeight:44)
                    } else { ProgressView();Text("Preparing cutout…").font(.caption) }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        } else {
            VStack(spacing:8) {
                if loading {ProgressView();Text("Opening photo…").font(.caption)}
                else { Text("Photo unavailable").font(.headline); Button("Retry"){retry += 1}.frame(minHeight:44) }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private func icon(_ tool:MarkupKind)->String {
        switch tool {
        case .ink:"pencil.tip"
        case .line:"line.diagonal"
        case .arrow:"arrow.up.right"
        case .rectangle:"rectangle"
        case .ellipse:"circle"
        }
    }
    private var controls:some View {
        VStack(spacing:6) {
            if comparisonActive {
                HStack(spacing:8) {
                    Label("Original",systemImage:"eye").font(.caption.bold()).foregroundStyle(.secondary)
                    Spacer(minLength:0)
                    Button {
                        comparison.end()
                    } label:{
                        Label("Back to edits",systemImage:"arrow.uturn.backward")
                            .font(.caption.bold()).frame(minHeight:44).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(palette.mint)
                }
                Text("Original preview only. Your changes are preserved.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            } else if manualCrop != nil {
                HStack(spacing:6) {
                    Button("Cancel") {manualCrop=nil;manualIndex=nil;manualSnapToken=UUID();manualSnap=nil;manualSnapLoading=false}.frame(maxWidth:.infinity,minHeight:44)
                    Button("Apply crop") {applyManualCrop()}.frame(maxWidth:.infinity,minHeight:44).foregroundStyle(palette.mint)
                }.buttonStyle(.plain).font(.caption.bold())
                Button("Reset frame") {var edit=PhotoEdit();edit.setUprightFreeCrop(.full);manualCrop=edit}.frame(minHeight:44)
                Text(manualSnapLoading ? "Checking available border guides…" : manualSnap != nil ? "Drag any corner · snaps to detected borders" : "Drag any corner · snaps to image edges")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    .accessibilityIdentifier("fastphoto.manualGuide")
            } else {
                HStack(spacing:4) {
                    ForEach(QuickPhotoTool.allCases,id:\.self) { mode in
                        Button {
                            choosingSubject=false
                            activeTool=mode
                        } label:{
                            VStack(spacing:3) {
                                Image(systemName:mode.icon).font(.system(size:16,weight:.semibold))
                                Text(LocalizedStringKey(mode.rawValue.capitalized)).font(.caption.weight(.semibold))
                            }.frame(maxWidth:.infinity,minHeight:46)
                            .foregroundStyle(activeTool == mode ? palette.mint:.white)
                            .background(activeTool == mode ? palette.mint.opacity(0.13):palette.raised,in:RoundedRectangle(cornerRadius:10))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(activeTool == mode ? .isSelected:[])
                    }
                }
                switch activeTool {
                case .crop: cropTools
                case .markup: markupTools
                case .cutout: cutoutTools
                }
                HStack {
                    Button {var d=doc;d.undo();documents[index]=d} label: {
                        Label("Undo",systemImage:"arrow.uturn.backward").frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())
                    }.disabled(!doc.canUndo || choosingSubject)
                    Button {if choosingSubject {subjectViewport=MarkupViewport()} else {viewports[index]=MarkupViewport()}} label:{
                        Image(systemName:"arrow.up.left.and.arrow.down.right").frame(width:44,height:44)
                    }.accessibilityLabel("Reset photo view")
                    Button {
                        guard loadedIndex==index,!scanning,!choosingSubject,doc.hasEdits else {return}
                        comparisonViewport=MarkupViewport()
                        _=comparison.toggle(source:loadingToken,hasEdits:doc.hasEdits)
                    } label:{
                        Image(systemName:"eye").frame(width:44,height:44).contentShape(Rectangle())
                    }.accessibilityLabel("Compare original").disabled(!doc.hasEdits || scanning || choosingSubject)
                    Button {var d=doc;d.redo();documents[index]=d} label: {
                        Label("Redo",systemImage:"arrow.uturn.forward").frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())
                    }.disabled(!doc.canRedo || choosingSubject)
                }.font(.caption.weight(.semibold)).buttonStyle(.plain)
            }
        }.padding(9).modifier(EditorGlass(radius:16)).disabled(savingOriginals || loading || preview==nil || originalEdited.contains(index))
    }

    private var cropTools:some View {
        VStack(spacing:4) {
            HStack(spacing:6) {
                Button {beginScan([index])} label:{Label("Auto crop",systemImage:"crop").frame(maxWidth:.infinity,minHeight:44)}.accessibilityIdentifier("fastphoto.autoCrop").disabled(saving)
                Button {beginManualCrop()} label:{Label("Manual crop",systemImage:"crop").frame(maxWidth:.infinity,minHeight:44)}
                    .accessibilityIdentifier("fastphoto.manualCrop").disabled(saving)
            }.font(.caption.bold()).buttonStyle(.bordered).disabled(scanning || originalEdited.contains(index))
            if count>1 {
                Button {beginScan(Array(0..<count))} label:{Label("Crop all",systemImage:"square.stack").frame(maxWidth:.infinity,minHeight:44)}
                    .buttonStyle(.bordered).disabled(saving || scanning || originalEdited.contains(index))
            }
            HStack(spacing:6) {
                Button {var d=doc;d.rotate(by:1);documents[index]=d;viewports[index]=MarkupViewport()} label:{Label("Rotate photo",systemImage:"rotate.right").frame(maxWidth:.infinity,minHeight:44)}
                Button {if let turns=(viewports[index] ?? MarkupViewport()).snappedQuarterTurns {var d=doc;d.rotate(by:turns);documents[index]=d;viewports[index]=MarkupViewport()}} label:{Image(systemName:"checkmark.rectangle").frame(width:44,height:44)}.accessibilityLabel("Apply snapped rotation").disabled((viewports[index] ?? MarkupViewport()).snappedQuarterTurns == nil)
                Button {var d=doc;d.setCrop(nil);documents[index]=d;viewports[index]=MarkupViewport()} label:{Image(systemName:"crop.rotate").frame(width:44,height:44)}.accessibilityLabel("Reset frame").disabled(doc.crop == nil)
            }.font(.caption).buttonStyle(.plain)
            Text("Black, white, transparent and colored borders. Review the crop before saving.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    private var markupTools:some View {
        VStack(spacing:4) {
            ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:3) {
                ForEach(MarkupKind.allCases,id:\.self) { kind in
                    Button {tool=kind} label: {
                        Image(systemName:icon(kind)).font(.title3).frame(width:44,height:44)
                            .background(tool==kind ? palette.mint.opacity(0.20):palette.raised,in:RoundedRectangle(cornerRadius:10))
                            .foregroundStyle(tool==kind ? palette.mint:.white).contentShape(Rectangle())
                    }.accessibilityLabel(kind.rawValue.capitalized).accessibilityAddTraits(tool==kind ? .isSelected:[])
                }
            }.buttonStyle(.plain)
            }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:2) {ForEach(MarkupColor.allCases,id:\.self) { c in
                    Button {color=c} label: {
                        Circle().fill(Color(cgColor:MarkupPainter.color(c))).frame(width:24,height:24)
                            .overlay {Circle().strokeBorder(.white.opacity(c==color ? 1:0.25),lineWidth:c==color ? 3:1)}
                            .frame(width:44,height:44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(c.rawValue.capitalized).accessibilityAddTraits(c==color ? .isSelected:[])
                }}
            }
            HStack(spacing:6) {
                Circle().fill(Color(cgColor:MarkupPainter.color(color))).frame(width:4+width*240,height:4+width*240).frame(width:28)
                Slider(value:$width,in:0.002...0.065).accessibilityLabel("Markup thickness")
                Text("\(width*100,specifier:"%.1f")%").font(.caption.monospacedDigit())
            }.frame(minHeight:44)
            Text(tool == .ink ? "One finger draws. Two fingers move, zoom and rotate. Hold to straighten." : "Drag to place a shape. Two fingers navigate.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
        }
    }

    private func cutoutTitle(_ style:QuickPhotoCutout)->LocalizedStringKey {
        switch style {
        case .transparent: "Transparent"
        case .stickerThin: "Thin"
        case .stickerMedium: "Medium"
        case .stickerStrong: "Bold outline"
        }
    }
    private var cutoutTools:some View {
        VStack(spacing:5) {
            if choosingSubject {
                Text("Tap the subject to keep. Two fingers navigate the original.")
                    .font(.caption).foregroundStyle(palette.mint).fixedSize(horizontal:false,vertical:true)
                Button("Cancel subject selection") {choosingSubject=false}
                    .frame(maxWidth:.infinity,minHeight:44).buttonStyle(.bordered)
            } else {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:5) {
                        ForEach(QuickPhotoCutout.allCases,id:\.self) {style in
                            Button {
                                selectedCutout=style
                                if doc.cutout != nil { var value=doc;value.setCutout(style);documents[index]=value }
                            } label:{
                                VStack(spacing:3) {
                                    Image(systemName:style == .transparent ? "checkerboard.rectangle":"person.crop.circle.badge.checkmark")
                                    Text(cutoutTitle(style)).font(.caption2.weight(.semibold))
                                }.frame(minWidth:50,minHeight:44).padding(.horizontal,4)
                                .foregroundStyle(selectedCutout == style ? palette.mint:.white)
                                .background(selectedCutout == style ? palette.mint.opacity(0.15):palette.raised,in:RoundedRectangle(cornerRadius:10))
                            }.buttonStyle(.plain).accessibilityAddTraits(selectedCutout == style ? .isSelected:[])
                            .disabled(scanning)
                        }
                    }
                }
                HStack(spacing:6) {
                    Button {beginCutoutScan([index],style:selectedCutout,subject:.all)} label:{
                        Label(doc.cutout == nil ? "Remove background":"All subjects",systemImage:"wand.and.stars")
                            .frame(maxWidth:.infinity,minHeight:44)
                    }.buttonStyle(.borderedProminent).tint(palette.mint).disabled(scanning || saving)
                    if count>1 {
                        Button {beginCutoutScan(Array(0..<count),style:selectedCutout)} label:{
                            Label("Cut out all",systemImage:"square.stack").frame(maxWidth:.infinity,minHeight:44)
                        }.buttonStyle(.bordered).disabled(scanning || saving)
                    }
                }.font(.caption.bold())
                Button {
                    subjectViewport=MarkupViewport();choosingSubject=true
                } label:{
                    Label("Choose subject",systemImage:"scope").frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())
                }.buttonStyle(.bordered).font(.caption.bold()).disabled(scanning || saving)
                if doc.cutout != nil {
                    if case .point=doc.subject {
                        Label("Selected subject",systemImage:"checkmark.circle").font(.caption).foregroundStyle(palette.mint)
                    }
                    HStack(spacing:4) {
                        Button("Fit subject",systemImage:"viewfinder") {fitSubject()}
                            .frame(maxWidth:.infinity,minHeight:44).disabled(saving)
                        Button("Restore background",systemImage:"arrow.uturn.backward") {
                            var value=doc;value.setCutout(nil);documents[index]=value
                        }.frame(maxWidth:.infinity,minHeight:44)
                    }.font(.caption.weight(.medium)).buttonStyle(.plain).disabled(scanning)
                }
                Text("One local subject scan, reusable outline styles. Review every photo; transparent PNG copies keep originals.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private func jump(to i:Int) {
        guard i>=0,i<count,i != index,!savingOriginals,manualCrop==nil else {return}
        choosingSubject=false;comparison.end();index=i
    }
    private func statusLabel(_ i:Int)->LocalizedStringKey {
        switch reviewStatus(i) {
        case .untouched: "No edits"
        case .pending: "Unsaved edits"
        case .saved: "Saved"
        }
    }
    private func reviewChip(_ i:Int)->some View {
        let status=reviewStatus(i)
        let selected=i == index
        return Button { jump(to:i) } label:{
            VStack(spacing:3) {
                Text("\(i+1)").font(.caption.monospacedDigit().weight(.semibold))
                Image(systemName:status == .saved ? "checkmark.circle.fill" : status == .pending ? "circle.fill" : "circle")
                    .font(.system(size:8,weight:.semibold))
                    .foregroundStyle(status == .saved ? palette.mint : status == .pending ? Color.orange : Color.secondary)
            }.frame(width:44,height:44)
                .foregroundStyle(selected ? palette.mint : .white)
                .background(selected ? palette.mint.opacity(0.13) : palette.raised,in:RoundedRectangle(cornerRadius:10))
                .overlay {RoundedRectangle(cornerRadius:10).strokeBorder(selected ? palette.mint : .clear,lineWidth:1)}
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityLabel(Text("Photo number \(i+1)"))
        .accessibilityValue(Text(statusLabel(i)))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(savingOriginals || manualCrop != nil)
    }
    @ViewBuilder private var navigation:some View {
        if count>1 {
            HStack(spacing:4) {
                Button {jump(to:index-1)} label:{
                    Image(systemName:"chevron.left").frame(width:44,height:44).contentShape(Rectangle())
                }.disabled(index==0 || savingOriginals || manualCrop != nil).accessibilityLabel("Back")
                ScrollViewReader { reader in
                    ScrollView(.horizontal,showsIndicators:false) {
                        HStack(spacing:4) {
                            ForEach(0..<count,id:\.self) { i in reviewChip(i).id(i) }
                        }
                    }.frame(height:44)
                    .onChange(of:index,initial:true) { _,i in
                        reader.scrollTo(i,anchor:.center)
                    }
                }
                Button {jump(to:index+1)} label:{
                    Image(systemName:"chevron.right").frame(width:44,height:44).contentShape(Rectangle())
                }.disabled(index+1>=count || savingOriginals || manualCrop != nil).accessibilityLabel("Next")
                if unsaved.count>1 {
                    Button {requestSave(unsaved,originals:batchOutput == .editOriginal)} label:{
                        VStack(spacing:3) {
                            Image(systemName:"square.and.arrow.down.on.square").font(.system(size:16,weight:.semibold))
                            Text(LocalizedStringKey(batchOutput == .editOriginal ? "Edit all" : "Save all")).font(.caption2.weight(.semibold))
                        }.frame(minWidth:52,minHeight:44).padding(.horizontal,3)
                            .foregroundStyle(palette.mint)
                            .background(palette.mint.opacity(0.12),in:RoundedRectangle(cornerRadius:10))
                            .contentShape(Rectangle())
                    }.disabled(saving || scanning || loading || manualCrop != nil || choosingSubject || comparisonActive)
                    .accessibilityLabel(Text(LocalizedStringKey(batchOutput == .editOriginal ? "Edit all marked photos" : "Save all marked copies")))
                }
            }.buttonStyle(.plain).padding(.horizontal,8)
        } else {
            Text(statusLabel(index)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(minHeight:32)
        }
    }

    @MainActor private func openCurrent() async {
        choosingSubject=false;comparison.end()
        let i=index,token=UUID();loadingToken=token;preview=nil;sourceSize=nil;loadedIndex=nil;loading=true;notice=nil
        cutoutImage=nil;cutoutKey=nil;cutoutError=nil
        if let style=documents[i]?.cutout { selectedCutout=style }
        defer {if loadingToken==token {loading=false}}
        guard (0..<count).contains(i) else {return}
        do {
            let file=try await ownedFile(i)
            try Task.checkCancellation()
            let result=try await lab.preview(file.url)
            try Task.checkCancellation()
            guard loadingToken==token,index==i else {return}
            preview=result.image;sourceSize=result.source;loadedIndex=i
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--angel-markup-demo") {
                // Commit the visible image state before the capture marker.
                // Disappearing cover cancels this view's task and never passes.
                loading=false
                let comparing=ProcessInfo.processInfo.arguments.contains("--angel-markup-compare")
                let recipeBefore=doc
                if comparing {
                    comparisonViewport=MarkupViewport()
                    _=comparison.toggle(source:token,hasEdits:doc.hasEdits)
                }
                try await Task.sleep(for:.milliseconds(350))
                try Task.checkCancellation()
                guard loadingToken==token,index==i,loadedIndex==i,preview != nil,
                      count==4,reviewStatus(0) == .pending,reviewStatus(1) == .untouched,
                      reviewStatus(2) == .saved,reviewStatus(3) == .pending,unsaved == [0,3],
                      batchOutput == .copies,doc == recipeBefore,
                      comparisonActive == comparing,
                      !comparing || comparison.originalRecipe(for:token)?.hasEdits == false else {return}
                let marker=FileManager.default.temporaryDirectory.appendingPathComponent("angel-markup-ready")
                try Data((comparing ? "original-read-only" : "ready").utf8).write(to:marker,options:.atomic)
            }
#endif
        } catch {if !Task.isCancelled,loadingToken==token {notice=error.localizedDescription}}
    }

    @MainActor private func ownedFile(_ i:Int) async throws -> PickerOwnedFile {
        if let file=owners[i] {return file}
        if localSources.indices.contains(i) {
            let file=localSources[i]
            try admit(file,index:i)
            return file
        }
        guard items.indices.contains(i) else {throw MarkupIssue.load}
        // Navigation and a batch may ask for the same selected source.
        // One owner performs the provider transfer and records the result.
        let pending:PendingSource
        if let existing=pendingLoads[i] {pending=existing}
        else {
            let item=items[i],token=UUID()
            let task=Task { @MainActor () throws -> PickerOwnedFile in
                defer {if pendingLoads[i]?.id==token {pendingLoads.removeValue(forKey:i)}}
                guard let result=try await item.loadTransferable(type:QuickPhotoPickedFile.self) else {throw MarkupIssue.load}
                try Task.checkCancellation()
                try admit(result.file,index:i)
                return result.file
            }
            pending=PendingSource(id:token,task:task);pendingLoads[i]=pending
        }
        let file=try await pending.task.value
        try Task.checkCancellation()
        return file
    }
    private func admit(_ file:PickerOwnedFile,index:Int)throws {
        if owners[index] != nil {return}
        let size=try QuickPhotoPickedFile.checkedSize(file.url)
        let used=sourceBytes.values.reduce(Int64(0),+)
        guard size<=FastCropBatch.maximumSourceBytes-used else {throw QuickPhotoPickedFile.Issue.limit}
        owners[index]=file;sourceBytes[index]=size
    }
    private func beginManualCrop() {
        guard !scanning,preview != nil else {return}
        var edit=PhotoEdit();edit.setUprightFreeCrop(doc.crop ?? .full)
        manualIndex=index;manualCrop=edit
        manualSnap=nil;manualSnapLoading=true
        manualSnapToken=UUID()
    }
    private func scanManualGuide() async {
        guard let owner=manualIndex,manualCrop != nil else {return}
        let token=manualSnapToken
        defer {if manualSnapToken==token {manualSnapLoading=false}}
        do {
            let file=try await ownedFile(owner)
            let guide=try await lab.border(file.url)
            try Task.checkCancellation()
            guard manualSnapToken==token,manualIndex==owner,index==owner else {return}
            manualSnap=guide
        } catch {}
    }
    private func applyManualCrop() {
        guard let edit=manualCrop,manualIndex==index else {return}
        var d=doc;d.setCrop(edit.freeCrop);documents[index]=d
        manualIndex=nil;manualCrop=nil;manualSnapToken=UUID();manualSnap=nil;manualSnapLoading=false;viewports[index]=MarkupViewport()
    }
    private func beginScan(_ indices:[Int]) {
        guard !scanning,!saving,!loading,manualCrop==nil else {return}
        let token=UUID();scanToken=token;scanning=true;notice=nil;scanProgress=String(localized:"Preparing…")
        let before=Dictionary(uniqueKeysWithValues:indices.map { i in
            let value=documents[i] ?? MarkupDocument()
            return (i,(stamp:value.scanStamp,hasCrop:value.crop != nil))
        })
        scanTask=Task { @MainActor in
            var applied=0,unavailable=0,unchanged=0
            defer {if scanToken==token {scanning=false;scanTask=nil}}
            for (position,i) in indices.enumerated() {
                guard !Task.isCancelled,scanToken==token else {return}
                scanProgress="\(position+1) / \(indices.count)"
                guard let snapshot=before[i],!originalEdited.contains(i),
                      !(indices.count>1 && snapshot.hasCrop) else {unchanged+=1;continue}
                do {
                    let file=try await ownedFile(i)
                    let region=try await lab.border(file.url)
                    try Task.checkCancellation()
                    guard scanToken==token,!originalEdited.contains(i) else {return}
                    var value=documents[i] ?? MarkupDocument()
                    // Commit each completed photo independently. A later
                    // cancellation must not roll back already reviewed work.
                    // Undo/redo in the crop domain invalidates even ABA values.
                    guard let region,value.scanStamp.permitsCrop(from:snapshot.stamp),
                          value.crop != region else {unchanged+=1;continue}
                    value.setCrop(region);documents[i]=value;viewports[i]=MarkupViewport();applied+=1
                } catch is CancellationError {return}
                catch {unavailable+=1}
            }
            guard !Task.isCancelled,scanToken==token else {return}
            notice="Auto crop: \(applied) changed · \(unchanged) unchanged · \(unavailable) unavailable. Review before saving."
        }
    }
    private func beginCutoutScan(_ indices:[Int],style:QuickPhotoCutout,subject:QuickPhotoSubject?=nil) {
        guard !scanning,!saving,!loading,manualCrop==nil else {return}
        let token=UUID();scanToken=token;scanning=true;notice=nil;scanProgress=String(localized:"Preparing…")
        let before=Dictionary(uniqueKeysWithValues:indices.map{($0,(documents[$0] ?? MarkupDocument()).scanStamp)})
        let targets=Dictionary(uniqueKeysWithValues:indices.map{($0,subject ?? (documents[$0] ?? MarkupDocument()).subject)})
        scanTask=Task { @MainActor in
            var applied=0,skipped=0,failed=0;var firstFailure:String?
            defer {if scanToken==token {scanning=false;scanTask=nil}}
            for (position,i) in indices.enumerated() {
                guard !Task.isCancelled,scanToken==token else {return}
                scanProgress=String(localized:"Cutout")+" \(position+1) / \(indices.count)"
                if originalEdited.contains(i) {skipped+=1;continue}
                do {
                    let file=try await ownedFile(i)
                    guard let target=targets[i] else {skipped+=1;continue}
                    try await lab.prepareCutout(file.url,subject:target)
                    try Task.checkCancellation()
                    guard scanToken==token,!originalEdited.contains(i) else {return}
                    var value=documents[i] ?? MarkupDocument()
                    // Do not overwrite another edit or an undo performed
                    // while the read-only Vision task was in flight.
                    guard let snapshot=before[i],value.scanStamp.permitsCutout(from:snapshot) else {skipped+=1;continue}
                    if value.cutout != style || value.subject != target {value.setCutout(style,subject:target);documents[i]=value;applied+=1}
                    else {skipped+=1;if index==i {cutoutRetry+=1}}
                } catch is CancellationError {return}
                catch {failed+=1;if firstFailure == nil {firstFailure=error.localizedDescription}}
            }
            guard scanToken==token else {return}
            notice=String(format:String(localized:"Cutout summary"), applied, skipped, failed)
            if let firstFailure {notice=(notice ?? "")+" "+firstFailure}
        }
    }

    private func fitSubject() {
        guard !scanning,!saving,!loading,let style=doc.cutout,let size=sourceSize,let file=owners[index] else {return}
        let i=index,previous=doc.scanStamp,subject=doc.subject,token=UUID()
        scanToken=token;scanning=true;scanProgress=String(localized:"Preparing…")
        scanTask=Task { @MainActor in
            defer {if scanToken==token {scanning=false;scanTask=nil}}
            do {
                let frame=try await lab.subjectFrame(file.url,size:size,style:style,subject:subject)
                try Task.checkCancellation()
                guard scanToken==token,!originalEdited.contains(i) else {return}
                var value=documents[i] ?? MarkupDocument()
                guard value.cutout==style,value.scanStamp.permitsSubjectFit(from:previous) else {return}
                value.setCrop(frame);documents[i]=value;viewports[i]=MarkupViewport()
            } catch is CancellationError {} catch {notice=error.localizedDescription}
        }
    }

    @MainActor private func updateCutoutPreview() async {
        let key=requestedCutout
        guard !Task.isCancelled else {return}
        cutoutImage=nil;cutoutKey=nil;cutoutError=nil
        guard let style=key.style,loadedIndex==key.index,let original=preview,let file=owners[key.index] else {return}
        do {
            let image=try await lab.cutoutPreview(original,url:file.url,style:style,subject:key.subject)
            try Task.checkCancellation()
            guard key==requestedCutout,loadedIndex==key.index else {return}
            cutoutImage=image;cutoutKey=key
        } catch is CancellationError {} catch {
            if key==requestedCutout {cutoutError=error.localizedDescription}
        }
    }

    private func cancelScan() {
        guard scanning else {return}
        // Keep the worker slot until cancellation drains through Vision.
        // A second batch must not enter the native decoder concurrently.
        scanProgress=String(localized:"Cancelling…");scanTask?.cancel()
    }

    @MainActor private func requestSave(_ indices:[Int],originals:Bool) {
        guard !saving,!loading,!scanning,manualCrop==nil,!choosingSubject,!comparisonActive else {return}
        let valid=indices.filter {unsaved.contains($0)}
        guard !valid.isEmpty else {return}
        if originals {
            guard !valid.contains(where:{documents[$0]?.cutout != nil}) else {
                notice=String(localized:"Save cutouts as transparent PNG copies. No original was edited.");return
            }
            guard localSources.isEmpty,valid.count<=6 else {notice="Edit in Photos supports up to six eligible photos. Save a copy explicitly for others.";return}
            var jobs:[MarkupOriginalJob]=[]
            for i in valid {
                guard let identifier=items[i].itemIdentifier,let file=owners[i],let document=documents[i] else {
                    notice="Photo identity is unavailable. No originals were edited.";return
                }
                jobs.append(MarkupOriginalJob(index:i,assetID:identifier,file:file,document:document))
            }
            guard Set(jobs.map(\.assetID)).count==jobs.count else {notice="Duplicate photo identities. No originals were edited.";return}
            pendingOriginals=jobs;confirmOriginals=true
        } else {
            // Pin every approved recipe and file at admission, before the
            // worker starts. Later edits must not be substituted into a
            // previously approved PNG or marked saved by its receipt.
            var files:[Int:PickerOwnedFile]=[:]
            var recipes:[QuickPhotoCopyBatch.Item]=[]
            for i in valid {
                guard let file=owners[i],let document=documents[i],!originalEdited.contains(i) else {
                    notice=String(localized:"Photo unavailable");return
                }
                files[i]=file;recipes.append(.init(index:i,document:document))
            }
            guard let batch=QuickPhotoCopyBatch(items:recipes) else {return}
            copyBatch=batch;notice=nil
            Task {await saveCopies(files)}
        }
    }

    @MainActor private func saveCopies(_ files:[Int:PickerOwnedFile]) async {
        defer {copyBatch=nil}
        while var batch=copyBatch,let item=batch.beginNext() {
            copyBatch=batch
            let i=item.index
            do {
                guard let file=files[i] else {throw MarkupIssue.load}
                let output=try await lab.export(file.url,document:item.document)
                defer {try? FileManager.default.removeItem(at:output.deletingLastPathComponent())}
                try await StudioSource.save(output)
                // Never cancel an admitted Photos write; persist its actual
                // success even if Stop was tapped while awaiting the receipt.
                saved[i]=item.document
                if var latest=copyBatch {
                    _=latest.accepted(index:i)
                    copyBatch=latest
                }
            } catch {
                if var latest=copyBatch {
                    latest.fail(index:i);copyBatch=latest
                }
                notice="Saved \(copyBatch?.completed ?? 0). Photo \(i+1): "+error.localizedDescription
                return
            }
        }
        if let batch=copyBatch {
            if batch.stopRequested && batch.completed<batch.total {
                notice=String(format:String(localized:"Copy save stopped summary"),batch.completed,batch.total)
            } else {
                notice=String(format:String(localized:"Copy save completed summary"),batch.completed,batch.total)
            }
        }
    }
    @MainActor private func saveOriginals(_ jobs:[MarkupOriginalJob]) async {
        guard !jobs.isEmpty,!saving,!loading,!scanning,jobs.allSatisfy({job in
            job.document.cutout == nil && items.indices.contains(job.index) && !originalEdited.contains(job.index) && items[job.index].itemIdentifier==job.assetID &&
            owners[job.index] === job.file && (documents[job.index]?.sameOutput(as:job.document) ?? false)
        }) else {notice="Photo selection changed. Confirm again.";return}
        savingOriginals=true;notice=nil;defer {savingOriginals=false}
        do {
            try await MarkupPhotosEditor.edit(jobs)
            for job in jobs {saved[job.index]=job.document;originalEdited.insert(job.index)}
            notice="Edited \(jobs.count) in Photos · originals retained for Revert"
        } catch {notice=error.localizedDescription}
    }
}

/// One finger draws in original coordinates; two fingers navigate the view.
/// Both the image and ink share exactly the same crop and affine transform.
private struct MarkupSurface:View {
    let image:CGImage
    let source:EditingSize
    @Binding var document:MarkupDocument
    @Binding var viewport:MarkupViewport
    let tool:MarkupKind
    let color:MarkupColor
    let width:Double
    let drawingEnabled:Bool
    var selectSubject:((MarkupPoint)->Void)? = nil
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var points:[MarkupPoint]=[]
    @State private var snapped:MarkupStroke?
    @State private var timer:Task<Void,Never>?
    @State private var token=UUID()
    @State private var anchor:CGPoint?
    @State private var active=false
    @State private var snapUntil=Date.distantPast

    var body:some View {
        GeometryReader { area in
            if let rect=document.cropRect(width:source.width,height:source.height),
               let geometry=MarkupCropGeometry(source:source,rect:rect) {
                let turns=document.quarterTurns
                let odd = !turns.isMultiple(of:2)
                let orientedWidth=CGFloat(odd ? rect.height:rect.width),orientedHeight=CGFloat(odd ? rect.width:rect.height)
                let factor=max(0.001,min(area.size.width/orientedWidth,area.size.height/orientedHeight))
                let croppedSize=CGSize(width:CGFloat(rect.width)*factor,height:CGFloat(rect.height)*factor)
                let fullSize=CGSize(width:CGFloat(source.width)*factor,height:CGFloat(source.height)*factor)
                let offset=CGPoint(x:CGFloat(rect.x)*factor,y:CGFloat(rect.y)*factor)
                ZStack {
                    ZStack {
                        TransparencyGrid()
                        Image(decorative:image,scale:1).resizable().interpolation(.high)
                            .frame(width:fullSize.width,height:fullSize.height)
                            .position(x:fullSize.width/2-offset.x,y:fullSize.height/2-offset.y)
                        Canvas { context,_ in
                            var ctx=context
                            ctx.translateBy(x:-offset.x,y:-offset.y)
                            var marks=document.strokes
                            if let drawn=snapped ?? draft {marks.append(drawn)}
                            for stroke in marks {
                                ctx.stroke(Path(MarkupPainter.path(stroke,size:fullSize)),with:.color(Color(cgColor:MarkupPainter.color(stroke.color))),
                                           style:StrokeStyle(lineWidth:MarkupPainter.lineWidth(stroke,size:fullSize),lineCap:.round,lineJoin:.round))
                            }
                        }.allowsHitTesting(false)
                    }.frame(width:croppedSize.width,height:croppedSize.height).clipped()
                        .scaleEffect(CGFloat(viewport.scale))
                        .rotationEffect(.radians(viewport.angle+Double(turns) * .pi / 2))
                        .position(x:area.size.width*(0.5+viewport.panX),y:area.size.height*(0.5+viewport.panY))
                        .allowsHitTesting(false)
                    MarkupTouchSurface { event in
                        receive(event,area:area.size,size:croppedSize,geometry:geometry,turns:turns)
                    }
                }.frame(width:area.size.width,height:area.size.height).clipped()
                    .onChange(of:area.size){_,_ in cancel()}
                    .onChange(of:rect){_,_ in cancel()}
                    .onChange(of:turns){_,_ in cancel()}
            }
        }.onDisappear {cancel()}
            .onChange(of:phase){_,value in if value != .active {cancel()}}
            .onChange(of:tool){_,_ in cancel()}
            .onChange(of:color){_,_ in cancel()}
            .onChange(of:width){_,_ in cancel()}
            .onChange(of:drawingEnabled){_,_ in cancel()}
    }

    private var draft:MarkupStroke? {
        guard let first=points.first,let last=points.last else {return nil}
        return MarkupStroke(kind:tool,points:tool == .ink ? points:[first,last],color:color,width:width)
    }
    private func point(_ p:CGPoint,area:CGSize,size:CGSize,geometry:MarkupCropGeometry,turns:Int)->MarkupPoint? {
        guard let local=viewport.localPoint(screenX:Double(p.x),screenY:Double(p.y),viewportWidth:Double(area.width),viewportHeight:Double(area.height),
                                            imageWidth:Double(size.width),imageHeight:Double(size.height),contentTurns:turns) else {return nil}
        return geometry.sourcePoint(x:local.x,y:local.y)
    }
    private func receive(_ event:MarkupTouchSurface.Event,area:CGSize,size:CGSize,geometry:MarkupCropGeometry,turns:Int) {
        switch event {
        case .pan(let delta):
            cancel();guard area.width>0,area.height>0 else {return};viewport.pan(dx:Double(delta.x/area.width),dy:Double(delta.y/area.height))
        case .zoom(let factor):cancel();viewport.zoom(by:factor)
        case .rotate(let delta):cancel();viewport.rotate(by:delta)
        case .rotationEnded:
            cancel();var next=viewport;next.snapCardinal()
            if next != viewport {
                snapUntil=Date().addingTimeInterval(reduceMotion ? 0:0.18)
                withAnimation(reduceMotion ? nil:.easeOut(duration:0.18)) {viewport=next}
            }
        case .began(let p):
            cancel()
            if selectSubject != nil {
                if point(p,area:area,size:size,geometry:geometry,turns:turns) != nil {anchor=p;active=true}
                return
            }
            guard drawingEnabled,Date()>=snapUntil,document.strokes.count<MarkupDocument.maximumStrokes,
                           let q=point(p,area:area,size:size,geometry:geometry,turns:turns) else {return}
            points=[q];active=true;anchor=p
        case .moved(let p):
            guard active else {return}
            if selectSubject != nil {
                if let a=anchor,hypot(p.x-a.x,p.y-a.y)>10 {cancel()}
                return
            }
            guard let q=point(p,area:area,size:size,geometry:geometry,turns:turns) else {cancel();return}
            if let a=anchor,hypot(p.x-a.x,p.y-a.y)>6 {
                anchor=p;snapped=nil;timer?.cancel();token=UUID()
                if points.count<MarkupStroke.maximumPoints {points.append(q)}
                else {points[points.count-1]=q}
                if tool == .ink,points.count>=3 {
                    let expected=token,stroke=draft,aspect=Double(source.width)/Double(source.height)
                    timer=Task { @MainActor in
                        try? await Task.sleep(for:.milliseconds(470))
                        guard !Task.isCancelled,active,expected==token else {return}
                        snapped=stroke?.straightened(aspect:aspect)
                    }
                }
            }
        case .ended(let p):
            guard active else {return}
            if let selectSubject {
                let target=point(p,area:area,size:size,geometry:geometry,turns:turns)
                let isTap=anchor.map{hypot(p.x-$0.x,p.y-$0.y)<=10} ?? false
                cancel()
                if isTap,let target {selectSubject(target)}
                return
            }
            guard let q=point(p,area:area,size:size,geometry:geometry,turns:turns) else {cancel();return}
            if let a=anchor,hypot(p.x-a.x,p.y-a.y)>6 {snapped=nil}
            if snapped==nil,points.last != q {
                if points.count<MarkupStroke.maximumPoints {points.append(q)} else {points[points.count-1]=q}
            }
            if let stroke=snapped ?? draft {document.add(stroke)}
            cancel()
        case .cancelled:cancel()
        }
    }
    private func cancel() {timer?.cancel();timer=nil;token=UUID();active=false;points=[];snapped=nil;anchor=nil}
}

/// UIKit gesture recognizers own the simultaneous two-finger stream. Adding a
/// second finger cancels the tentative ink; the tail of a pinch cannot become
/// a new mark. The shared photo retouch touch surface remains untouched.
struct MarkupTouchSurface:UIViewRepresentable {
    enum Event {case began(CGPoint),moved(CGPoint),ended(CGPoint),cancelled,pan(CGPoint),zoom(Double),rotate(Double),rotationEnded}
    let handle:(Event)->Void
    func makeUIView(context:Context)->TouchView {let v=TouchView(frame:.zero);v.handle=handle;return v}
    func updateUIView(_ uiView:TouchView,context:Context){uiView.handle=handle}
    final class TouchView:UIView,UIGestureRecognizerDelegate {
        var handle:((Event)->Void)?
        private weak var ink:UITouch?
        private var navigators:[UIGestureRecognizer]=[]
        override init(frame:CGRect) {
            super.init(frame:frame);isMultipleTouchEnabled=true;isOpaque=false;backgroundColor = .clear
            let pan=UIPanGestureRecognizer(target:self,action:#selector(panned(_:)));pan.minimumNumberOfTouches=2;pan.maximumNumberOfTouches=2
            let pinch=UIPinchGestureRecognizer(target:self,action:#selector(pinched(_:)))
            let rotation=UIRotationGestureRecognizer(target:self,action:#selector(rotated(_:)))
            navigators=[pan,pinch,rotation]
            for gesture in navigators {gesture.delegate=self;gesture.cancelsTouchesInView=true;addGestureRecognizer(gesture)}
        }
        required init?(coder:NSCoder){return nil}
        func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith otherGestureRecognizer:UIGestureRecognizer)->Bool {true}
        private var navigating:Bool {navigators.contains{$0.state == .began || $0.state == .changed}}
        private func cancelInk(){if ink != nil {ink=nil;handle?(.cancelled)}}
        override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent?) {
            let count=event?.allTouches?.filter{$0.phase != .ended && $0.phase != .cancelled}.count ?? touches.count
            guard count==1,!navigating,ink==nil,let touch=touches.first else {cancelInk();return}
            ink=touch;handle?(.began(touch.location(in:self)))
        }
        override func touchesMoved(_ touches:Set<UITouch>,with event:UIEvent?) {
            guard !navigating,(event?.allTouches?.filter{$0.phase != .ended && $0.phase != .cancelled}.count ?? touches.count)==1,
                  let ink,touches.contains(ink) else {cancelInk();return}
            handle?(.moved(ink.location(in:self)))
        }
        override func touchesEnded(_ touches:Set<UITouch>,with event:UIEvent?) {
            guard !navigating,let ink,touches.contains(ink) else {cancelInk();return}
            self.ink=nil;handle?(.ended(ink.location(in:self)))
        }
        override func touchesCancelled(_ touches:Set<UITouch>,with event:UIEvent?){cancelInk()}
        @objc private func panned(_ g:UIPanGestureRecognizer){
            cancelInk();if g.state == .began || g.state == .changed {let p=g.translation(in:self);g.setTranslation(.zero,in:self);handle?(.pan(p))}
        }
        @objc private func pinched(_ g:UIPinchGestureRecognizer){
            cancelInk();if g.state == .began || g.state == .changed {let s=g.scale;g.scale=1;handle?(.zoom(Double(s)))}
        }
        @objc private func rotated(_ g:UIRotationGestureRecognizer){
            cancelInk();if g.state == .began || g.state == .changed {let a=g.rotation;g.rotation=0;handle?(.rotate(Double(a)))}
            else if g.state == .ended {handle?(.rotationEnded)}
        }
    }
}
