// SPDX-License-Identifier: MIT
import SwiftUI
import PhotosUI
import UIKit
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
            selectionBehavior:.ordered,matching:.images,preferredItemEncoding:.current)
            .onChange(of:choosing) { _,_ in openSelection() }
            .onChange(of:picked) { _,_ in openSelection() }
            .fullScreenCover(isPresented:$editing) { FastMarkup(items:batch) }
    }
    private func openSelection() {
        guard !choosing,!picked.isEmpty,!editing else {return}
        batch=Array(picked.prefix(10));picked=[];editing=true
    }
}

struct FastMarkup:View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var index=0
    @State private var owners:[Int:PickerOwnedFile]=[:]
    @State private var documents:[Int:MarkupDocument]=[:]
    @State private var saved:[Int:MarkupDocument]=[:]
    @State private var preview:CGImage?
    @State private var loadedIndex:Int?
    @State private var loading=false
    @State private var saving=false
    @State private var loadingToken=UUID()
    @State private var retry=0
    @State private var notice:String?
    @State private var confirmClose=false
    @State private var tool=MarkupKind.ink
    @State private var color=MarkupColor.pink
    @State private var width=0.012
    private let items:[PhotosPickerItem]
    private let initial:PickerOwnedFile?
    @State private var lab=MarkupLab()

    init(items:[PhotosPickerItem]) { self.items=Array(items.prefix(10));initial=nil }
    init(source:PickerOwnedFile,seed:MarkupDocument?=nil) {
        items=[];initial=source
        if let seed {_documents=State(initialValue:[0:seed])}
    }

    private var count:Int {initial == nil ? items.count : 1}
    private var doc:MarkupDocument {documents[index] ?? MarkupDocument()}
    private var unsaved:[Int] {documents.keys.sorted().filter { i in
        let value=documents[i] ?? MarkupDocument()
        return !value.strokes.isEmpty && saved[i] != value
    }}
    private var documentBinding:Binding<MarkupDocument> {
        let owner=index
        return Binding(get:{documents[owner] ?? MarkupDocument()},set:{documents[owner]=$0})
    }

    var body:some View {
        VStack(spacing:6) {
            header
            if let notice { Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2).padding(.horizontal,12) }
            GeometryReader { area in
                if area.size.width>area.size.height && area.size.width>=560 {
                    HStack(spacing:8) { picture; ScrollView { controls }.frame(width:min(250,area.size.width*0.36)) }
                } else {
                    VStack(spacing:8) { picture; controls }
                }
            }.padding(.horizontal,10)
            navigation
        }.padding(.vertical,6)
            .foregroundStyle(.white).background(palette.ground.ignoresSafeArea())
            .tint(palette.mint).preferredColorScheme(.dark)
            .task(id:"\(index):\(retry)") { await openCurrent() }
            .interactiveDismissDisabled(!unsaved.isEmpty || saving)
            .confirmationDialog("Discard unsaved markup?",isPresented:$confirmClose,titleVisibility:.visible) {
                Button("Discard unsaved edits",role:.destructive){dismiss()}
                Button("Keep editing",role:.cancel){}
            } message: {Text("Originals and saved copies stay intact.")}
    }

    private var header:some View {
        HStack(spacing:4) {
            Button {if unsaved.isEmpty {dismiss()} else {confirmClose=true}} label: {
                Image(systemName:"xmark").frame(width:44,height:44).contentShape(Rectangle())
            }.accessibilityLabel("Close markup").disabled(saving)
            VStack(alignment:.leading,spacing:2) {
                Text("Fast Markup").font(.headline)
                Text("\(index+1) / \(count) · \(unsaved.count) unsaved").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer(minLength:0)
            Button {Task {await save([index])}} label: {
                Text("Save copy").font(.caption.weight(.bold)).padding(.horizontal,10)
                    .frame(minHeight:44).foregroundStyle(palette.ground).background(palette.mint,in:Capsule()).contentShape(Capsule())
            }.disabled(loading || saving || !unsaved.contains(index))
            Menu {
                Text("PNG copies, up to 4096 px. Originals unchanged.")
                Button("Save all marked copies",systemImage:"square.and.arrow.down.on.square") {
                    let jobs=unsaved;Task {await save(jobs)}
                }.disabled(unsaved.isEmpty)
            } label: {Image(systemName:"ellipsis.circle").frame(width:44,height:44).contentShape(Rectangle())}
            .disabled(saving).accessibilityLabel("Markup output options")
        }.buttonStyle(.plain).padding(.horizontal,8)
    }

    @ViewBuilder private var picture:some View {
        if let preview,!loading,loadedIndex==index {
            MarkupSurface(image:preview,document:documentBinding,tool:tool,color:color,width:width)
                .id(index).disabled(saving).allowsHitTesting(!saving)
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
        VStack(spacing:7) {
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
            Text(tool == .ink ? "Draw freely. Hold the endpoint to straighten a clear shape." : "Drag on the picture to place this shape.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack {
                Button {var d=doc;d.undo();documents[index]=d} label: {
                    Label("Undo",systemImage:"arrow.uturn.backward").frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())
                }.disabled(doc.strokes.isEmpty)
                Button {var d=doc;d.redo();documents[index]=d} label: {
                    Label("Redo",systemImage:"arrow.uturn.forward").frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())
                }.disabled(!doc.canRedo)
            }.font(.caption.weight(.semibold)).buttonStyle(.plain)
        }.padding(9).modifier(EditorGlass(radius:16)).disabled(saving || loading || preview==nil)
    }

    private var navigation:some View {
        HStack {
            Button {index-=1} label: {Label("Back",systemImage:"chevron.left").frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())}
                .disabled(index==0 || saving)
            Text(saved[index]==doc && !doc.strokes.isEmpty ? "Saved" : "\(doc.strokes.count) marks")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button {index+=1} label: {Label("Next",systemImage:"chevron.right").labelStyle(.titleAndIcon)
                .frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())}.disabled(index+1>=count || saving)
        }.buttonStyle(.plain).padding(.horizontal,12)
    }

    @MainActor private func openCurrent() async {
        let i=index,token=UUID();loadingToken=token;preview=nil;loadedIndex=nil;loading=true;notice=nil
        defer {if loadingToken==token {loading=false}}
        guard (0..<count).contains(i) else {return}
        do {
            let file:PickerOwnedFile
            if let owned=owners[i] {file=owned}
            else if let initial {file=initial}
            else {
                guard let result=try await items[i].loadTransferable(type:PickedPhoto.self) else {throw MarkupIssue.load}
                file=result.file
            }
            try Task.checkCancellation()
            let image=try await lab.preview(file.url)
            try Task.checkCancellation()
            guard loadingToken==token,index==i else {return}
            owners[i]=file;preview=image;loadedIndex=i
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--angel-markup-demo") {
                // Commit the visible image state before the capture marker.
                // Disappearing cover cancels this view's task and never passes.
                loading=false
                try await Task.sleep(for:.milliseconds(350))
                try Task.checkCancellation()
                guard loadingToken==token,index==i,loadedIndex==i,preview != nil else {return}
                let marker=FileManager.default.temporaryDirectory.appendingPathComponent("angel-markup-ready")
                try Data("ready".utf8).write(to:marker,options:.atomic)
            }
#endif
        } catch {if !Task.isCancelled,loadingToken==token {notice=error.localizedDescription}}
    }

    /// Photos receives new copies only. Process one image at a time; successful
    /// revisions are skipped on subsequent Save All presses.
    @MainActor private func save(_ indices:[Int]) async {
        guard !saving,!loading else {return};saving=true;notice=nil
        defer {saving=false}
        var done=0
        for i in indices {
            guard let file=owners[i],let value=documents[i],!value.strokes.isEmpty,saved[i] != value else {continue}
            do {
                let output=try await lab.export(file.url,document:value)
                defer {try? FileManager.default.removeItem(at:output.deletingLastPathComponent())}
                try await StudioSource.save(output)
                saved[i]=value;done+=1
                notice="Saved \(done) new \(done==1 ? "copy":"copies") · originals unchanged"
            } catch {notice="Saved \(done). Photo \(i+1): "+error.localizedDescription;return}
        }
    }
}

/// Native single-touch event transport. Hold timer belongs to the current
/// source/geometry/stroke, not a simultaneous LongPressGesture.
private struct MarkupSurface:View {
    let image:CGImage
    @Binding var document:MarkupDocument
    let tool:MarkupKind
    let color:MarkupColor
    let width:Double
    @Environment(\.scenePhase) private var phase
    @State private var points:[MarkupPoint]=[]
    @State private var snapped:MarkupStroke?
    @State private var timer:Task<Void,Never>?
    @State private var token=UUID()
    @State private var anchor:CGPoint?
    @State private var active=false

    var body:some View {
        GeometryReader { area in
            let factor=min(area.size.width/CGFloat(image.width),area.size.height/CGFloat(image.height))
            let size=CGSize(width:CGFloat(image.width)*factor,height:CGFloat(image.height)*factor)
            ZStack {
                TransparencyGrid()
                Image(decorative:image,scale:1).resizable().interpolation(.high)
                Canvas { context,_ in
                    var marks=document.strokes
                    if let drawn=snapped ?? draft {marks.append(drawn)}
                    for stroke in marks {
                        context.stroke(Path(MarkupPainter.path(stroke,size:size)),with:.color(Color(cgColor:MarkupPainter.color(stroke.color))),
                                       style:StrokeStyle(lineWidth:MarkupPainter.lineWidth(stroke,size:size),lineCap:.round,lineJoin:.round))
                    }
                }.allowsHitTesting(false)
                RetouchTouchSurface { event in receive(event,size:size) }
            }.frame(width:size.width,height:size.height).clipped()
                .position(x:area.size.width/2,y:area.size.height/2)
                .onChange(of:size){_,_ in cancel()}
        }.onDisappear {cancel()}
            .onChange(of:phase){_,value in if value != .active {cancel()}}
            .onChange(of:tool){_,_ in cancel()}
            .onChange(of:color){_,_ in cancel()}
            .onChange(of:width){_,_ in cancel()}
    }

    private var draft:MarkupStroke? {
        guard let first=points.first,let last=points.last else {return nil}
        return MarkupStroke(kind:tool,points:tool == .ink ? points:[first,last],color:color,width:width)
    }
    private func point(_ p:CGPoint,size:CGSize)->MarkupPoint? {
        guard size.width>0,size.height>0,CGRect(origin:.zero,size:size).contains(p) else {return nil}
        return MarkupPoint(x:p.x/size.width,y:p.y/size.height)
    }
    private func receive(_ event:RetouchTouchSurface.Event,size:CGSize) {
        switch event {
        case .began(let p):
            cancel();guard document.strokes.count<MarkupDocument.maximumStrokes,let q=point(p,size:size) else {return}
            points=[q];active=true;anchor=p
        case .moved(let p):
            guard active else {return}
            guard let q=point(p,size:size) else {cancel();return}
            if let a=anchor,hypot(p.x-a.x,p.y-a.y)>6 {
                anchor=p;snapped=nil;timer?.cancel();token=UUID()
                if points.count<MarkupStroke.maximumPoints {points.append(q)}
                else {points[points.count-1]=q}
                if tool == .ink,points.count>=3 {
                    let expected=token,stroke=draft,aspect=Double(size.width/size.height)
                    timer=Task { @MainActor in
                        try? await Task.sleep(for:.milliseconds(470))
                        guard !Task.isCancelled,active,expected==token else {return}
                        snapped=stroke?.straightened(aspect:aspect)
                    }
                }
            }
        case .ended(let p):
            guard active else {return}
            guard let q=point(p,size:size) else {cancel();return}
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
