// SPDX-License-Identifier: MIT
import Foundation

/// A verified, zero-origin grayscale video containing the selected
/// foreground alpha at original source times. The immutable asset is in the
/// project catalog, not a transient URL, and restores/remaps with the draft.
public struct SubjectMatte: Codable, Equatable, Sendable {
    public let assetID:UUID
    public let sourceStartTicks:Int64
    public let sourceDurationTicks:Int64
    public static let maximumDurationTicks:Int64 = 30 * Int64(Project.timescale)

    public init?(assetID:UUID,sourceStartTicks:Int64,sourceDurationTicks:Int64) {
        guard sourceStartTicks>=0,sourceDurationTicks>0,
              sourceDurationTicks<=Self.maximumDurationTicks,
              !sourceStartTicks.addingReportingOverflow(sourceDurationTicks).overflow else{return nil}
        self.assetID=assetID;self.sourceStartTicks=sourceStartTicks;self.sourceDurationTicks=sourceDurationTicks
    }

    private init(verifiedAssetID:UUID,start:Int64,duration:Int64) {
        assetID=verifiedAssetID;sourceStartTicks=start;sourceDurationTicks=duration
    }

    private enum CodingKeys:String,CodingKey {case assetID,sourceStartTicks,sourceDurationTicks}
    public init(from decoder:Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        guard let valid=Self(assetID:try c.decode(UUID.self,forKey:.assetID),
          sourceStartTicks:try c.decode(Int64.self,forKey:.sourceStartTicks),
          sourceDurationTicks:try c.decode(Int64.self,forKey:.sourceDurationTicks))
        else{throw TimelineError.invalidSubjectMatte}
        self=valid
    }

    public func covers(start:Int64,end:Int64,sourceEnd:Int64,matteDuration:Int64)->Bool {
        start>=sourceStartTicks && end>start &&
        end<=sourceStartTicks+sourceDurationTicks &&
        sourceStartTicks+sourceDurationTicks<=sourceEnd &&
        matteDuration==sourceDurationTicks
    }

    public func remapped(_ id:UUID)->Self {
        // The coverage was already validated; only immutable asset identity changes.
        Self(verifiedAssetID:id,start:sourceStartTicks,duration:sourceDurationTicks)
    }
}

public extension Project {
    /// Atomically admit a completed, imported matte. Unverified or stale
    /// source selection must be refused by the caller before this operation.
    mutating func setSubjectMatte(clipID:UUID,matte:SubjectMatte?,asset:MediaAsset?=nil,
                                  backgroundID:UUID?=nil,backgroundAsset:MediaAsset?=nil)throws {
        try validate()
        guard let i=clips.firstIndex(where:{$0.id==clipID}) else{throw TimelineError.missingClip}
        var candidate=self
        if let asset {
            guard asset.kind == .subjectMatte,matte?.assetID==asset.id,
                  !assets.contains(where:{$0.id==asset.id}) else{throw TimelineError.invalidSubjectMatte}
            candidate.assets.append(asset)
        }
        candidate.clips[i].subjectMatte=matte
        if let backgroundAsset {
            guard matte != nil, backgroundID==backgroundAsset.id,
                  backgroundAsset.kind == .image || backgroundAsset.kind == .video,
                  !candidate.assets.contains(where:{$0.id==backgroundAsset.id})
            else{throw TimelineError.invalidSubjectMatte}
            candidate.assets.append(backgroundAsset)
        }
        if let backgroundID {
            guard matte != nil,
                  let bg=candidate.assets.firstIndex(where:{$0.id==backgroundID}),
                  candidate.assets[bg].kind == .image || candidate.assets[bg].kind == .video,
                  candidate.assets[bg].id != candidate.clips[i].assetID,
                  let duration=candidate.clips[i].timeMap?.timelineDuration,duration>0
            else{throw TimelineError.invalidSubjectMatte}
            let lane=candidate.clips[i].track
            // Insert a dedicated lower lane immediately behind the subject.
            // Every existing clip keeps its exact timeline time and ordering.
            for j in candidate.clips.indices where candidate.clips[j].track>=lane {
                guard candidate.clips[j].track<Int.max else{throw TimelineError.invalidTrack}
                candidate.clips[j].track += 1
            }
            let isStill=candidate.assets[bg].kind == .image
            if isStill {candidate.assets[bg].durationTicks=max(candidate.assets[bg].durationTicks,duration)}
            guard candidate.assets[bg].durationTicks>=duration else{throw TimelineError.invalidRange}
            let muted=isStill ? nil : ClipAudioEnvelope(sourceStartTicks:0,sourceDurationTicks:duration,gainPercent:0,fadeInTicks:0,fadeOutTicks:0)
            candidate.clips.append(Clip(assetID:backgroundID,sourceDurationTicks:duration,
                    timelineStartTicks:candidate.clips[i].timelineStartTicks,track:lane,audioEnvelope:muted))
        }
        try candidate.validate();self=candidate
    }
}
