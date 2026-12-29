import SwiftUI
import CoreGraphics
import EditingCore

/// The entire raw image is fitted before drawing coordinates are mapped.
/// The drag layer exists only in explicit Draw mode so ordinary scrolling
/// and review buttons do not become accidental privacy edits.
struct PrivacyRegionCanvas:View {
    @Environment(\.editorPalette) private var palette
    let image:CGImage
    let region:UnitRegion
    let proposals:[PrivacyPlateProposal]
    let drawing:Bool
    let selected:(Int)->Void
    let drawn:(UnitRegion)->Void
    @State private var draft:UnitRegion?

    var body:some View {
        GeometryReader { area in
            let aspect=CGFloat(image.width)/CGFloat(max(1,image.height))
            let w=min(area.size.width,area.size.height*aspect)
            let h=w/aspect
            if w>0,h>0 {
                let size=CGSize(width:w,height:h)
                ZStack {
                    Image(decorative:image,scale:1).resizable().frame(width:w,height:h)
                    if !drawing {
                        ForEach(proposals.indices,id:\.self) { i in
                            let box=proposals[i].region
                            outline(box,size:size,color:.white.opacity(0.65),dashed:true)
                            if w>=44,h>=44 {
                                let bounds=rect(box,size:size)
                                Button {selected(i)} label:{
                                    Text("\(i+1)").font(.caption.weight(.bold)).foregroundStyle(palette.ground)
                                        .frame(width:24,height:24).background(palette.mint,in:Circle())
                                        .frame(width:44,height:44).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                    .position(x:min(w-22,max(22,bounds.midX)),y:min(h-22,max(22,bounds.minY)))
                                    .accessibilityLabel(Text("Region \(i+1)"))
                            }
                        }
                    }
                    outline(draft ?? region,size:size,color:palette.mint,dashed:drawing)
                    if drawing {
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance:3,coordinateSpace:.local)
                                .onChanged {value in draft=selection(value,size:size)}
                                .onEnded {value in
                                    let chosen=selection(value,size:size);draft=nil
                                    if let chosen {drawn(chosen)}
                                })
                            .accessibilityHidden(true)
                    }
                }
                .frame(width:w,height:h)
                .clipShape(RoundedRectangle(cornerRadius:12))
                .position(x:area.size.width/2,y:area.size.height/2)
            }
        }
        .frame(height:240)
        .onChange(of:drawing) {_,_ in draft=nil}
        .onDisappear {draft=nil}
    }

    private func selection(_ value:DragGesture.Value,size:CGSize)->UnitRegion? {
        guard size.width>0,size.height>0 else{return nil}
        return PrivacyRegionDrawing.region(startX:Double(value.startLocation.x/size.width),
                                           startY:Double(value.startLocation.y/size.height),
                                           endX:Double(value.location.x/size.width),
                                           endY:Double(value.location.y/size.height))
    }
    private func rect(_ r:UnitRegion,size:CGSize)->CGRect {
        CGRect(x:r.x*size.width,y:r.y*size.height,width:r.width*size.width,height:r.height*size.height)
    }
    private func outline(_ r:UnitRegion,size:CGSize,color:Color,dashed:Bool)->some View {
        let box=rect(r,size:size)
        return Rectangle().strokeBorder(color,style:StrokeStyle(lineWidth:2,dash:dashed ? [5,3]:[]))
            .frame(width:box.width,height:box.height).position(x:box.midX,y:box.midY)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
