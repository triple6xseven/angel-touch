// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Session-only, bounded grayscale mattes of immutable, owned sources.
/// Inference uses the existing Photo Studio Vision adapter. Storing only
/// the compact PNG lets a batch of ten photos be reviewed without ten
/// resident decoder surfaces or ten live Vision observations.
actor QuickPhotoMatteLab {
    private let context = CIContext(options: [
        .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false
    ])
    private let renderer = PhotoRenderer()
    private var files: [URL: PickerOwnedFile] = [:]
    private var supports: [URL: (PixelRect,EditingSize)] = [:]
    private static let limit = 10

    func prepare(_ source: URL) async throws {
        if let file=files[source] {
            if FileManager.default.fileExists(atPath:file.url.path) { return }
            files.removeValue(forKey:source);supports.removeValue(forKey:source)
        }
        guard files.count < Self.limit else { throw Issue.capacity }
        let proxy = try renderer.load(source, maxPixelSize: 1600)
        let detector = try await MagneticCutout(image: proxy)
        try Task.checkCancellation()
        let matte = try await detector.mask(at: [] as [CGPoint])
        try Task.checkCancellation()
        if files[source] == nil { try store(matte, for: source) }
    }

    private func store(_ matte: CIImage, for source: URL) throws {
        guard files.count < Self.limit else { throw Issue.capacity }
        let area = matte.extent
        guard area.origin == .zero, let w = Int(exactly: area.width), let h = Int(exactly: area.height),
              w > 0, h > 0, max(w, h) <= 1600 else { throw Issue.mask }
        // Let Core Image produce the CGImage directly, as Photo Studio
        // does. This preserves orientation; manually relabeling bitmap
        // scanlines as top-left CGImage rows would risk flipped coverage.
        let gray=CGColorSpaceCreateDeviceGray()
        guard let image=context.createCGImage(matte,from:area,format:.L8,colorSpace:gray),
              image.bitsPerComponent==8,image.bitsPerPixel==8,image.width==w,image.height==h,
              let data=image.dataProvider?.data else {throw Issue.mask}
        let stride=image.bytesPerRow
        guard stride>=w,let bytes=CFDataGetBytePtr(data),
              CFDataGetLength(data)>=stride*(h-1)+w else {throw Issue.mask}
        var background=false,foreground=false
        var left=w,top=h,right=0,bottom=0
        for y in 0..<h {
            try Task.checkCancellation()
            for x in 0..<w {
                let value=bytes[y*stride+x]
                background = background || value <= 15
                foreground = foreground || value >= 240
                if value>0 {
                    left=min(left,x);top=min(top,y);right=max(right,x+1);bottom=max(bottom,y+1)
                }
            }
        }
        guard background && foreground, right>left,bottom>top,let size=EditingSize(width:w,height:h) else {throw Issue.mask}
        let support=PixelRect(x:left,y:top,width:right-left,height:bottom-top)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-Quick-Matte-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let owner = PickerOwnedFile(url: folder.appendingPathComponent("matte.png"), directory: folder)
        try renderer.writePNG(image, to: owner.url)
        try Task.checkCancellation()
        files[source] = owner;supports[source]=(support,size)
    }

    func suggestedFrame(source:URL,size:EditingSize,style:QuickPhotoCutout)throws->UnitRegion {
        guard let (support,mask)=supports[source],files[source] != nil,
              let rect=QuickPhotoSubjectFit.rect(support:support,mask:mask,source:size,style:style),
              let region=MarkupCropGeometry(source:size,rect:rect)?.region else {throw Issue.mask}
        return region
    }

    func render(_ original: CGImage, source: URL, style: QuickPhotoCutout) throws -> CGImage {
        guard let file = files[source],
              let reader = CGImageSourceCreateWithURL(file.url as CFURL, nil),
              let mask = CGImageSourceCreateImageAtIndex(reader, 0, nil),
              mask.bitsPerComponent == 8, mask.width > 0, mask.height > 0,
              max(mask.width, mask.height) <= 1600 else { throw Issue.mask }
        // Existing shared PhotoRenderer handles the upright mask alignment,
        // transparency and white morphology outline at preview/output scales.
        // No crop or rotation here: the MarkupDocument owns those coordinates.
        var edit = PhotoEdit()
        edit.backdrop = .clear
        edit.outline = style.outline
        let image = try renderer.render(original, edit: edit, mask: CIImage(cgImage:mask,options:[.colorSpace:NSNull()]))
        guard image.width == original.width, image.height == original.height else { throw Issue.mask }
        return image
    }

    enum Issue: LocalizedError {
        case capacity, mask, fullResolution
        var errorDescription: String? {
            switch self {
            case .capacity: "This quick session is full. Start another batch."
            case .mask: "No usable foreground and background were found. The photo was left unchanged."
            case .fullResolution: "Quick cutout preserves source dimensions up to 4096 pixels per side. Larger sources were left unchanged."
            }
        }
    }

#if DEBUG
    /// Deterministic proof only. No injected mask is used in production.
    func seedForQualification(_ matte: CIImage, source: URL) throws { try store(matte, for: source) }
#endif
}
