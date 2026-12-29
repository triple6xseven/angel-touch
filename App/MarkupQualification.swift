#if DEBUG
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

@MainActor
enum MarkupQualification {
    private struct Failure:LocalizedError {let errorDescription:String?}
    static func document() -> MarkupDocument {
        var value=MarkupDocument()
        let examples:[(MarkupKind,MarkupColor,Double,Double,Double,Double)]=[
            (.line,.pink,0.12,0.25,0.43,0.25),
            (.arrow,.mint,0.55,0.25,0.90,0.25),
            (.rectangle,.red,0.12,0.50,0.42,0.80),
            (.ellipse,.yellow,0.55,0.50,0.90,0.80)
        ]
        for (kind,color,x,y,a,b) in examples {
            if let p=MarkupPoint(x:x,y:y),let q=MarkupPoint(x:a,y:b),
               let mark=MarkupStroke(kind:kind,points:[p,q],color:color,width:0.035) {value.add(mark)}
        }
        return value
    }

    static func source()throws->PickerOwnedFile {
        let fm=FileManager.default,folder=fm.temporaryDirectory.appendingPathComponent("Angel-Photo-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let url=folder.appendingPathComponent("Markup-fixture.png")
        let owner=PickerOwnedFile(url:url,directory:folder)
        guard let ctx=CGContext(data:nil,width:240,height:120,bitsPerComponent:8,bytesPerRow:240*4,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else {throw Failure(errorDescription:"Cannot make markup fixture.")}
        ctx.clear(CGRect(x:0,y:0,width:240,height:120))
        ctx.setFillColor(red:0.22,green:0.22,blue:0.22,alpha:1)
        ctx.fill(CGRect(x:10,y:12,width:220,height:96))
        ctx.setFillColor(red:0.17,green:0.42,blue:0.82,alpha:1)
        ctx.fill(CGRect(x:14,y:90,width:22,height:14))
        guard let image=ctx.makeImage() else {throw Failure(errorDescription:"Cannot render markup fixture.")}
        try PhotoRenderer().writePNG(image,to:url)
        return owner
    }

    static func qualify()async throws->String {
        let input=try source(),document=document(),before=try Data(contentsOf: input.url)
        let lab=MarkupLab()
        let result=try await lab.export(input.url,document:document)
        defer {try? FileManager.default.removeItem(at:result.deletingLastPathComponent())}
        guard let source=CGImageSourceCreateWithURL(result as CFURL,nil),
              let image=CGImageSourceCreateImageAtIndex(source,0,nil),image.width==240,image.height==120 else {
            throw Failure(errorDescription:"Markup PNG dimensions changed.")
        }
        func pixel(_ x:Int,_ y:Int)throws->[Int] {
            guard let p=image.cropping(to:CGRect(x:x,y:y,width:1,height:1)),
                  let ctx=CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue|CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data=ctx.data?.assumingMemoryBound(to:UInt8.self) else {throw Failure(errorDescription:"Markup pixel failed.")}
            ctx.draw(p,in:CGRect(x:0,y:0,width:1,height:1));return withExtendedLifetime(ctx){[Int(data[0]),Int(data[1]),Int(data[2]),Int(data[3])]}
        }
        let line=try pixel(65,30),arrow=try pixel(180,30),rectangle=try pixel(29,78),ellipse=try pixel(174,60)
        let middle=try pixel(174,78),corner=try pixel(2,2)
        guard line[0]>180,line[2]>100,arrow[1]>180,arrow[0]<130,
              rectangle[0]>180,rectangle[1]<100,ellipse[0]>180,ellipse[1]>160,
              middle[0]<95,corner[3]==0,try Data(contentsOf:input.url)==before else {
            throw Failure(errorDescription:"Markup pixels incorrect: line \(line), arrow \(arrow), rect \(rectangle), ellipse \(ellipse), center \(middle), alpha \(corner).")
        }
        let docs=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        for (src,name) in [(input.url,"Angel-markup-source.png"),(result,"Angel-markup-result.png")] {
            let path=docs.appendingPathComponent(name)
            try? FileManager.default.removeItem(at:path);try FileManager.default.copyItem(at:src,to:path)
        }
        return "MARKUP_PNG_V1: actual 240×120 source and PNG, line/arrow/rectangle/ellipse pixel witnesses, clear corner, empty shape center, original bytes intact."
    }
}
#endif
