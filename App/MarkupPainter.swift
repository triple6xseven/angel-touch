// SPDX-License-Identifier: MIT
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Foundation
import EditingCore

/// Same path construction and width in both the SwiftUI canvas and actual
/// output. Top-left upright coordinates; use only the fitted image rectangle.
enum MarkupPainter {
    static func color(_ color:MarkupColor)->CGColor {
        let rgb:(CGFloat,CGFloat,CGFloat)
        switch color {
        case .pink:rgb=(1,0.28,0.63)
        case .mint:rgb=(0.24,1,0.70)
        case .red:rgb=(1,0.12,0.19)
        case .yellow:rgb=(1,0.86,0.14)
        case .white:rgb=(1,1,1)
        case .black:rgb=(0,0,0)
        }
        return CGColor(red:rgb.0,green:rgb.1,blue:rgb.2,alpha:1)
    }
    static func lineWidth(_ stroke:MarkupStroke,size:CGSize)->CGFloat {
        CGFloat(stroke.width)*min(size.width,size.height)
    }
    static func path(_ stroke:MarkupStroke,size:CGSize)->CGPath {
        let result=CGMutablePath()
        func mapped(_ p:MarkupPoint)->CGPoint { CGPoint(x:p.x*size.width,y:p.y*size.height) }
        let a=mapped(stroke.points[0]),b=mapped(stroke.points[stroke.points.count-1])
        switch stroke.kind {
        case .ink:
            result.move(to:a)
            if stroke.points.count==1 { result.addLine(to:CGPoint(x:a.x+0.01,y:a.y)) }
            else { for p in stroke.points.dropFirst(){result.addLine(to:mapped(p))} }
        case .line,.arrow:
            result.move(to:a);result.addLine(to:b)
            if stroke.kind == .arrow {
                let dx=b.x-a.x,dy=b.y-a.y,len=hypot(dx,dy)
                if len>0 {
                    let head=min(len*0.42,max(lineWidth(stroke,size:size)*4,min(size.width,size.height)*0.036))
                    let ux=dx/len,uy=dy/len
                    let left=CGPoint(x:b.x-head*ux-head*0.52*uy,y:b.y-head*uy+head*0.52*ux)
                    let right=CGPoint(x:b.x-head*ux+head*0.52*uy,y:b.y-head*uy-head*0.52*ux)
                    result.move(to:left);result.addLine(to:b);result.addLine(to:right)
                }
            }
        case .rectangle,.ellipse:
            let rect=CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(b.x-a.x),height:abs(b.y-a.y))
            if stroke.kind == .rectangle { result.addRect(rect) } else { result.addEllipse(in:rect) }
        }
        return result
    }

    static func projection(_ geometry: PhotoMarkupGeometry, factor: CGFloat = 1) -> CGAffineTransform {
        CGAffineTransform(a: CGFloat(geometry.a) * factor, b: CGFloat(geometry.b) * factor,
                          c: CGFloat(geometry.c) * factor, d: CGFloat(geometry.d) * factor,
                          tx: CGFloat(geometry.tx) * factor, ty: CGFloat(geometry.ty) * factor)
    }

    /// Add source-anchored marks only after the actual photo graph has
    /// composed cutout, background, grading and framing. Same operation for
    /// preview and export, with no full-size source overlay allocation.
    static func renderStudio(_ image: CGImage, strokes: [MarkupStroke],
                             geometry: PhotoMarkupGeometry) throws -> CGImage {
        guard !strokes.isEmpty else { return image }
        guard strokes.count <= MarkupDocument.maximumStrokes,
              image.width == geometry.crop.width, image.height == geometry.crop.height,
              max(image.width, image.height) <= 4096,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw MarkupIssue.render }
        let output = CGSize(width: image.width, height: image.height)
        let source = CGSize(width: geometry.width, height: geometry.height)
        ctx.setBlendMode(.copy); ctx.draw(image, in: CGRect(origin: .zero, size: output))
        ctx.setBlendMode(.normal)
        ctx.translateBy(x: 0, y: output.height); ctx.scaleBy(x: 1, y: -1)
        ctx.concatenate(projection(geometry))
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        for stroke in strokes {
            try Task.checkCancellation()
            ctx.setStrokeColor(color(stroke.color))
            ctx.setLineWidth(lineWidth(stroke, size: source))
            ctx.addPath(path(stroke, size: source))
            ctx.strokePath()
        }
        guard let rendered = ctx.makeImage() else { throw MarkupIssue.render }
        return rendered
    }

    /// The original decoder is read-only and upright. Preserve alpha outside
    /// markup; cap dimensions through the existing ImageIO decoder.
    static func render(_ image:CGImage,document:MarkupDocument,preserveColorSpace:Bool = false,
                       cutoutPrepared:Bool = false) throws -> CGImage {
        // A missing model result must not silently produce the original.
        guard document.cutout == nil || cutoutPrepared else { throw QuickPhotoMatteLab.Issue.mask }
        guard image.width>0,image.height>0,max(image.width,image.height)<=4096,
              let space=preserveColorSpace ? image.colorSpace : CGColorSpace(name:CGColorSpace.sRGB),
              let ctx=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,
                                bytesPerRow:image.width*4,space:space,
                                bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw MarkupIssue.render }
        let size=CGSize(width:image.width,height:image.height)
        ctx.setBlendMode(.copy);ctx.draw(image,in:CGRect(origin:.zero,size:size))
        ctx.setBlendMode(.normal)
        ctx.translateBy(x:0,y:size.height);ctx.scaleBy(x:1,y:-1)
        ctx.setLineCap(.round);ctx.setLineJoin(.round)
        for stroke in document.strokes {
            try Task.checkCancellation()
            ctx.setStrokeColor(color(stroke.color));ctx.setLineWidth(lineWidth(stroke,size:size))
            ctx.addPath(path(stroke,size:size));ctx.strokePath()
        }
        guard let output=ctx.makeImage(),
              let rect=document.cropRect(width:image.width,height:image.height),
              let cropped=output.cropping(to:CGRect(x:rect.x,y:rect.y,width:rect.width,height:rect.height)) else { throw MarkupIssue.render }
        if document.quarterTurns == 0 { return cropped }
        // Cardinal orientation only: no arbitrary-angle interpolation or
        // implicit crop during a viewing gesture.
        let orientations:[CGImagePropertyOrientation]=[.up,.right,.down,.left]
        let upright=CIImage(cgImage:cropped).oriented(orientations[document.quarterTurns])
        let ci=CIContext(options:[.cacheIntermediates:false])
        guard let rotated=ci.createCGImage(upright,from:upright.extent,format:.RGBA8,colorSpace:space) else { throw MarkupIssue.render }
        return rotated
    }
}

enum MarkupIssue:LocalizedError, Equatable {
    case load, render, exactCrop
    var errorDescription:String? {
        switch self {
        case .load: "This photo is unavailable. Try again or move to the next."
        case .render: "Couldn't prepare the marked PNG."
        case .exactCrop: "Full-resolution border detection is unavailable for this photo. Adjust the frame manually."
        }
    }
}

/// Serial off-main decoder/encoder, no ten-image bitmap cache.
actor MarkupLab {
    private let renderer=PhotoRenderer()
    private let matteLab=QuickPhotoMatteLab()
    struct Preview: Sendable { let image: CGImage; let source: EditingSize }
    func preview(_ url:URL) throws -> Preview {
        let image=try renderer.load(url,maxPixelSize:1280)
        guard let metadata=renderer.uprightDimensions(url),
              metadata.width <= CGFloat(Int.max/4),metadata.height <= CGFloat(Int.max/4),
              let size=EditingSize(width:Int(metadata.width),height:Int(metadata.height)) else { throw MarkupIssue.load }
        return Preview(image:image,source:size)
    }
    func border(_ url:URL) throws -> UnitRegion? {
        try autoreleasepool {
            let full=try renderer.load(url,maxPixelSize:4096)
            guard let actual=renderer.uprightDimensions(url),actual.width==CGFloat(full.width),actual.height==CGFloat(full.height),
                  let size=EditingSize(width:full.width,height:full.height) else { throw MarkupIssue.exactCrop }
            let result=try MediaAnalysis.detect(full,allowColoredBorders:true)
            try Task.checkCancellation()
            guard result.didCrop,let rect=result.rect else { return nil }
            return MarkupCropGeometry(source:size,rect:rect)?.region
        }
    }
    func prepareCutout(_ url:URL,subject:QuickPhotoSubject = .all) async throws {
        guard let size=renderer.uprightDimensions(url),max(size.width,size.height)<=4096 else {
            throw QuickPhotoMatteLab.Issue.fullResolution
        }
        try await matteLab.prepare(url,subject:subject)
    }
    func subjectFrame(_ url:URL,size:EditingSize,style:QuickPhotoCutout,subject:QuickPhotoSubject = .all) async throws -> UnitRegion {
        try await matteLab.suggestedFrame(source:url,size:size,style:style,subject:subject)
    }
    func cutoutPreview(_ image:CGImage,url:URL,style:QuickPhotoCutout,subject:QuickPhotoSubject = .all) async throws -> CGImage {
        try await matteLab.render(image,source:url,style:style,subject:subject)
    }
#if DEBUG
    func seedCutoutForQualification(_ matte:CIImage,url:URL,subject:QuickPhotoSubject = .all) async throws {
        try await matteLab.seedForQualification(matte,source:url,subject:subject)
    }
#endif
    func export(_ url:URL,document:MarkupDocument) async throws -> URL {
        let full=try renderer.load(url,maxPixelSize:4096)
        let prepared:CGImage
        if let style=document.cutout {
            guard let exact=renderer.uprightDimensions(url),exact.width==CGFloat(full.width),exact.height==CGFloat(full.height) else {
                throw QuickPhotoMatteLab.Issue.fullResolution
            }
            prepared=try await matteLab.render(full,source:url,style:style,subject:document.subject)
        } else { prepared=full }
        let edited=try MarkupPainter.render(prepared,document:document,cutoutPrepared:document.cutout != nil)
        let fm=FileManager.default, folder=fm.temporaryDirectory.appendingPathComponent("Angel-Photo-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let target=folder.appendingPathComponent("Angel-Markup.png")
        do {
            try renderer.writePNG(edited,to:target)
            guard let decoder=CGImageSourceCreateWithURL(target as CFURL,nil),
                  let verified=CGImageSourceCreateImageAtIndex(decoder,0,[kCGImageSourceShouldCache:false] as CFDictionary),
                  verified.width==edited.width,verified.height==edited.height else {throw MarkupIssue.render}
            try Task.checkCancellation()
            return target
        } catch {try? fm.removeItem(at:folder);throw error}
    }
}
