// SPDX-License-Identifier: MIT
import Foundation

/// Source identity is supplied by the native staged-file verifier, not by the
/// planner. Geometry is upright, square pixel, display-oriented top-left.
public struct SmartReframeSource: Codable, Equatable, Sendable {
    public let assetID: UUID
    public let fileIdentity, orientation, evidenceEngine: String
    public let evidenceVersion:Int
    public let width, height: Int
    public let startTick, durationTicks: Int64
    public init(assetID: UUID, fileIdentity: String, orientation: String,
                width: Int, height: Int, startTick: Int64, durationTicks: Int64,
                evidenceEngine:String="author-supplied-v1",evidenceVersion:Int=1) {
        self.assetID=assetID;self.fileIdentity=fileIdentity;self.orientation=orientation
        self.evidenceEngine=evidenceEngine;self.evidenceVersion=evidenceVersion
        self.width=width;self.height=height;self.startTick=startTick;self.durationTicks=durationTicks
    }
    public var range: Range<Int64>? {
        let (end,overflow)=startTick.addingReportingOverflow(durationTicks)
        guard !overflow,startTick>=0,durationTicks>0,durationTicks<=540_000,
              (1...16384).contains(width),(1...16384).contains(height),
              !fileIdentity.isEmpty,fileIdentity.utf8.count<=128,
              !orientation.isEmpty,orientation.utf8.count<=64,
              evidenceVersion==1,!evidenceEngine.isEmpty,evidenceEngine.utf8.count<=96 else{return nil}
        return startTick..<end
    }
    public var size:EditingSize? {EditingSize(width:width,height:height)}
}

/// Native observations retain the actual rational presentation timestamp.
/// A source tick is a projection to the existing 600Hz project clock, not a
/// claim that the detector ran at the requested sampling time.
public struct SmartReframePTS: Codable, Equatable, Sendable {
    public let value:Int64
    public let timescale:Int32
    public init(value:Int64,timescale:Int32){self.value=value;self.timescale=timescale}
    public var tick:Int64? {
        guard value>=0,timescale>0 else{return nil}
        let (v,overflow)=value.multipliedReportingOverflow(by:Int64(Project.timescale))
        return overflow ? nil:v/Int64(timescale)
    }
}

public struct SmartReframeCandidate: Codable, Equatable, Sendable {
    public enum Kind:String,Codable,Sendable {case face,person,saliency}
    public let region:UnitRegion
    public let kind:Kind
    public let confidence:Double
    public init(region:UnitRegion,kind:Kind,confidence:Double) {self.region=region;self.kind=kind;self.confidence=confidence}
    fileprivate var valid:Bool {confidence.isFinite && (0...1).contains(confidence)}
    /// Same admission rule for native detector fallback and the planner.
    public var isEligible:Bool {valid && confidence>=0.60}
}

/// Keep the native detector adapter and planner consistent without a Vision
/// dependency. Detector confidence is a threshold, not semantic certainty.
public enum SmartReframeDetectorPolicy {
    public static func needsFallback(after candidates:[SmartReframeCandidate])->Bool {
        !candidates.contains(where:{$0.isEligible})
    }
    /// Protect all simultaneous qualifying faces inside a candidate inset.
    /// The envelope is order-invariant and does not establish webcam identity.
    public static func insetFaceEnvelope(in region:UnitRegion,candidates:[SmartReframeCandidate])->UnitRegion? {
        let faces=candidates.filter{$0.kind == .face && $0.isEligible && SmartReframePlan.contains(region,$0.region)}
        guard let first=faces.first?.region else{return nil}
        var left=first.x,top=first.y,right=first.x+first.width,bottom=first.y+first.height
        for face in faces.dropFirst() {
            let r=face.region
            left=min(left,r.x);top=min(top,r.y);right=max(right,r.x+r.width);bottom=max(bottom,r.y+r.height)
        }
        guard let envelope=UnitRegion(x:left,y:top,width:min(1-left,right-left),height:min(1-top,bottom-top)),
              SmartReframePlan.contains(region,envelope) else{return nil}
        return envelope
    }
}

/// Pixel evidence of a possible inset; neither a rectangle nor a face proves
/// that it is a webcam. Motion values are normalized observed differences.
public struct SmartReframeInset: Codable, Equatable, Sendable {
    public let region,face:UnitRegion
    public let rectangleConfidence:Double
    public let localChange,outsideChange:Double?
    public init(region:UnitRegion,face:UnitRegion,rectangleConfidence:Double,localChange:Double?,outsideChange:Double?) {
        self.region=region;self.face=face;self.rectangleConfidence=rectangleConfidence
        self.localChange=localChange;self.outsideChange=outsideChange
    }
    fileprivate var valid:Bool {
        rectangleConfidence.isFinite && (0...1).contains(rectangleConfidence) &&
        [localChange,outsideChange].compactMap{$0}.allSatisfy{$0.isFinite && (0...1).contains($0)}
    }
}

public struct SmartReframeObservation: Codable, Equatable, Sendable {
    public let pts:SmartReframePTS
    public let candidates:[SmartReframeCandidate]
    public let insets:[SmartReframeInset]
    /// True for a missing sampled interval or measured possible transition.
    /// No inferred identity/interpolation may cross this bracket.
    public let discontinuityBefore:Bool
    public init(pts:SmartReframePTS,candidates:[SmartReframeCandidate],insets:[SmartReframeInset]=[],discontinuityBefore:Bool=false) {
        self.pts=pts;self.candidates=candidates;self.insets=insets;self.discontinuityBefore=discontinuityBefore
    }
    private enum CodingKeys:String,CodingKey{case pts,candidates,insets,discontinuityBefore}
    public init(from decoder:Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        func bounded<T:Decodable>(_ type:T.Type,_ key:CodingKeys,_ limit:Int)throws->[T]{
            var input=try c.nestedUnkeyedContainer(forKey:key),values:[T]=[]
            if let count=input.count,count>limit{throw DecodingError.dataCorruptedError(in:input,debugDescription:"Observation budget")}
            while !input.isAtEnd {
                guard values.count<limit else{throw DecodingError.dataCorruptedError(in:input,debugDescription:"Observation budget")}
                values.append(try input.decode(type))
            }
            return values
        }
        self.init(pts:try c.decode(SmartReframePTS.self,forKey:.pts),
                  candidates:try bounded(SmartReframeCandidate.self,.candidates,8),
                  insets:try bounded(SmartReframeInset.self,.insets,6),
                  discontinuityBefore:try c.decode(Bool.self,forKey:.discontinuityBefore))
    }
}

/// A bounded native seek schedule. The first seek anchors the selected
/// source boundary; the last of multiple bins anchors the exclusive end
/// minus one tick. Interior seeks use bin midpoints. Requested ticks are
/// never observations and must be checked against the actual decoded PTS.
public enum SmartReframeSampling {
    public struct Window: Equatable,Sendable {
        public let startTick,endTick,requestedTick:Int64
        public var toleranceBefore:Int64{min(90,requestedTick-startTick)}
        public var toleranceAfter:Int64{min(90,endTick-requestedTick-1)}
    }
    public static let maximumDuration:Int64=72_000
    public static func windows(startTick:Int64,durationTicks:Int64)->[Window]? {
        let (_,overflow)=startTick.addingReportingOverflow(durationTicks)
        guard !overflow,startTick>=0,durationTicks>0,durationTicks<=maximumDuration else{return nil}
        let count=min(SmartReframePlan.maximumObservations,max(1,Int((durationTicks+299)/300)))
        return (0..<count).map{i in
            let lo=startTick+durationTicks*Int64(i)/Int64(count)
            let hi=startTick+durationTicks*Int64(i+1)/Int64(count)
            return Window(startTick:lo,endTick:hi,requestedTick:i==0 ? lo:i==count-1 ? hi-1:lo+(hi-lo)/2)
        }
    }
}

public struct SmartReframePlan: Codable, Equatable, Sendable {
    public enum Reason:String,Codable,Sendable {
        case observed, deadZone, interpolated, held, ambiguous, lost, unavailable, discontinuity, outsideSafeCrop, manual
    }
    public struct Key:Codable,Equatable,Sendable {
        public let tick:Int64
        /// nil is explicit full-source fit (bars possible), not a guessed crop.
        public let crop:UnitRegion?
        public let protectedRegion:UnitRegion?
        public let reason:Reason
        public let breakBefore:Bool
        fileprivate init(tick:Int64,crop:UnitRegion?,protectedRegion:UnitRegion?,reason:Reason,breakBefore:Bool=false) {
            self.tick=tick;self.crop=crop;self.protectedRegion=protectedRegion;self.reason=reason;self.breakBefore=breakBefore
        }
    }
    public struct ReactionSuggestion:Codable,Equatable,Sendable {
        public let region:UnitRegion
        /// Envelope of all measured faces in the qualifying interval.
        public let face:UnitRegion
        public let observationTicks:[Int64]
        /// Human-only decision. This never establishes webcam provenance.
        public var requiresConfirmation:Bool {true}
    }
    public enum GraphProposal:Equatable,Sendable {
        case preserveFullFrame
        case editable(layout:ClipVisualLayout,motion:ClipMotion?)
        case needsReview
    }
    public static let formatVersion=1
    public static let maximumEncodedBytes=2*1024*1024
    public static let maximumObservations=240
    public static let maximumKeys=maximumObservations*2+2
    public static let maximumGap:Int64=720
    public let version:Int
    public let source:SmartReframeSource
    public let revision:UUID
    public let observations:[SmartReframeObservation]
    public let keys:[Key]
    public let reaction:ReactionSuggestion?
    public let dismissedReaction:Bool

    private init(source:SmartReframeSource,revision:UUID=UUID(),observations:[SmartReframeObservation],keys:[Key],reaction:ReactionSuggestion?,dismissedReaction:Bool=false) {
        self.version=Self.formatVersion;self.source=source;self.revision=revision;self.observations=observations;self.keys=keys
        self.reaction=reaction;self.dismissedReaction=dismissedReaction
    }

    private enum CodingKeys:String,CodingKey {case version,source,revision,observations,keys,reaction,dismissedReaction}
    public init(from decoder:Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        guard try c.decode(Int.self,forKey:.version)==Self.formatVersion else {
            throw DecodingError.dataCorruptedError(forKey:.version,in:c,debugDescription:"Unsupported Smart Reframe review version")
        }
        let source=try c.decode(SmartReframeSource.self,forKey:.source)
        let revision=try c.decode(UUID.self,forKey:.revision)
        var evidence=try c.nestedUnkeyedContainer(forKey:.observations),observations:[SmartReframeObservation]=[]
        if let n=evidence.count,n>Self.maximumObservations{throw DecodingError.dataCorruptedError(in:evidence,debugDescription:"Evidence budget")}
        while !evidence.isAtEnd {
            guard observations.count<Self.maximumObservations else{throw DecodingError.dataCorruptedError(in:evidence,debugDescription:"Evidence budget")}
            observations.append(try evidence.decode(SmartReframeObservation.self))
        }
        var input=try c.nestedUnkeyedContainer(forKey:.keys)
        var keys:[Key]=[]
        if let n=input.count,n>Self.maximumKeys {throw DecodingError.dataCorruptedError(in:input,debugDescription:"Reframe budget")}
        while !input.isAtEnd {
            guard keys.count<Self.maximumKeys else{throw DecodingError.dataCorruptedError(in:input,debugDescription:"Reframe budget")}
            keys.append(try input.decode(Key.self))
        }
        let reaction=try c.decodeIfPresent(ReactionSuggestion.self,forKey:.reaction)
        let dismissed=try c.decode(Bool.self,forKey:.dismissedReaction)
        self.init(source:source,revision:revision,observations:observations,keys:keys,reaction:reaction,dismissedReaction:dismissed)
        guard isValid,matchesRetainedEvidence() else {
            throw DecodingError.dataCorruptedError(forKey:.keys,in:c,debugDescription:"Invalid or inconsistent reframe evidence")
        }
    }

    /// Compare restored automatic claims to the planner's deterministic
    /// reconstruction of the retained source evidence. Manual choices may
    /// replace an automatic tick or add a new tick but never erase its source
    /// observation. This is separate from isValid: make uses only that
    /// structural validator, so reconstruction cannot recurse into decoding.
    private func matchesRetainedEvidence()->Bool {
        guard let canonical=Self.make(source:source,observations:observations,epoch:revision),
              reaction==(dismissedReaction ? nil:canonical.reaction) else{return false}
        let automatic=Dictionary(uniqueKeysWithValues:canonical.keys.map{($0.tick,$0)})
        let restored=Dictionary(uniqueKeysWithValues:keys.map{($0.tick,$0)})
        guard canonical.keys.allSatisfy({restored[$0.tick] != nil}) else{return false}
        func equivalent(_ a:UnitRegion?,_ b:UnitRegion?)->Bool {
            switch (a,b) {
            case (nil,nil):return true
            case let (a?,b?):
                // Permit only negligible cross-device floating roundoff,
                // never a materially moved viewport or removed protection.
                return abs(a.x-b.x)<=1e-10 && abs(a.y-b.y)<=1e-10 &&
                    abs(a.width-b.width)<=1e-10 && abs(a.height-b.height)<=1e-10
            default:return false
            }
        }
        for key in keys {
            if key.reason == .manual {
                guard key.breakBefore,key.protectedRegion==nil else{return false}
            } else {
                guard let expected=automatic[key.tick],key.reason==expected.reason,key.breakBefore==expected.breakBefore,
                      equivalent(key.crop,expected.crop),equivalent(key.protectedRegion,expected.protectedRegion) else{return false}
            }
        }
        return true
    }

    /// Review-store entry point: bound input bytes before decoding any JSON.
    public static func decodeBounded(_ data:Data)throws->Self {
        guard data.count<=maximumEncodedBytes else {
            throw DecodingError.dataCorrupted(.init(codingPath:[],debugDescription:"Smart Reframe review byte budget"))
        }
        return try JSONDecoder().decode(Self.self,from:data)
    }
    public func encodeBounded()throws->Data {
        let data=try JSONEncoder().encode(self)
        guard isValid,matchesRetainedEvidence(),data.count<=Self.maximumEncodedBytes else {
            throw EncodingError.invalidValue(self,.init(codingPath:[],debugDescription:"Invalid or oversized Smart Reframe review"))
        }
        return data
    }

    /// The graph is never authored as a side effect of scanning. A restored
    /// plan must pass the same budget/geometry/identity checks as a fresh one.
    public var isValid:Bool {
        guard let range=source.range,(1...Self.maximumKeys).contains(keys.count),
              keys.first?.tick==range.lowerBound,keys.allSatisfy({range.contains($0.tick)}),
              zip(keys,keys.dropFirst()).allSatisfy({$0.0.tick<$0.1.tick}) else{return false}
        guard keys.allSatisfy({ key in
            if let crop=key.crop {
                guard Self.isPortrait(crop,source:source) else{return false}
                if let subject=key.protectedRegion,!Self.contains(crop,subject){return false}
            }
            return key.crop != nil || key.protectedRegion == nil
        }) else{return false}
        guard observations.count<=Self.maximumObservations else{return false}
        var prior:Int64?
        for observation in observations {
            guard let tick=observation.pts.tick,range.contains(tick),prior.map({$0<tick}) ?? true,
                  observation.candidates.count<=8,observation.insets.count<=6,
                  observation.candidates.allSatisfy(\.valid),observation.insets.allSatisfy(\.valid) else{return false}
            prior=tick
        }
        if let reaction {
            guard !dismissedReaction,reaction==Self.possibleReaction(observations),(3...Self.maximumObservations).contains(reaction.observationTicks.count),
                  reaction.observationTicks.allSatisfy({range.contains($0)}),
                  zip(reaction.observationTicks,reaction.observationTicks.dropFirst()).allSatisfy({$0.0<$0.1}),
                  Self.contains(reaction.region,reaction.face) else{return false}
        }
        return true
    }

    public static func contains(_ outer:UnitRegion,_ inner:UnitRegion,tolerance:Double=1e-8)->Bool {
        inner.x>=outer.x-tolerance && inner.y>=outer.y-tolerance &&
        inner.x+inner.width<=outer.x+outer.width+tolerance &&
        inner.y+inner.height<=outer.y+outer.height+tolerance
    }
    public static func isPortrait(_ region:UnitRegion,source:SmartReframeSource)->Bool {
        source.range != nil && abs(region.width*Double(source.width)/(region.height*Double(source.height))-9.0/16)<=1e-8
    }
    private static func union(_ a:UnitRegion,_ b:UnitRegion)->UnitRegion {
        let x=min(a.x,b.x),y=min(a.y,b.y),r=max(a.x+a.width,b.x+b.width),t=max(a.y+a.height,b.y+b.height)
        return UnitRegion(x:x,y:y,width:min(1-x,r-x),height:min(1-y,t-y)) ?? .full
    }
    private static func iou(_ a:UnitRegion,_ b:UnitRegion)->Double {
        let w=max(0,min(a.x+a.width,b.x+b.width)-max(a.x,b.x))
        let h=max(0,min(a.y+a.height,b.y+b.height)-max(a.y,b.y))
        let overlap=w*h
        return overlap/max(1e-12,a.width*a.height+b.width*b.height-overlap)
    }
    private static func padded(_ r:UnitRegion)->UnitRegion {
        let dx=r.width*0.10,dy=r.height*0.10
        let x=max(0,r.x-dx),y=max(0,r.y-dy)
        return UnitRegion(x:x,y:y,width:min(1-x,r.x+r.width+dx-x),height:min(1-y,r.y+r.height+dy-y)) ?? r
    }
    private static func footprint(_ source:SmartReframeSource)->(Double,Double) {
        let q=(9.0/16)*Double(source.height)/Double(source.width)
        return (min(1,q),min(1,1/q))
    }
    private static func crop(for subject:UnitRegion,source:SmartReframeSource,previous:UnitRegion?,elapsed:Double)->UnitRegion? {
        let (w0,h0)=footprint(source)
        let allowedZoom=min(1.45,w0/subject.width,h0/subject.height)
        guard allowedZoom>=1 else{return nil}
        let previousZoom=previous.map{w0/$0.width} ?? allowedZoom
        // Smooth zoom-in; widen immediately if necessary to keep an observed
        // target. If containment and reachable pan disagree, abandon crop.
        let z=min(allowedZoom,previousZoom*exp(0.35*max(0,elapsed)))
        let w=w0/z,h=h0/z
        func center(_ lo:Double,_ hi:Double,_ s:Double,_ previous:Double?)->Double? {
            var a=max(s/2,hi-s/2), b=min(1-s/2,lo+s/2)
            guard a<=b+1e-9 else{return nil}
            if let old=previous {
                let travel=s*0.8*max(0,elapsed)
                a=max(a,old-travel);b=min(b,old+travel)
                guard a<=b+1e-9 else{return nil}
                // The center stays exactly where it is inside the feasible
                // band: observed jitter does not cause a camera move.
                return min(b,max(a,old))
            }
            return min(b,max(a,(lo+hi)/2))
        }
        guard let x=center(subject.x,subject.x+subject.width,w,previous.map{$0.x+$0.width/2}),
              let y=center(subject.y,subject.y+subject.height,h,previous.map{$0.y+$0.height/2}) else{return nil}
        // Clamp tiny roundoff at the source edge, not the subject.
        let left=min(1-w,max(0,x-w/2)),top=min(1-h,max(0,y-h/2))
        guard let result=UnitRegion(x:left,y:top,width:w,height:h),contains(result,subject) else{return nil}
        return result
    }

    public static func make(source:SmartReframeSource,observations:[SmartReframeObservation],epoch:UUID=UUID())->Self? {
        guard let range=source.range,observations.count<=maximumObservations else{return nil}
        var lastTick:Int64?=nil
        for observation in observations {
            guard let t=observation.pts.tick,range.contains(t),lastTick.map({$0<t}) ?? true,
                  observation.candidates.count<=8,observation.insets.count<=6,
                  observation.candidates.allSatisfy(\.valid),observation.insets.allSatisfy(\.valid) else{return nil}
            lastTick=t
        }
        var keys:[Key]=[],previousCrop:UnitRegion?,previousSubject:UnitRegion?,priorTick:Int64?
        func append(_ key:Key) {
            if keys.last?.tick==key.tick{keys[keys.count-1]=key}else{keys.append(key)}
        }
        append(.init(tick:range.lowerBound,crop:nil,protectedRegion:nil,reason:.unavailable))
        for observation in observations {
            guard let t=observation.pts.tick else{return nil}
            let gap=priorTick.map{t-$0>maximumGap} ?? false
            let broken=gap || observation.discontinuityBefore
            if broken {
                if let priorTick,priorTick+1<t {
                    append(.init(tick:gap ? min(t-1,priorTick+maximumGap):priorTick+1,crop:nil,protectedRegion:nil,reason:.discontinuity,breakBefore:true))
                }
                previousCrop=nil;previousSubject=nil
            }
            let eligible=observation.candidates.filter(\.isEligible)
            let kind:SmartReframeCandidate.Kind? = eligible.contains(where:{$0.kind == .face}) ? .face :
                eligible.contains(where:{$0.kind == .person}) ? .person : eligible.isEmpty ? nil:.saliency
            let same=eligible.filter{$0.kind==kind}
            guard let highest=same.map(\.confidence).max() else {
                append(.init(tick:t,crop:nil,protectedRegion:nil,reason:.lost,breakBefore:true))
                previousCrop=nil;previousSubject=nil;priorTick=t;continue
            }
            let comparable=same.filter{$0.confidence>=highest-0.12}
            // Comparable distant subjects are both protected. Deterministic
            // union is not a fabricated winner or a semantic track identity.
            let combined=comparable.dropFirst().reduce(comparable[0].region){union($0,$1.region)}
            let subject=padded(combined)
            let identityBreak=previousSubject.map{iou($0,combined)<0.05 &&
                hypot(($0.x+$0.width/2)-(combined.x+combined.width/2),($0.y+$0.height/2)-(combined.y+combined.height/2))>0.22} ?? false
            if identityBreak && !broken {
                // In the same shot a distant new object is not proof of
                // continuity. Abstain rather than teleport to a challenger.
                append(.init(tick:t,crop:nil,protectedRegion:nil,reason:.ambiguous,breakBefore:true))
                previousCrop=nil;previousSubject=nil;priorTick=t;continue
            }
            let elapsed=Double(t-(priorTick ?? t))/Double(Project.timescale)
            if let crop=crop(for:subject,source:source,previous:previousCrop,elapsed:elapsed) {
                append(.init(tick:t,crop:crop,protectedRegion:subject,reason:previousCrop==crop ? .deadZone:.observed,breakBefore:broken || identityBreak))
                previousCrop=crop;previousSubject=combined
            } else {
                append(.init(tick:t,crop:nil,protectedRegion:nil,reason:comparable.count>1 ? .ambiguous:.outsideSafeCrop,breakBefore:true))
                previousCrop=nil;previousSubject=nil
            }
            priorTick=t
        }
        if let last=priorTick,range.upperBound-1-last>maximumGap {
            append(.init(tick:last+maximumGap,crop:nil,protectedRegion:nil,reason:.unavailable,breakBefore:true))
        }
        let reaction=possibleReaction(observations)
        let plan=Self(source:source,revision:epoch,observations:observations,keys:keys,reaction:reaction)
        return plan.isValid ? plan:nil
    }

    /// Require distinct native observations in a continuous shot. A static
    /// logo/face or global movement alone cannot pass. Still only a possible
    /// reaction inset; a human must choose and review the actual crop.
    private static func possibleReaction(_ observations:[SmartReframeObservation])->ReactionSuggestion? {
        struct Track {var first:SmartReframeInset;var last:SmartReframeInset;var protectedFace:UnitRegion;var ticks:[Int64];var differential:Int;var outside:Bool}
        var tracks:[Track]=[],completed:[Track]=[],last:Int64?
        for observation in observations {
            guard let tick=observation.pts.tick else{continue}
            if observation.discontinuityBefore || (last.map{tick-$0>maximumGap} ?? false) {completed+=tracks;tracks=[]}
            let candidates=observation.insets.filter{inset in
                let area=inset.region.width*inset.region.height
                return inset.rectangleConfidence>=0.70 && area>=0.015 && area<=0.30 && contains(inset.region,inset.face) &&
                    inset.face.width<inset.region.width && inset.face.height<inset.region.height
            }
            var next:[Track]=[],used=Set<Int>()
            for inset in candidates {
                let possible=tracks.indices.filter{!used.contains($0) && iou(tracks[$0].first.region,inset.region)>=0.85}
                let delta=(inset.localChange ?? 0)-(inset.outsideChange ?? 0)
                let independent=inset.localChange != nil && inset.outsideChange != nil && delta>=0.07
                let activity=(inset.outsideChange ?? 0)>=0.025
                if possible.count==1,let i=possible.first {
                    var track=tracks[i];used.insert(i);track.last=inset;track.protectedFace=union(track.protectedFace,inset.face);track.ticks.append(tick);track.differential += independent ? 1:0;track.outside = track.outside || activity;next.append(track)
                } else{next.append(.init(first:inset,last:inset,protectedFace:inset.face,ticks:[tick],differential:independent ? 1:0,outside:activity))}
            }
            // Only a continuous supported interval can create a suggestion.
            // Ended tracks are retained as candidates, never carried into a new shot.
            completed += tracks.indices.filter{!used.contains($0)}.map{tracks[$0]}
            tracks=next;last=tick
        }
        completed+=tracks
        let qualifying=completed.filter{$0.ticks.count>=3 && ($0.ticks.last!-$0.ticks.first!)>=600 && $0.differential>=2 && $0.outside}
        guard qualifying.count==1,let track=qualifying.first,
              contains(track.last.region,track.protectedFace) else{return nil}
        return .init(region:track.last.region,face:track.protectedFace,observationTicks:track.ticks)
    }

    public func decision(atSourceTick tick:Int64)->Key? {
        guard let range=source.range,range.contains(tick),!keys.isEmpty else{return nil}
        return sample(tick)
    }
    private func sample(_ tick:Int64)->Key {
        var lo=0,hi=keys.count
        while hi-lo>1 {let i=(lo+hi)/2;if keys[i].tick<=tick{lo=i}else{hi=i}}
        let a=keys[lo]
        if tick==a.tick{return a}
        func held()->Key{.init(tick:tick,crop:a.crop,protectedRegion:nil,reason:a.crop==nil ? a.reason:.held)}
        guard hi<keys.count else{return held()}
        let b=keys[hi]
        guard !b.breakBefore,b.tick-a.tick<=Self.maximumGap,let ac=a.crop,let bc=b.crop else{return held()}
        let f=Double(tick-a.tick)/Double(b.tick-a.tick)
        func mix(_ x:Double,_ y:Double)->Double{x+(y-x)*f}
        let region=UnitRegion(x:mix(ac.x,bc.x),y:mix(ac.y,bc.y),width:mix(ac.width,bc.width),height:mix(ac.height,bc.height))
        // Interpolated samples are proposed geometry, not new detections.
        return .init(tick:tick,crop:region,protectedRegion:nil,reason:region==nil ? .unavailable:.interpolated)
    }
    public func decision(clip:Clip,timelineTick:Int64,currentSource:SmartReframeSource)->Key? {
        guard currentSource==source,clip.assetID==source.assetID,
              let tick=clip.timeMap?.sourceSample(atTimelineTick:timelineTick) else{return nil}
        return decision(atSourceTick:tick)
    }

    /// Manual edits are revision-checked. Reanalysis never overwrites them,
    /// including an explicit full-frame choice or dismissed inset.
    public func editing(tick:Int64,crop:UnitRegion?,expectedRevision:UUID)->Self? {
        guard isValid,expectedRevision==revision,source.range?.contains(tick)==true,
              crop.map({Self.isPortrait($0,source:source)}) ?? true else{return nil}
        var edited=keys.filter{$0.tick != tick}
        edited.append(.init(tick:tick,crop:crop,protectedRegion:nil,reason:.manual,breakBefore:true))
        edited.sort{$0.tick<$1.tick}
        let next=Self(source:source,observations:observations,keys:edited,reaction:reaction,dismissedReaction:dismissedReaction)
        return next.isValid ? next:nil
    }
    public func dismissingReaction(expectedRevision:UUID)->Self? {
        guard isValid,expectedRevision==revision else{return nil}
        return .init(source:source,observations:observations,keys:keys,reaction:nil,dismissedReaction:true)
    }
    public func replacingAutomatic(with new:Self,expectedRevision:UUID)->Self? {
        guard isValid,new.isValid,revision==expectedRevision,source==new.source,
              !dismissedReaction,!keys.contains(where:{$0.reason == .manual}) else{return nil}
        return .init(source:source,observations:new.observations,keys:new.keys,reaction:new.reaction)
    }

    /// Existing MultiView is static and fills both cells. Never assume that
    /// primary .full actually stays visible. User supplies protected region
    /// and explicitly confirms; canvas change is a host decision.
    public func confirmedReaction(primary:UnitRegion,secondary:UnitRegion,protectedPrimary:UnitRegion,
                                  protectedSecondary:UnitRegion,canvas:EditingSize,cameraFraction:Double,
                                  expectedRevision:UUID,clip:Clip,currentSource:SmartReframeSource,
                                  allowUnobservedManualRange:Bool=false)->ClipVisualLayout? {
        guard isValid,currentSource==source,revision==expectedRevision,!dismissedReaction,clip.assetID==source.assetID,
              clip.motion==nil,clip.visualLayout==nil,!clip.reversed,canvas.width<=16384,canvas.height<=16384,canvas.width*16==canvas.height*9,
              let map=clip.timeMap,let range=source.range,range.contains(map.sourceStart),map.sourceEnd<=range.upperBound,
              let size=source.size,cameraFraction.isFinite,cameraFraction>0,cameraFraction<1 else{return nil}
        // An observed inset is only a candidate over its sampled shot. A
        // whole-clip/manual override needs an explicit separate decision.
        if !allowUnobservedManualRange {
            guard let reaction,let first=reaction.observationTicks.first,let last=reaction.observationTicks.last,
                  map.sourceStart>=first,map.sourceEnd-1<=last,
                  Self.contains(secondary,reaction.face) else{return nil}
        }
        let boundary=(Double(canvas.height)*cameraFraction).rounded()
        guard boundary>0,boundary<Double(canvas.height) else{return nil}
        let fraction=boundary/Double(canvas.height)
        guard let layers=CompositionGeometry.portraitStack(webcam:secondary,gameplay:primary,cameraFraction:fraction),
              layers.count==2,
              let a=CompositionGeometry.place(source:layers[0].source,sourceSize:size,destination:layers[0].destination,canvasSize:canvas),
              let b=CompositionGeometry.place(source:layers[1].source,sourceSize:size,destination:layers[1].destination,canvasSize:canvas),
              Self.contains(a.source,protectedSecondary),Self.contains(b.source,protectedPrimary) else{return nil}
        // A fitting user-selected rectangle is not enough: the actual cell
        // fill must also retain every observed reaction face, not just the
        // final frame. Manual out-of-evidence mode remains explicit.
        if !allowUnobservedManualRange {
            guard let reaction,Self.contains(a.source,reaction.face) else{return nil}
        }
        return ClipVisualLayout(primary:primary,webcam:secondary,cameraFraction:fraction)
    }

    /// Pure host transaction adapter. The caller must still check its live
    /// workspace epoch, original-file stamp and reviewed revision immediately
    /// before persistence, including after any asynchronous preparation.
    /// Always start from the current project, not a scan-time project copy.
    public func applyingReviewedGraph(to project:Project,reviewedClip:Clip,reviewedAsset:MediaAsset,
                                      reviewedCanvas:EditingSize,currentSource:SmartReframeSource,
                                      expectedRevision:UUID)->Project? {
        guard let index=reviewedTarget(in:project,clip:reviewedClip,asset:reviewedAsset,canvas:reviewedCanvas) else{return nil}
        switch graphProposal(clip:reviewedClip,canvas:reviewedCanvas,currentSource:currentSource,expectedRevision:expectedRevision) {
        case .preserveFullFrame:return project
        case .needsReview:return nil
        case let .editable(layout,motion):
            var candidate=project
            candidate.clips[index].visualLayout=layout
            candidate.clips[index].motion=motion
            return (try? candidate.validate()) != nil ? candidate:nil
        }
    }

    /// The human-confirmed static MultiZone uses the same transactional
    /// boundary. No existing canvas dimensions, media, other clips, audio,
    /// transitions or caption metadata are rewritten.
    public func applyingConfirmedReaction(to project:Project,reviewedClip:Clip,reviewedAsset:MediaAsset,
                                           reviewedCanvas:EditingSize,currentSource:SmartReframeSource,
                                           expectedRevision:UUID,primary:UnitRegion,secondary:UnitRegion,
                                           protectedPrimary:UnitRegion,protectedSecondary:UnitRegion,cameraFraction:Double,
                                           allowUnobservedManualRange:Bool=false)->Project? {
        guard let index=reviewedTarget(in:project,clip:reviewedClip,asset:reviewedAsset,canvas:reviewedCanvas),
              let layout=confirmedReaction(primary:primary,secondary:secondary,protectedPrimary:protectedPrimary,
                  protectedSecondary:protectedSecondary,canvas:reviewedCanvas,cameraFraction:cameraFraction,
                  expectedRevision:expectedRevision,clip:reviewedClip,currentSource:currentSource,
                  allowUnobservedManualRange:allowUnobservedManualRange) else{return nil}
        var candidate=project
        candidate.clips[index].visualLayout=layout
        return (try? candidate.validate()) != nil ? candidate:nil
    }

    private func reviewedTarget(in project:Project,clip:Clip,asset:MediaAsset,canvas:EditingSize)->Int? {
        guard (try? project.validate()) != nil,asset.kind == .video,
              asset.id==source.assetID,clip.assetID==asset.id,
              let range=source.range,range.upperBound<=asset.durationTicks,
              project.assets.contains(asset),project.canvasWidth==canvas.width,project.canvasHeight==canvas.height,
              let index=project.clips.firstIndex(where:{$0.id==clip.id}),project.clips[index]==clip else{return nil}
        return index
    }

    /// For an existing 9:16 canvas, translate a representable continuous
    /// source plan into the existing static primary crop plus CameraCurve.
    /// Unrepresentable wide sweep, discontinuity, or authored graph is review
    /// only. This never mutates the project or silently drops a target.
    public func graphProposal(clip:Clip,canvas:EditingSize,currentSource:SmartReframeSource,expectedRevision:UUID)->GraphProposal {
        guard isValid,currentSource==source,revision==expectedRevision,source.assetID==clip.assetID,!clip.reversed,
              clip.motion==nil,clip.visualLayout==nil,canvas.width<=16384,canvas.height<=16384,
              canvas.width*16==canvas.height*9,
              let map=clip.timeMap,let range=source.range,range.contains(map.sourceStart),map.sourceEnd<=range.upperBound else{return .needsReview}
        let start=map.sourceStart,end=map.sourceEnd
        let local=[sample(start)]+keys.filter{$0.tick>start && $0.tick<end-1}+[sample(end-1)]
        if local.allSatisfy({$0.crop==nil}){return .preserveFullFrame}
        guard local.allSatisfy({$0.crop != nil}),!local.dropFirst().contains(where:{$0.breakBefore}),
              let first=local.first?.crop else{return .needsReview}
        let crops=local.compactMap(\.crop)
        if crops.allSatisfy({$0==first}),let layout=ClipVisualLayout(primary:first){return .editable(layout:layout,motion:nil)}
        guard end-start>1 else{return .needsReview}
        let envelope=crops.dropFirst().reduce(first){Self.union($0,$1)}
        // Tiny source-space margin absorbs integer-camera quantization away
        // from the picture edge. Validation below rejects remaining clipping.
        let left=max(0,envelope.x-0.003),top=max(0,envelope.y-0.003)
        guard let base=UnitRegion(x:left,y:top,width:min(1-left,envelope.x+envelope.width+0.003-left),
                                  height:min(1-top,envelope.y+envelope.height+0.003-top)) else{return .needsReview}
        let bw=base.width*Double(source.width),bh=base.height*Double(source.height)
        let k=min(Double(canvas.width)/bw,Double(canvas.height)/bh)
        let n=min(CameraCurve.maximumCount,local.count)
        guard n>=2 else{return .needsReview}
        var points:[CameraCurve.Keyframe]=[]
        for i in 0..<n {
            let item=local[i*(local.count-1)/(n-1)]
            guard let crop=item.crop else{return .needsReview}
            let z=Double(canvas.width)/(k*crop.width*Double(source.width))
            guard z.isFinite,z>=0.99,z<=2.5 else{return .needsReview}
            // Round towards a wider window. Rounding up can remove a
            // measured target that lies exactly on a feasible crop edge.
            // The later actual-pose checks still refuse any exposed bars.
            let zoom=max(100,Int((z*100).rounded(.down)))
            guard (100...250).contains(zoom) else{return .needsReview}
            let quant=Double(zoom)/100
            let x=Int((quant*(0.5-(crop.x+crop.width/2-base.x)/base.width)*1000).rounded())
            let y=Int((quant*(0.5-(crop.y+crop.height/2-base.y)/base.height)*1000).rounded())
            let pos=i==0 ? 0:i==n-1 ? 1000:Int((Double(item.tick-start)*1000/Double(end-start)).rounded())
            points.append(.init(position:pos,zoom:zoom,x:x,y:y))
        }
        guard let curve=CameraCurve(points:points),let layout=ClipVisualLayout(primary:base) else{return .needsReview}
        let motion=ClipMotion(preset:.custom,sourceStartTicks:start,sourceEndTicks:end,curve:curve)
        var trial=clip;trial.visualLayout=layout;trial.motion=motion
        guard let path=MotionPath(clip:trial) else{return .needsReview}
        // Check the actual rounded MotionPath against each observed source key,
        // its adjacent timeline tick (fast rates can straddle source knots),
        // and native rate boundaries. No new rendering contract is invented.
        var checks=Set<Int64>([map.timelineStart,map.timelineEnd-1])
        for item in local {
            if let t=map.timelineBoundary(atSourceTick:item.tick),t<map.timelineEnd {
                checks.insert(t);if t+1<map.timelineEnd{checks.insert(t+1)}
            }
        }
        for t in path.interiorCuts where t>=map.timelineStart && t<map.timelineEnd{checks.insert(t)}
        let sorted=checks.sorted()
        for (a,b) in zip(sorted,sorted.dropFirst()) where b-a>1{checks.insert(a+(b-a)/2)}
        for t in checks {
            guard let st=map.sourceSample(atTimelineTick:t),let ideal=sample(st).crop else{return .needsReview}
            let pose=path.pose(elapsedTicks:Double(t-map.timelineStart))
            let w=Double(canvas.width)/(k*pose.zoom*Double(source.width)),h=Double(canvas.height)/(k*pose.zoom*Double(source.height))
            let cx=base.x+base.width*(0.5-pose.x/pose.zoom),cy=base.y+base.height*(0.5-pose.y/pose.zoom)
            // Numerical tolerance only; do not intentionally accept bars.
            let x=cx-w/2,y=cy-h/2
            guard x>=base.x-1e-7,y>=base.y-1e-7,x+w<=base.x+base.width+1e-7,y+h<=base.y+base.height+1e-7,
                  let actual=UnitRegion(x:max(0,x),y:max(0,y),width:min(w,1-max(0,x)),height:min(h,1-max(0,y))),
                  abs(actual.x-ideal.x)<=0.006,abs(actual.y-ideal.y)<=0.006,
                  abs(actual.width-ideal.width)<=0.006,abs(actual.height-ideal.height)<=0.006 else{return .needsReview}
            if let subject=sample(st).protectedRegion,!Self.contains(actual,subject,tolerance:1e-7){return .needsReview}
        }
        return .editable(layout:layout,motion:motion)
    }
}
