import SwiftUI
import EditingCore

struct FastCropReviewRequest: Identifiable {
    let batch:FastCropBatch
    let start:UUID
    let id=UUID()
}

/// The comparison is read-only and owns just one bounded pair at a time.
/// No additional provider requests or automatic saving occur in this review.
struct FastCropReviewPanel: View {
    @Environment(\.editorPalette) private var palette
    @ObservedObject var queue:FastCropController
    let request:FastCropReviewRequest
    let close:()->Void
    @State private var selected:UUID
    @State private var preview:FastCropReviewFrame?
    @State private var failed:UUID?
    @State private var mode:Display = .comparison
    private enum Display:String,CaseIterable { case before="Original",after="Cropped",comparison="Compare" }

    init(queue:FastCropController,request:FastCropReviewRequest,close:@escaping ()->Void) {
        self.queue=queue;self.request=request;self.close=close
        _selected=State(initialValue:request.start)
    }

    private var item:FastCropBatch.Item? { request.batch.items.first {$0.id==selected} }
    private var frame:FastCropReviewFrame? { preview?.id == selected ? preview : nil }
    private var ordinal:Int { (request.batch.items.firstIndex {$0.id==selected} ?? 0)+1 }
    private var reviewOrdinal:Int { (request.batch.reviewableIDs.firstIndex(of:selected) ?? 0)+1 }

    var body:some View {
        NavigationStack {
            VStack(spacing:10) {
                HStack {
                    VStack(alignment:.leading,spacing:3) {
                        Text("Review photo \(ordinal)").font(.headline)
                        if let item,let w=item.sourceWidth,let h=item.sourceHeight,let crop=item.crop {
                            Text("\(w)×\(h) → \(crop.width)×\(crop.height)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        } else { Text("Original only").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength:8)
                    Text("\(reviewOrdinal) / \(request.batch.reviewableIDs.count)").font(.subheadline.monospacedDigit())
                }
                Group {
                    if item?.crop != nil {
                        Picker("Review display",selection:$mode) {
                            ForEach(Display.allCases,id:\.self) { value in Text(LocalizedStringKey(value.rawValue)).tag(value) }
                        }.pickerStyle(.segmented)
                    } else {
                        Text("Original only").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                }.frame(minHeight:40)
                GeometryReader { area in
                    if let frame {
                        if let after=frame.cropped,mode == .comparison {
                            let horizontal=area.size.width>=area.size.height
                            let layout=horizontal ? AnyLayout(HStackLayout(spacing:8)) : AnyLayout(VStackLayout(spacing:8))
                            let w=max(1,horizontal ? (area.size.width-8)/2 : area.size.width)
                            let h=max(1,horizontal ? area.size.height : (area.size.height-8)/2)
                            layout {
                                picture(frame.original,title:"Original",id:"original").frame(width:w,height:h)
                                picture(after,title:"Cropped",id:"cropped").frame(width:w,height:h)
                            }.frame(maxWidth:.infinity,maxHeight:.infinity)
                        } else {
                            let showAfter=mode == .after && frame.cropped != nil
                            picture(showAfter ? (frame.cropped ?? frame.original) : frame.original,
                                    title:showAfter ? "Cropped" : "Original",id:showAfter ? "cropped" : "original")
                                .frame(width:area.size.width,height:area.size.height)
                        }
                    } else if failed==selected {
                        VStack(spacing:8) {
                            Image(systemName:"photo.badge.exclamationmark").font(.title2)
                            Text("Preview unavailable for this local photo").font(.subheadline).multilineTextAlignment(.center)
                        }.foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
                    } else {
                        ProgressView("Preparing preview").frame(maxWidth:.infinity,maxHeight:.infinity)
                    }
                }.clipped()
                // The layout is not a single accessibility control. Keep the
                // two individually labeled pictures discoverable without a
                // competing identifier inherited from the stage container.
                HStack(spacing:10) {
                    navigation(-1,label:"Previous photo",symbol:"chevron.left")
                    Spacer(minLength:0)
                    navigation(1,label:"Next photo",symbol:"chevron.right")
                }
                if request.batch.readyIDs.contains(selected) {
                    let rowID=selected
                    let included=queue.selectedCopyIDs.contains(rowID)
                    Button {
                        guard selected==rowID else {return}
                        queue.setCopyIncluded(!included,id:rowID,expected:request.batch)
                    } label: {
                        HStack {
                            Text("Include in copy save")
                            Spacer()
                            Image(systemName:included ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(included ? palette.lavender : Color.secondary)
                        }.frame(minHeight:44).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(!queue.canReview)
                        .accessibilityLabel("Include in copy save")
                        .accessibilityValue(Text(included ? String(localized:"Included") : String(localized:"Excluded")))
                        .accessibilityAddTraits(included ? .isSelected : [])
                        .accessibilityIdentifier("fastcrop.review.include")
                } else {
                    Color.clear.frame(height:44).accessibilityHidden(true)
                }
                Text("Review only. Originals and saved copies are unchanged.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }.padding(12)
                .background(palette.ground.ignoresSafeArea())
                .navigationTitle("Review crops").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done",action:close).accessibilityIdentifier("fastcrop.review.close") } }
        }
        .task(id:selected) { await load(selected) }
        .onChange(of:queue.batch) { _,value in if value != request.batch { close() } }
        .onChange(of:queue.canReview) { _,value in if !value { close() } }
    }

    private func picture(_ image:CGImage,title:LocalizedStringKey,id:String)->some View {
        VStack(spacing:4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            GeometryReader { stage in
                Image(decorative:image,scale:1).resizable().interpolation(.high).scaledToFit()
                    .frame(width:stage.size.width,height:stage.size.height)
            }
        }.padding(6).background(palette.raised,in:RoundedRectangle(cornerRadius:12)).clipped()
            .accessibilityElement(children:.ignore).accessibilityLabel(Text(title)).accessibilityIdentifier("fastcrop.review.image."+id)
    }

    private func navigation(_ direction:Int,label:LocalizedStringKey,symbol:String)->some View {
        Button {
            guard let next=request.batch.reviewNeighbor(of:selected,direction:direction) else { return }
            preview=nil;failed=nil;selected=next
        } label: { Label(label,systemImage:symbol).frame(minHeight:44).frame(maxWidth:.infinity) }
            .buttonStyle(.bordered).disabled(request.batch.reviewNeighbor(of:selected,direction:direction)==nil)
            .accessibilityIdentifier(direction<0 ? "fastcrop.review.previous" : "fastcrop.review.next")
    }

    @MainActor private func load(_ id:UUID) async {
        guard !Task.isCancelled,id==selected else { return }
        preview=nil;failed=nil
        do {
            let result=try await queue.review(id,expected:request.batch)
            try Task.checkCancellation()
            guard id==selected else { return }
            preview=result
        } catch is CancellationError {} catch {
            if !Task.isCancelled,id==selected { failed=id }
        }
    }
}
