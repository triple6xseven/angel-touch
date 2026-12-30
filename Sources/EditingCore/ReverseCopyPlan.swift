// SPDX-License-Identifier: MIT
import Foundation

public enum ReverseCopyError: LocalizedError, Equatable, Sendable {
    case unsupportedClip, resolution, duration, captions, invalidCopy, invalidPCM, incompleteAudio
    public var errorDescription: String? {
        switch self {
        case .unsupportedClip: "Select an isolated forward video on the main track without overlapping pictures or green screen."
        case .resolution: "Reverse copy currently supports canvases up to 1080p, including portrait."
        case .duration: "Trim the clip to an aligned 30 fps duration of up to 10 seconds."
        case .captions: "Reverse copy cannot reverse readable captions. Remove captions from this source interval first."
        case .invalidCopy: "The reversed copy does not match the selected clip."
        case .invalidPCM: "The audio sample layout could not be reversed safely."
        case .incompleteAudio: "Audio decoding did not cover the expected source interval."
        }
    }
}

/// A derived, ordinary media asset, not the legacy unrenderable reversed flag.
/// Replace only the selected opaque base clip, retaining its original asset
/// and clip ID, exact timeline extent, neighbors, transition and undo history.
public struct ReverseCopyPlan: Sendable {
    public static let maxFrames = 300
    public static let fps = 30
    public static let frameTicks: Int64 = 20
    public static let chunkFrames = 6
    public let duration: Int64
    public let frameCount: Int
    public let isolated: Project
    private let baseline: Project
    private let selectedID: UUID

    public init(project: Project, selectedClipID: UUID) throws {
        try project.validate()
        guard let clip=project.clips.first(where:{$0.id==selectedClipID}),
              let asset=project.assets.first(where:{$0.id==clip.assetID}),asset.kind == .video,
              clip.track==0,!clip.reversed,clip.chromaKey==nil else {throw ReverseCopyError.unsupportedClip}
        // A separate visual layer may be intentionally concealing source
        // content. A standalone reversed base picture could change what it
        // conceals; require the user to isolate the base clip first.
        let clipEnd=clip.timelineStartTicks+clip.timelineDurationTicks
        guard !project.clips.contains(where:{ other in
            other.track>0 && other.timelineStartTicks<clipEnd &&
            other.timelineStartTicks+other.timelineDurationTicks>clip.timelineStartTicks &&
            project.assets.first(where:{$0.id==other.assetID})?.kind != .audio
        }) else {throw ReverseCopyError.unsupportedClip}
        let width=project.canvasWidth,height=project.canvasHeight
        guard CanvasResolution(width:width,height:height) != nil,
              max(width,height)<=1920,width<=2_073_600/height else {throw ReverseCopyError.resolution}
        let ticks=clip.timelineDurationTicks
        guard ticks>=Self.frameTicks,ticks<=Int64(Self.maxFrames)*Self.frameTicks,
              ticks.isMultiple(of:Self.frameTicks) else {throw ReverseCopyError.duration}
        let end=clip.sourceStartTicks+clip.sourceDurationTicks
        guard !(asset.captionCues ?? []).contains(where:{
            $0.startTicks<end && $0.startTicks+$0.durationTicks>clip.sourceStartTicks
        }) else {throw ReverseCopyError.captions}
        var solo=clip
        solo.timelineStartTicks=0
        self.isolated=Project(assets:[asset],clips:[solo],canvasWidth:width,canvasHeight:height,audioPitch:project.audioPitch)
        try isolated.validate()
        self.duration=ticks
        self.frameCount=Int(ticks/Self.frameTicks)
        self.baseline=project
        self.selectedID=selectedClipID
    }

    /// Descending half-open chunks; each chunk is decoded forward once,
    /// buffered in bounded memory, then emitted backwards.
    public var chunks: [Range<Int>] {
        var result:[Range<Int>]=[]
        var end=frameCount
        while end>0 {
            let start=max(0,end-Self.chunkFrames)
            result.append(start..<end)
            end=start
        }
        return result
    }

    public func completing(with asset:MediaAsset) throws -> Project {
        guard asset.kind == .video, asset.durationTicks>=duration,
              asset.durationTicks<=duration+Self.frameTicks,
              asset.captionCues==nil,!baseline.assets.contains(where:{$0.id==asset.id}),
              let index=baseline.clips.firstIndex(where:{$0.id==selectedID}) else {throw ReverseCopyError.invalidCopy}
        var result=baseline
        let previous=result.clips[index]
        // The derived render has already baked current crop, speed, privacy,
        // grade and gain. Applying them twice would change the result.
        result.assets.append(asset)
        result.clips[index]=Clip(id:previous.id,assetID:asset.id,sourceDurationTicks:duration,
                                 timelineStartTicks:previous.timelineStartTicks,track:previous.track)
        try result.validate()
        guard try result.transitionWindows()==baseline.transitionWindows() else {throw ReverseCopyError.invalidCopy}
        return result
    }
}

/// 48 kHz, stereo, interleaved little-endian signed PCM. Keep only the
/// bounded reversed interval (≤1.92 MB) and one-byte coverage per frame.
/// Reverse whole stereo frames, never bytes or individual L/R samples.
public struct ReverseStereoPCM: Sendable {
    public static let rate = 48_000
    public static let bytesPerFrame = 4
    public static let maximumFrames = rate*10
    public let frameCount:Int
    private var bytes:[UInt8]
    private var covered:[UInt8]

    public init(frameCount:Int) throws {
        guard (1...Self.maximumFrames).contains(frameCount) else {throw ReverseCopyError.invalidPCM}
        self.frameCount=frameCount
        bytes=[UInt8](repeating:0,count:frameCount*Self.bytesPerFrame)
        covered=[UInt8](repeating:0,count:frameCount)
    }

    /// rawStart/validStart/validEnd expressed in absolute PCM frame indices.
    /// The valid range excludes decoder trim/priming, and gaps remain zero.
    public mutating func insert(_ raw:Data,rawStart:Int,validStart:Int,validEnd:Int) throws {
        guard raw.count>0,raw.count.isMultiple(of:Self.bytesPerFrame),
              raw.count<=Self.maximumFrames*Self.bytesPerFrame else {throw ReverseCopyError.invalidPCM}
        let (rawEnd,overflow)=rawStart.addingReportingOverflow(raw.count/Self.bytesPerFrame)
        guard !overflow,validEnd>=validStart,validStart>=rawStart,validEnd<=rawEnd else {throw ReverseCopyError.invalidPCM}
        let start=max(0,validStart),end=min(frameCount,validEnd)
        guard end>start else {return}
        guard !covered[start..<end].contains(1) else {throw ReverseCopyError.invalidPCM}
        let total=frameCount
        raw.withUnsafeBytes { src in
            bytes.withUnsafeMutableBytes { dst in
                guard let input=src.baseAddress,let output=dst.baseAddress else {return}
                for source in start..<end {
                    output.advanced(by:(total-1-source)*4).copyMemory(from:input.advanced(by:(source-rawStart)*4),byteCount:4)
                }
            }
        }
        covered.replaceSubrange(start..<end,with:repeatElement(UInt8(1),count:end-start))
    }

    public func covers(_ start:Int,_ end:Int) -> Bool {
        guard start>=0,end<=frameCount,end>=start else {return false}
        return !covered[start..<end].contains(0)
    }

    public var reversedPCM:Data {Data(bytes)}

    public func waveData() -> Data {
        var result=Data()
        result.reserveCapacity(44+bytes.count)
        func text(_ s:String){result.append(contentsOf:s.utf8)}
        func u32(_ value:UInt32){var little=value.littleEndian;withUnsafeBytes(of:&little){result.append(contentsOf:$0)}}
        func u16(_ value:UInt16){var little=value.littleEndian;withUnsafeBytes(of:&little){result.append(contentsOf:$0)}}
        text("RIFF");u32(UInt32(36+bytes.count));text("WAVE")
        text("fmt ");u32(16);u16(1);u16(2);u32(UInt32(Self.rate))
        u32(UInt32(Self.rate*4));u16(4);u16(16)
        text("data");u32(UInt32(bytes.count));result.append(contentsOf:bytes)
        return result
    }
}
