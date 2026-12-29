// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import CoreGraphics
import ImageIO
@preconcurrency import AVFoundation
@preconcurrency import Vision
import EditingCore

/// One bounded, local OCR pass on the same raw frame shown to the user.
/// Only numbers of observations and region geometry leave this adapter.
enum PrivacyPlateOCR {
    static let maximumDimension=1024
    struct Scan: Sendable {
        let proposals:[PrivacyPlateProposal]
        let recognizedCount:Int
    }
    enum Issue: LocalizedError {
        case noFrame, orientation, unavailable, tooMuchText
        var errorDescription:String? {
            switch self {
            case .noFrame: "A suitable raw source frame could not be decoded."
            case .orientation: "This source orientation needs a manually selected privacy region."
            case .unavailable: "Local plate suggestions are unavailable. Choose the region manually."
            case .tooMuchText: "Too much text in this frame. Choose the region manually."
            }
        }
    }

    @MainActor static func orientation(for request:PrivacyMaskRequest) async throws -> PrivacyPlateOrientation {
        if request.asset.kind == .image { return .up } // ImageIO upright still
        let url=try MediaPipeline.mediaURL(for:request.asset)
        let asset=AVURLAsset(url:url)
        guard let track=try await asset.loadTracks(withMediaType:.video).first else{throw Issue.noFrame}
        let t=try await track.load(.preferredTransform)
        guard let orientation=PrivacyPlateOrientation.cardinal(a:Double(t.a),b:Double(t.b),c:Double(t.c),d:Double(t.d)) else{throw Issue.orientation}
        return orientation
    }

    private static func visionOrientation(_ orientation:PrivacyPlateOrientation)->CGImagePropertyOrientation {
        switch orientation {
        case .up: .up
        case .right: .right
        case .down: .down
        case .left: .left
        }
    }

    static func scan(_ image:CGImage,orientation:PrivacyPlateOrientation) async throws -> Scan {
        guard max(image.width,image.height)<=maximumDimension,
              let size=EditingSize(width:image.width,height:image.height) else{throw Issue.noFrame}
        let worker=Task.detached(priority:.userInitiated) { () async throws -> Scan in
            let request=VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.automaticallyDetectsLanguage = false
            request.minimumTextHeight = 0.012
            guard let english=try request.supportedRecognitionLanguages().first(where:{$0.lowercased().hasPrefix("en")})
            else{throw Issue.unavailable}
            request.recognitionLanguages=[english]
            return try await withTaskCancellationHandler(operation:{
                try Task.checkCancellation()
                return try autoreleasepool {
                    let handler=VNImageRequestHandler(cgImage:image,orientation:visionOrientation(orientation),options:[:])
                    do {try handler.perform([request])}
                    catch {try Task.checkCancellation();throw Issue.unavailable}
                    try Task.checkCancellation()
                    let observations=request.results ?? []
                    guard observations.count<=PrivacyPlateEvidence.maximumObservations else{throw Issue.tooMuchText}
                    var proposals:[PrivacyPlateProposal]=[]
                    var recognized=0
                    for observation in observations {
                        try Task.checkCancellation()
                        guard let text=observation.topCandidates(1).first else{continue}
                        recognized+=1
                        let r=observation.boundingBox
                        let x=max(0,Double(r.minX)),y=max(0,1-Double(r.maxY))
                        let right=min(1,Double(r.maxX)),bottom=min(1,1-Double(r.minY))
                        guard let region=UnitRegion(x:x,y:y,width:min(1-x,right-x),height:min(1-y,bottom-y)),
                              let proposal=PrivacyPlateEvidence.propose(text:text.string,confidence:Double(text.confidence),
                                  textRegion:region,rawSize:size,orientation:orientation) else{continue}
                        proposals.append(proposal)
                    }
                    return Scan(proposals:PrivacyPlateEvidence.ranked(proposals),recognizedCount:recognized)
                }
            },onCancel:{request.cancel()})
        }
        return try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
    }
}
