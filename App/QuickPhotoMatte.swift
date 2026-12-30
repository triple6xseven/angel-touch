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
    private struct Key: Hashable {
        let source: URL
        let subject: QuickPhotoSubject
    }
    private var files: [Key: PickerOwnedFile] = [:]
    private var supports: [Key: (PixelRect,EditingSize)] = [:]
    // Preserve all accepted history mattes. Never evict a recipe that Undo
    // or an already approved Save may still reference; refuse new selections
    // once their independently reserved budget is exhausted.
    private static let allLimit = 10
    private static let selectedLimit = 20
    private var currentDetector: (URL, MagneticCutout)?
    private var preparing = false

    private func hasRoom(_ key: Key) -> Bool {
        let allCount = files.keys.filter { $0.subject == .all }.count
        return key.subject == .all ? allCount < Self.allLimit : files.count - allCount < Self.selectedLimit
    }

    func prepare(_ source: URL, subject: QuickPhotoSubject = .all) async throws {
        let key = Key(source:source,subject:subject)
        if let file=files[key] {
            if FileManager.default.fileExists(atPath:file.url.path) { return }
            // An accepted recipe must not be silently reconstructed with a
            // different model result after its stored matte disappears.
            throw Issue.mask
        }
        guard !preparing,hasRoom(key) else { throw Issue.capacity }
        preparing = true
        defer { preparing = false }
        let detector: MagneticCutout
        if let currentDetector, currentDetector.0 == source {
            detector = currentDetector.1
        } else {
            currentDetector = nil
            let proxy = try renderer.load(source, maxPixelSize: 1600)
            detector = try await MagneticCutout(image: proxy)
            try Task.checkCancellation()
            currentDetector = (source,detector)
        }
        let points: [CGPoint]
        switch subject {
        case .all: points = []
        case .point(let p): points = [CGPoint(x:p.x,y:p.y)]
        }
        let matte = try await detector.mask(at: points)
        try Task.checkCancellation()
        try store(matte, for: key)
    }

    private func store(_ matte: CIImage, for key: Key) throws {
        guard files[key] == nil, hasRoom(key) else { throw Issue.capacity }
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
        files[key] = owner;supports[key]=(support,size)
    }

    func suggestedFrame(source:URL,size:EditingSize,style:QuickPhotoCutout,subject:QuickPhotoSubject = .all)throws->UnitRegion {
        let key = Key(source:source,subject:subject)
        guard let (support,mask)=supports[key],files[key] != nil,
              let rect=QuickPhotoSubjectFit.rect(support:support,mask:mask,source:size,style:style),
              let region=MarkupCropGeometry(source:size,rect:rect)?.region else {throw Issue.mask}
        return region
    }

    func render(_ original: CGImage, source: URL, style: QuickPhotoCutout, subject: QuickPhotoSubject = .all) throws -> CGImage {
        guard let file = files[Key(source:source,subject:subject)],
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
    func seedForQualification(_ matte: CIImage, source: URL, subject: QuickPhotoSubject = .all) throws { try store(matte, for: Key(source:source,subject:subject)) }
#endif
}
