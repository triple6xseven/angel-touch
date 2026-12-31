// SPDX-License-Identifier: MIT
import Foundation

/// Frame-local Vision label map reduced to a bounded grid in normalized
/// upright coordinates. Labels are not temporal identities.
public struct SubjectLabelGrid: Equatable, Sendable {
    public static let maximumDimension=192
    public let width:Int
    public let height:Int
    public let labels:[UInt8]

    public init?(width:Int,height:Int,labels:[UInt8]) {
        guard (1...Self.maximumDimension).contains(width),
              (1...Self.maximumDimension).contains(height),labels.count==width*height else{return nil}
        self.width=width;self.height=height;self.labels=labels
    }

    public func select(x:Double,y:Double) -> SubjectObservation? {
        guard x.isFinite,y.isFinite,(0...1).contains(x),(0...1).contains(y) else{return nil}
        let column=min(width-1,Int(x*Double(width))),row=min(height-1,Int(y*Double(height)))
        let label=labels[row*width+column]
        return observation(label:label)
    }

    private func observation(label:UInt8) -> SubjectObservation? {
        guard label != 0 else{return nil}
        var left=width,top=height,right=0,bottom=0,count=0
        var occupancy=[UInt8](repeating:0,count:labels.count)
        for i in labels.indices where labels[i]==label {
            occupancy[i]=1;count += 1
            let x=i%width,y=i/width
            left=min(left,x);right=max(right,x+1);top=min(top,y);bottom=max(bottom,y+1)
        }
        guard count>=4,let region=UnitRegion(x:Double(left)/Double(width),y:Double(top)/Double(height),
          width:min(Double(right-left)/Double(width),1-Double(left)/Double(width)),
          height:min(Double(bottom-top)/Double(height),1-Double(top)/Double(height))) else{return nil}
        return .init(label:label,region:region,coverage:occupancy,width:width,height:height)
    }

    /// Warp the prior selected silhouette using the independently tracked
    /// bounding box, then score all current labels in a single pass. A
    /// confident unique match is necessary, never sufficient for identity.
    /// Missing, merged, or ambiguous regions require review/reselection.
    public func associate(previous:SubjectObservation,predicted:UnitRegion,
                          confidence:Double) -> SubjectObservation? {
        guard confidence.isFinite,confidence>=0.6,
              previous.width==width,previous.height==height else{return nil}
        var counts=[Int](repeating:0,count:256),intersection=counts,predictedCount=0
        let prior=previous.region
        for y in 0..<height {
            let py=(Double(y)+0.5)/Double(height)
            for x in 0..<width {
                let px=(Double(x)+0.5)/Double(width),i=y*width+x
                let l=Int(labels[i]);counts[l]+=1
                guard px>=predicted.x,px<predicted.x+predicted.width,
                      py>=predicted.y,py<predicted.y+predicted.height else{continue}
                let u=prior.x+(px-predicted.x)/predicted.width*prior.width
                let v=prior.y+(py-predicted.y)/predicted.height*prior.height
                let column=min(width-1,max(0,Int(u*Double(width))))
                let row=min(height-1,max(0,Int(v*Double(height))))
                if previous.coverage[row*width+column] != 0 {
                    predictedCount += 1;intersection[l]+=1
                }
            }
        }
        guard predictedCount>=4 else{return nil}
        // Count strong alternative overlaps even when the candidate would
        // fail size admission, so split/merged labels cannot trivially win.
        var candidates:[(label:UInt8,score:Double,ratio:Double)]=[]
        for n in 1...255 where intersection[n]>0 {
            let score=Double(intersection[n])/Double(predictedCount+counts[n]-intersection[n])
            candidates.append((UInt8(n),score,Double(counts[n])/Double(predictedCount)))
        }
        candidates.sort { $0.score>$1.score }
        guard let best=candidates.first,best.score>=0.35,(0.5...1.7).contains(best.ratio),
              candidates.count==1 || best.score-candidates[1].score>=0.15 else{return nil}
        return observation(label:best.label)
    }
}

/// A single previous frame, never a sequence-wide in-memory matte cache.
public struct SubjectObservation:Equatable,Sendable {
    public let label:UInt8
    public let region:UnitRegion
    fileprivate let coverage:[UInt8]
    fileprivate let width:Int
    fileprivate let height:Int
}
