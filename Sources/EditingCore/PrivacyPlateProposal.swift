// SPDX-License-Identifier: MIT
import Foundation

/// Encoded pixels remain the mask coordinate system. OCR may inspect a
/// cardinally rotated view of them, but its proposal is mapped back.
public enum PrivacyPlateOrientation: Sendable, CaseIterable {
    case up, right, down, left

    public static func cardinal(a: Double, b: Double, c: Double, d: Double) -> Self? {
        let values = [a,b,c,d]
        guard values.allSatisfy(\.isFinite) else { return nil }
        let choices: [(Self,[Double])] = [
            (.up,[1,0,0,1]), (.right,[0,1,-1,0]),
            (.down,[-1,0,0,-1]), (.left,[0,-1,1,0])
        ]
        return choices.first { _, expected in
            zip(values,expected).allSatisfy { abs($0.0-$0.1) < 0.001 }
        }?.0
    }

    public func orientedSize(_ raw: EditingSize) -> EditingSize {
        switch self {
        case .up, .down: raw
        case .right, .left: EditingSize(width:raw.height,height:raw.width)!
        }
    }

    public func rawRegion(_ oriented: UnitRegion) -> UnitRegion? {
        let r = oriented
        switch self {
        case .up: return r
        case .right: return Self.clipped(x:r.y,y:1-r.x-r.width,width:r.height,height:r.width)
        case .down: return Self.clipped(x:1-r.x-r.width,y:1-r.y-r.height,width:r.width,height:r.height)
        case .left: return Self.clipped(x:1-r.y-r.height,y:r.x,width:r.height,height:r.width)
        }
    }

    fileprivate static func clipped(x: Double,y: Double,width: Double,height: Double) -> UnitRegion? {
        let left=max(0,x),top=max(0,y),right=min(1,x+width),bottom=min(1,y+height)
        return UnitRegion(x:left,y:top,width:min(1-left,right-left),height:min(1-top,bottom-top))
    }
}

/// A conservative text-shaped suggestion, not a number plate identity or
/// a guarantee that a plate exists. The recognized string is never stored
/// in a proposal, project, log, or exported receipt.
public struct PrivacyPlateProposal: Equatable, Sendable {
    public let region: UnitRegion
    public let confidence: Double
}

public enum PrivacyPlateEvidence {
    public static let maximumObservations=128
    public static let maximumProposals=5

    public static func propose(text: String, confidence: Double, textRegion: UnitRegion,
                               rawSize: EditingSize, orientation: PrivacyPlateOrientation) -> PrivacyPlateProposal? {
        guard confidence.isFinite,(0.75...1).contains(confidence),
              text.utf8.count<=24 else { return nil }
        // Mixed ASCII text is a conservative starting point, not a
        // jurisdiction-specific registration validator. No text repair,
        // OCR substitutions, or inference about the vehicle's owner.
        var letters=0,digits=0,separators=0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 65...90,97...122: letters+=1
            case 48...57: digits+=1
            case 32,45: separators+=1
            default: return nil
            }
        }
        guard letters>=2,digits>=2,(4...10).contains(letters+digits),separators<=2 else{return nil}
        let size=orientation.orientedSize(rawSize),r=textRegion
        let w=r.width*Double(size.width),h=r.height*Double(size.height)
        guard h>=12,w>=42,(2...8).contains(w/h),r.width<=0.7,r.height<=0.25 else{return nil}
        // Retain margins around the observed glyphs, then clip to the
        // visible raw source. No guessing at invisible/off-screen pixels.
        guard let padded=PrivacyPlateOrientation.clipped(x:r.x-r.width*0.18,y:r.y-r.height*0.65,
              width:r.width*1.36,height:r.height*2.30),
              let raw=orientation.rawRegion(padded),raw.width>=0.03,raw.height>=0.03 else{return nil}
        return .init(region:raw,confidence:confidence)
    }

    public static func ranked(_ proposals: [PrivacyPlateProposal]) -> [PrivacyPlateProposal] {
        guard proposals.count<=maximumObservations else{return []}
        let ordered=proposals.sorted { a,b in
            if a.confidence != b.confidence {return a.confidence>b.confidence}
            if a.region.y != b.region.y {return a.region.y<b.region.y}
            if a.region.x != b.region.x {return a.region.x<b.region.x}
            if a.region.width != b.region.width {return a.region.width>b.region.width}
            return a.region.height>b.region.height
        }
        var result:[PrivacyPlateProposal]=[]
        for item in ordered {
            guard !result.contains(where:{ overlap($0.region,item.region)>=0.5 }) else{continue}
            result.append(item)
            if result.count==maximumProposals {break}
        }
        return result
    }

    private static func overlap(_ a: UnitRegion,_ b: UnitRegion)->Double {
        let w=max(0,min(a.x+a.width,b.x+b.width)-max(a.x,b.x))
        let h=max(0,min(a.y+a.height,b.y+b.height)-max(a.y,b.y))
        let area=w*h
        return area/(a.width*a.height+b.width*b.height-area)
    }
}
