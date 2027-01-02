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

    static func darkHeaderSource() throws -> PickerOwnedFile {
        let fm=FileManager.default, folder=fm.temporaryDirectory.appendingPathComponent("Angel-Header-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let url=folder.appendingPathComponent("Header-fixture.png"),owner=PickerOwnedFile(url:url,directory:folder)
        guard let ctx=CGContext(data:nil,width:300,height:510,bitsPerComponent:8,bytesPerRow:1200,
            space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else {throw Failure(errorDescription:"Cannot create matte fixture")}
        ctx.setFillColor(red:0,green:0,blue:0,alpha:1);ctx.fill(CGRect(x:0,y:0,width:300,height:510))
        ctx.setFillColor(red:34.0/255,green:30.0/255,blue:28.0/255,alpha:1)
        ctx.fill(CGRect(x:0,y:0,width:190,height:374))
        ctx.setFillColor(red:8.0/255,green:8.0/255,blue:8.0/255,alpha:1)
        ctx.fill(CGRect(x:190,y:0,width:110,height:374))
        guard let image=ctx.makeImage() else {throw Failure(errorDescription:"Cannot render matte fixture")}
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
        func pixel(_ x:Int,_ y:Int,in image:CGImage)throws->[Int] {
            guard let p=image.cropping(to:CGRect(x:x,y:y,width:1,height:1)),
                  let ctx=CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue|CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data=ctx.data?.assumingMemoryBound(to:UInt8.self) else {throw Failure(errorDescription:"Markup pixel failed.")}
            ctx.draw(p,in:CGRect(x:0,y:0,width:1,height:1));return withExtendedLifetime(ctx){[Int(data[0]),Int(data[1]),Int(data[2]),Int(data[3])]}
        }
        let line=try pixel(65,30,in:image),arrow=try pixel(180,30,in:image),rectangle=try pixel(29,78,in:image),ellipse=try pixel(174,60,in:image)
        let middle=try pixel(174,78,in:image),corner=try pixel(2,2,in:image)
        guard line[0]>180,line[2]>100,arrow[1]>180,arrow[0]<130,
              rectangle[0]>180,rectangle[1]<100,ellipse[0]>180,ellipse[1]>160,
              middle[0]<95,corner[3]==0,try Data(contentsOf:input.url)==before else {
            throw Failure(errorDescription:"Markup pixels incorrect: line \(line), arrow \(arrow), rect \(rectangle), ellipse \(ellipse), center \(middle), alpha \(corner).")
        }
        guard let region=try await lab.border(input.url) else {throw Failure(errorDescription:"Fixture border not detected.")}
        var cropped=document;cropped.setCrop(region)
        guard let rect=cropped.cropRect(width:240,height:120),rect.x==10,rect.y==12,rect.width==220,rect.height==96 else {
            throw Failure(errorDescription:"Fixture crop was not exact.")
        }
        let cropOutput=try await lab.export(input.url,document:cropped)
        defer {try? FileManager.default.removeItem(at:cropOutput.deletingLastPathComponent())}
        guard let cropReader=CGImageSourceCreateWithURL(cropOutput as CFURL,nil),
              let cropImage=CGImageSourceCreateImageAtIndex(cropReader,0,nil),cropImage.width==220,cropImage.height==96,
              try pixel(55,18,in:cropImage)==line else {throw Failure(errorDescription:"Cropped PNG lost source-space ink.")}
        cropped.rotate(by:1)
        let rotatedOutput=try await lab.export(input.url,document:cropped)
        defer {try? FileManager.default.removeItem(at:rotatedOutput.deletingLastPathComponent())}
        guard let rotatedReader=CGImageSourceCreateWithURL(rotatedOutput as CFURL,nil),
              let rotatedImage=CGImageSourceCreateImageAtIndex(rotatedReader,0,nil),rotatedImage.width==96,rotatedImage.height==220,
              try pixel(77,55,in:rotatedImage)==line,try Data(contentsOf:input.url)==before else {
            throw Failure(errorDescription:"Rotated PNG lost crop or source-space ink.")
        }
        // A real encoded mixed-tone frame with vertical corners. Confirm
        // both independent pixel axes and a retained corner of the content.
        let nestedFolder=FileManager.default.temporaryDirectory.appendingPathComponent("Angel-Nested-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:nestedFolder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:nestedFolder)}
        let nestedURL=nestedFolder.appendingPathComponent("input.png")
        guard let context=CGContext(data:nil,width:160,height:120,bitsPerComponent:8,bytesPerRow:160*4,
            space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else {throw Failure(errorDescription:"Nested frame fixture context")}
        context.setFillColor(red:0,green:0,blue:0,alpha:1);context.fill(CGRect(x:0,y:0,width:160,height:120))
        context.setFillColor(red:1,green:1,blue:1,alpha:1);context.fill(CGRect(x:12,y:0,width:140,height:120))
        context.setFillColor(red:0.25,green:0.47,blue:0.69,alpha:1);context.fill(CGRect(x:12,y:11,width:140,height:102))
        guard let nested=context.makeImage() else {throw Failure(errorDescription:"Nested fixture image")}
        try PhotoRenderer().writePNG(nested,to:nestedURL)
        let nestedBytes=try Data(contentsOf:nestedURL)
        guard let nestedRegion=try await lab.border(nestedURL) else {throw Failure(errorDescription:"Nested matte missed")}
        var nestedDoc=MarkupDocument();nestedDoc.setCrop(nestedRegion)
        guard nestedDoc.cropRect(width:160,height:120)==PixelRect(x:12,y:7,width:140,height:102) else {
            throw Failure(errorDescription:"Nested matte crop incomplete")
        }
        let nestedOutput=try await lab.export(nestedURL,document:nestedDoc)
        defer {try? FileManager.default.removeItem(at:nestedOutput.deletingLastPathComponent())}
        guard let nestedReader=CGImageSourceCreateWithURL(nestedOutput as CFURL,nil),
              let nestedImage=CGImageSourceCreateImageAtIndex(nestedReader,0,nil),nestedImage.width==140,nestedImage.height==102,
              try pixel(0,0,in:nestedImage)==pixel(12,7,in:nested),try Data(contentsOf:nestedURL)==nestedBytes else {
            throw Failure(errorDescription:"Nested matte PNG output incorrect")
        }
        let docs=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        for (src,name) in [(input.url,"Angel-markup-source.png"),(result,"Angel-markup-result.png"),(cropOutput,"Angel-markup-crop.png"),(rotatedOutput,"Angel-markup-rotated.png"),(nestedURL,"Angel-nested-source.png"),(nestedOutput,"Angel-nested-crop.png")] {
            let path=docs.appendingPathComponent(name)
            try? FileManager.default.removeItem(at:path);try FileManager.default.copyItem(at:src,to:path)
        }
        let header=try darkHeaderSource(),headerBytes=try Data(contentsOf:header.url)
        guard let headerCrop=try await lab.border(header.url) else {throw Failure(errorDescription:"Dark header missed")}
        var headerDoc=MarkupDocument();headerDoc.setCrop(headerCrop)
        guard headerDoc.cropRect(width:300,height:510)==PixelRect(x:0,y:136,width:300,height:374) else {
            throw Failure(errorDescription:"Dark header did not preserve the dim content")
        }
        let headerOutput=try await lab.export(header.url,document:headerDoc)
        defer {try? FileManager.default.removeItem(at:headerOutput.deletingLastPathComponent())}
        guard let reader=CGImageSourceCreateWithURL(headerOutput as CFURL,nil),
              let croppedHeader=CGImageSourceCreateImageAtIndex(reader,0,nil),croppedHeader.width==300,croppedHeader.height==374,
              try Data(contentsOf:header.url)==headerBytes else {throw Failure(errorDescription:"Dark header export failed")}
        let quickPhoto=try await QuickPhotoQualification.qualify()
        return "PIXELSNAP_DIM_HEADER_V1: actual 300×510 PNG with 136px black header, dim content and full-width 300×374 output, original bytes retained. | " + "MARKUP_PNG_V1: actual 240×120 source and PNG, line/arrow/rectangle/ellipse pixel witnesses, clear corner, empty shape center, original bytes intact. MARKUP_CROP_V2: exact 220×96 crop, 96×220 rotated PNG, source-space ink and original bytes retained. PIXELSNAP_NESTED_V2: actual 160×120 mixed-tone source, 140×102 output, source corner pixel and source bytes verified." + " | " + quickPhoto
    }
}
#endif
