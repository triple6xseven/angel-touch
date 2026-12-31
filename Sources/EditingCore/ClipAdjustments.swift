// SPDX-License-Identifier: MIT
import Foundation

/// Derived from the editable clip and its actual source span, not a second
/// project format or an estimate of edits flattened into an imported image.
public enum ClipAdjustment:Equatable,Sendable {
    case trim, crop, multiView, colorGrade, chromaKey, cameraMotion
    case privacyMask, backgroundRepair, subjectCutout, audioMix
    case speed, velocity, reverse, picture(TimedPictureEffect.Style)
    case transitionIn, transitionOut

    public static func active(in clip:Clip,asset:MediaAsset?,transitions:[ClipAdjustment]=[])->[Self] {
        let (end,overflow)=clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        guard !overflow,clip.sourceStartTicks>=0,end>clip.sourceStartTicks else{return []}
        var result:[Self]=[]
        if let asset,asset.kind != .image,
           clip.sourceStartTicks>0 || end<asset.durationTicks {result.append(.trim)}
        if let layout=clip.visualLayout {
            if layout.webcam != nil {result.append(.multiView)}
            else if layout.primary != .full {result.append(.crop)}
        }
        if clip.colorGrade?.isNeutral==false {result.append(.colorGrade)}
        if clip.chromaKey != nil {result.append(.chromaKey)}
        if let motion=clip.motion,
           motion.preset != .custom || motion.curve?.points.contains(where:{$0.zoom != 100 || $0.x != 0 || $0.y != 0})==true {
            result.append(.cameraMotion)
        }
        if clip.privacyMask != nil {result.append(.privacyMask)}
        if clip.cleanPlate != nil {result.append(.backgroundRepair)}
        if clip.subjectMatte != nil {result.append(.subjectCutout)}
        if let audio=clip.audioEnvelope,
           audio.gainPercent != 100 ||
           (audio.fadeInTicks>0 && clip.sourceStartTicks<audio.sourceStartTicks+audio.fadeInTicks) ||
           (audio.fadeOutTicks>0 && end>audio.sourceEndTicks-audio.fadeOutTicks) {result.append(.audioMix)}
        if clip.playbackSpeed != nil {result.append(.speed)}
        if clip.velocityPlan?.isUnitSpeed==false {result.append(.velocity)}
        if clip.reversed {result.append(.reverse)}
        for effect in clip.pictureEffects {
            let lower=max(effect.sourceStart,clip.sourceStartTicks)
            let upper=min(effect.sourceEnd,end)
            guard lower<upper,let curve=effect.editableKeyframes else{continue}
            // A split may retain an effect recipe outside its active
            // interval. Count only overlap with a nonzero curve segment.
            let lo=Double(lower-effect.sourceStart)/Double(effect.sourceDuration)
            let hi=Double(upper-effect.sourceStart)/Double(effect.sourceDuration)
            if zip(curve.points,curve.points.dropFirst()).contains(where:{a,b in
                (a.value>0 || b.value>0) && lo<Double(b.position)/1000 && hi>Double(a.position)/1000
            }) {result.append(.picture(effect.style))}
        }
        result += transitions
        return result
    }
}

/// A selected clip always retains one 44pt central action/move target.
/// Two inline 44pt edge handles are admitted only when that is possible.
public enum TimelineControlGeometry {
    public static let minimumInlineTrimWidth:Double=132
    public static func inlineTrimHandles(width:Double)->Bool {
        width.isFinite && width>=minimumInlineTrimWidth
    }
}
