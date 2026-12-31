// SPDX-License-Identifier: MIT
import Foundation

/// A snapshot-bound audition/placement calculation, not an edit command.
/// The host supplies a fresh request and edit revision in addition to its
/// workspace epoch, including when a project reopens with identical values.
public struct AudioSyncReview: Equatable, Sendable {
    public struct Context: Equatable, Sendable {
        public let projectKey: String
        public let sequenceID: UUID?
        public let workspaceEpoch: UUID
        public let revision: UUID
        public let requestID: UUID
        public init(projectKey:String,sequenceID:UUID?,workspaceEpoch:UUID,revision:UUID,requestID:UUID) {
            self.projectKey=projectKey;self.sequenceID=sequenceID;self.workspaceEpoch=workspaceEpoch
            self.revision=revision;self.requestID=requestID
        }
    }
    public struct Selection: Equatable, Sendable {
        public let clip: Clip
        public let asset: MediaAsset
        public let startTicks: Int64
        public let durationTicks: Int64
    }
    public enum Issue: Error, Equatable, Sendable {
        case capacity, invalidProject, missingClip, sameSource, unsupportedClip,
             invalidRange, staleReview, mismatchedEvidence, overflow,
             negativePlacement, laneCollision, transitionConflict
    }
    public struct Placement: Equatable, Sendable {
        public let candidateClipID: UUID
        public let oldTimelineStart: Int64
        public let proposedTimelineStart: Int64
        public let movementTicks: Int64
        public var isAlreadyAligned: Bool { movementTicks == 0 }
    }

    public let context: Context
    public let reference: Selection
    public let candidate: Selection
    private let projectBefore: Project
    public static let minimumScanTicks: Int64 = 9_600
    public static let maximumScanTicks: Int64 = 180_000

    public init(project:Project,context:Context,referenceID:UUID,referenceRange:Range<Int64>,
                candidateID:UUID,candidateRange:Range<Int64>) throws {
        try Task.checkCancellation()
        guard !context.projectKey.isEmpty, context.projectKey.utf8.count<=1024,
              project.assets.count<=512,project.clips.count<=2048,project.transitions.count<=2048 else { throw Issue.capacity }
        var cueCount=0,textBytes=0
        for asset in project.assets {
            try Task.checkCancellation()
            let n=asset.filename.utf8.count
            guard n<=1024,n<=16*1024*1024-textBytes else { throw Issue.capacity };textBytes+=n
            if let cues=asset.captionCues {
                guard cues.count<=32_768-cueCount else { throw Issue.capacity };cueCount+=cues.count
                for cue in cues {
                    let bytes=cue.text.utf8.count
                    guard bytes<=16*1024*1024-textBytes else { throw Issue.capacity };textBytes+=bytes
                }
            }
        }
        do { try project.validate() } catch { throw Issue.invalidProject }
        try Task.checkCancellation()
        func selection(_ id:UUID,_ range:Range<Int64>) throws -> Selection {
            guard let clip=project.clips.first(where:{$0.id==id}),
                  let asset=project.assets.first(where:{$0.id==clip.assetID}) else { throw Issue.missingClip }
            guard asset.kind == .video || asset.kind == .audio,
                  !clip.reversed,clip.playbackSpeed==nil,clip.velocityPlan==nil,
                  let map=clip.timeMap,map.isUnitSpeed else { throw Issue.unsupportedClip }
            guard range.lowerBound>=map.sourceStart,range.upperBound<=map.sourceEnd,
                  range.lowerBound>=0,range.upperBound>range.lowerBound else { throw Issue.invalidRange }
            let duration=range.upperBound-range.lowerBound
            guard (Self.minimumScanTicks...Self.maximumScanTicks).contains(duration) else { throw Issue.invalidRange }
            return .init(clip:clip,asset:asset,startTicks:range.lowerBound,durationTicks:duration)
        }
        let a=try selection(referenceID,referenceRange),b=try selection(candidateID,candidateRange)
        guard a.clip.id != b.clip.id,a.asset.id != b.asset.id else { throw Issue.sameSource }
        self.context=context;self.reference=a;self.candidate=b;self.projectBefore=project
    }

    public func matches(project:Project,context:Context) -> Bool {
        self.context==context && projectBefore==project
    }

    /// The caller must additionally revalidate BOTH actual file keys before
    /// showing/auditioning. No Project is returned or mutated; the host must
    /// seek or move through its existing reviewed editing operations.
    public func placement(_ proof:AudioSyncSuggestion.Proposal,project:Project,context:Context) throws -> Placement {
        try Task.checkCancellation()
        guard matches(project:project,context:context) else { throw Issue.staleReview }
        guard proof.referenceAssetID==reference.asset.id,proof.candidateAssetID==candidate.asset.id,
              proof.referenceStartTicks==reference.startTicks,proof.candidateStartTicks==candidate.startTicks,
              proof.referenceDurationTicks==reference.durationTicks,proof.candidateDurationTicks==candidate.durationTicks,
              (-249...249).contains(proof.lagBins),proof.windows.count==3,
              proof.inspectedPairSlots==AudioSyncSuggestion.maximumPairSlots,
              proof.windows.allSatisfy({ (80...100).contains($0.pairedBins) &&
                  $0.correlation.isFinite && $0.runnerUpCorrelation.isFinite &&
                  (0.85...1).contains($0.correlation) && (-1...1).contains($0.runnerUpCorrelation) &&
                  $0.correlation-$0.runnerUpCorrelation>=0.10 }) else { throw Issue.mismatchedEvidence }
        guard let a=reference.clip.timeMap?.timelineBoundary(atSourceTick:reference.startTicks),
              let b=candidate.clip.timeMap?.timelineBoundary(atSourceTick:candidate.startTicks) else { throw Issue.invalidRange }
        // Both timeline boundaries are nonnegative. Subtraction is exact;
        // every subsequent signed addition is checked.
        let (delta,overflow)=(a-b).addingReportingOverflow(proof.candidateRangeStartOffsetTicks)
        let (start,startOverflow)=candidate.clip.timelineStartTicks.addingReportingOverflow(delta)
        guard !overflow,!startOverflow else { throw Issue.overflow }
        guard start>=0 else { throw Issue.negativePlacement }
        guard !start.addingReportingOverflow(candidate.clip.timelineDurationTicks).overflow else { throw Issue.overflow }
        if delta != 0 {
            var trial=project
            guard let index=trial.clips.firstIndex(where:{$0.id==candidate.clip.id}) else { throw Issue.staleReview }
            trial.clips[index].timelineStartTicks=start
            do { try trial.validate() }
            catch TimelineError.overlappingClips { throw Issue.laneCollision }
            catch TimelineError.invalidTransition { throw Issue.transitionConflict }
            catch { throw Issue.invalidProject }
        }
        try Task.checkCancellation()
        return .init(candidateClipID:candidate.clip.id,oldTimelineStart:candidate.clip.timelineStartTicks,
                     proposedTimelineStart:start,movementTicks:delta)
    }
}
