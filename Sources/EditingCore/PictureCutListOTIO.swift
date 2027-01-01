// SPDX-License-Identifier: MIT
import Foundation

/// A deliberately narrow, offline OpenTimelineIO picture-timing interchange.
/// No media, audio, canvas presentation, private filenames, or project IDs
/// leave the editor. An external editor must relink each generic source.
public enum PictureCutListOTIO {
    public enum Scope: Sendable { case pictureTimingOnlyWithOfflineSources }
    public enum EditRate: Int, CaseIterable, Sendable {
        case projectClock = 600, fps24 = 24, fps25 = 25, fps30 = 30, fps50 = 50, fps60 = 60
        public var ticksPerUnit: Int64 { 600 / Int64(rawValue) }
    }
    public enum Issue: Error, Equatable, Sendable {
        case empty, capacity, invalidProject, unsupportedTransition, unsupportedClip,
             unsupportedMedia, unsupportedCaptions, nonconformingTime, timeLimit, invalidSelection
    }
    public struct SourceBinding: Equatable, Sendable {
        public let alias: String
        // Local-only: deliberately not Codable, never included in the JSON.
        public let assetID: UUID
    }
    public struct Export: Equatable, Sendable {
        public let data: Data
        public let localBindings: [SourceBinding]
        public let editRate: EditRate
        public let timelineDurationTicks: Int64
        public let pictureCuts: Int
        public let gaps: Int
        /// Local review only; the original timeline origin is not serialized.
        public let selection: Range<Int64>?
        /// Exact editorial rates; not source FPS or playback compatibility.
        public let eligibleEditRates: [EditRate]
    }

    public static let maximumAssets = 512
    public static let maximumClips = 2_048
    public static let maximumCues = 32_768
    public static let maximumInputTextBytes = 16 * 1024 * 1024
    public static let maximumOutputBytes = 8 * 1024 * 1024
    /// Conservatively bound all encoded endpoints, including sums, so even
    /// a subsequent rescale to 600 cannot exceed the exact integer range of
    /// Double via an intermediate product. This is not a source FPS claim.
    public static let maximumTimeTicks: Int64 = 9_007_199_254_740_992 / 600

    /// Optional explicit half-open timeline region. Export it at editorial
    /// zero while preserving all selected gaps; never edit the project.
    public static func export(_ project: Project, scope: Scope, rate: EditRate = .projectClock,
                              selection: Range<Int64>? = nil) throws -> Export {
        try Task.checkCancellation()
        guard !project.clips.isEmpty else { throw Issue.empty }
        guard project.assets.count <= maximumAssets, project.clips.count <= maximumClips else { throw Issue.capacity }
        guard project.transitions.isEmpty else { throw Issue.unsupportedTransition }
        var cueCount=0, inputTextBytes=0
        for asset in project.assets {
            try Task.checkCancellation()
            let filenameBytes=asset.filename.utf8.count
            guard filenameBytes <= 1024, filenameBytes <= maximumInputTextBytes-inputTextBytes else { throw Issue.capacity }
            inputTextBytes += filenameBytes
            if let cues=asset.captionCues {
                guard cues.count <= maximumCues-cueCount else { throw Issue.capacity }
                cueCount += cues.count
                for (i,cue) in cues.enumerated() {
                    if i % 128 == 0 { try Task.checkCancellation() }
                    let bytes=cue.text.utf8.count
                    guard bytes <= maximumInputTextBytes-inputTextBytes else { throw Issue.capacity }
                    inputTextBytes += bytes
                }
            }
        }
        // Compare with a reconstructed, clean forward clip, not just a
        // blacklist of yesterday's effects. Synthesized equality also refuses
        // newly added fields (e.g. subject matte) when they are non-default.
        for clip in project.clips {
            try Task.checkCancellation()
            let clean = Clip(id:clip.id,assetID:clip.assetID,
                sourceStartTicks:clip.sourceStartTicks,sourceDurationTicks:clip.sourceDurationTicks,
                timelineStartTicks:clip.timelineStartTicks,track:0)
            guard clip == clean else { throw Issue.unsupportedClip }
        }
        do { try project.validate() } catch { throw Issue.invalidProject }
        try Task.checkCancellation()
        let assets = Dictionary(uniqueKeysWithValues:project.assets.map { ($0.id,$0) })
        let ordered = project.clips.sorted { $0.timelineStartTicks < $1.timelineStartTicks }
        // Validate the entire graph even for a selected region: a picture
        // timing export never silently drops unsupported composition fields.
        var maps: [(asset: MediaAsset, map: ClipTimeMap)] = []
        maps.reserveCapacity(ordered.count)
        var fullEnd: Int64 = 0
        for clip in ordered {
            try Task.checkCancellation()
            guard let asset=assets[clip.assetID], asset.kind == .video else { throw Issue.unsupportedMedia }
            guard asset.captionCues?.isEmpty != false else { throw Issue.unsupportedCaptions }
            guard let map=clip.timeMap, map.isUnitSpeed, !map.reversed, map.timelineStart>=fullEnd,
                  map.sourceStart==clip.sourceStartTicks, map.sourceDuration==clip.sourceDurationTicks,
                  map.timelineStart==clip.timelineStartTicks else { throw Issue.invalidProject }
            for tick in [map.sourceStart,map.sourceEnd,map.timelineStart,map.timelineEnd] {
                guard (0...maximumTimeTicks).contains(tick) else { throw Issue.timeLimit }
            }
            maps.append((asset,map)); fullEnd=map.timelineEnd
        }
        let window: Range<Int64>
        if let selection {
            guard selection.lowerBound >= 0, !selection.isEmpty, selection.upperBound <= fullEnd
            else { throw Issue.invalidSelection }
            window=selection
        } else { window=0..<fullEnd }
        var aliases: [UUID:String] = [:]
        var bindings: [SourceBinding] = []
        var children: [[String:Any]] = []
        var cursor: Int64 = 0
        var gaps = 0, pictureCuts = 0
        var eligible = EditRate.allCases
        // The absolute selected boundaries also conform to the explicit
        // frame grid, even though the exported timeline begins at zero.
        func admit(_ ticks: [Int64]) {
            eligible.removeAll { candidate in
                ticks.contains { !$0.isMultiple(of:candidate.ticksPerUnit) }
            }
        }
        admit([window.lowerBound,window.upperBound])
        for (asset,map) in maps {
            try Task.checkCancellation()
            let lo=max(map.timelineStart,window.lowerBound), hi=min(map.timelineEnd,window.upperBound)
            if lo>=hi { continue }
            guard let source=map.sourceRange(forTimelineRange:lo..<hi),
                  source.upperBound-source.lowerBound==hi-lo else { throw Issue.invalidProject }
            let start=lo-window.lowerBound, end=hi-window.lowerBound
            admit([source.lowerBound,source.upperBound,start,end])
            guard eligible.contains(rate) else { throw Issue.nonconformingTime }
            if cursor < start {
                children.append(item("Gap.1",name:"",range:timeRange(start:0,duration:start-cursor,rate:rate)))
                gaps += 1
            }
            let alias: String
            if let known=aliases[asset.id] { alias=known }
            else {
                alias="Source \(bindings.count+1)"
                aliases[asset.id]=alias
                bindings.append(.init(alias:alias,assetID:asset.id))
            }
            pictureCuts += 1
            var node=item("Clip.2",name:"Cut \(pictureCuts)",
                          range:timeRange(start:source.lowerBound,duration:source.upperBound-source.lowerBound,rate:rate))
            // The untrimmed extent is deliberately absent; the cut itself
            // conveys only its actual editorial in/out. No external URL.
            node["media_references"]=["DEFAULT_MEDIA":[
                "OTIO_SCHEMA":"MissingReference.1","metadata":[String:Any](),
                "name":alias,"available_range":NSNull(),"available_image_bounds":NSNull()
            ] as [String:Any]]
            node["active_media_reference_key"]="DEFAULT_MEDIA"
            children.append(node)
            cursor=end
        }
        guard pictureCuts>0 else { throw Issue.invalidSelection }
        let duration=window.upperBound-window.lowerBound
        if cursor < duration {
            children.append(item("Gap.1",name:"",range:timeRange(start:0,duration:duration-cursor,rate:rate)))
            gaps += 1
        }
        var track=item("Track.1",name:"Picture",range:NSNull())
        track["kind"]="Video";track["children"]=children
        var stack=item("Stack.1",name:"tracks",range:NSNull())
        stack["children"]=[track]
        // For an explicit frame conform, declare the editorial zero
        // and its rate. Leaving this null can make an importing NLE use
        // its default FPS and round source offsets. The 600 Hz project
        // clock is deliberately NOT advertised as playback frame rate.
        let globalStart: Any
        if rate == .projectClock { globalStart = NSNull() }
        else { globalStart = ["OTIO_SCHEMA":"RationalTime.1","rate":Double(rate.rawValue),"value":0.0] as [String:Any] }
        let top: [String:Any] = [
            "OTIO_SCHEMA":"Timeline.1",
            "metadata":["angel_touch":["scope":"picture_timing_only_with_offline_sources",
                "source_frame_rate":"unknown","clock_ticks_per_second":600]],
            "name":"Angel Touch Picture Cut List","global_start_time":globalStart,"tracks":stack
        ]
        try Task.checkCancellation()
        let bytes = try JSONSerialization.data(withJSONObject:top,options:[.sortedKeys])
        guard bytes.count <= maximumOutputBytes else { throw Issue.capacity }
        try Task.checkCancellation()
        return .init(data:bytes,localBindings:bindings,editRate:rate,timelineDurationTicks:duration,
                     pictureCuts:pictureCuts,gaps:gaps,selection:selection,eligibleEditRates:eligible)
    }

    private static func item(_ schema:String,name:String,range:Any) -> [String:Any] {
        ["OTIO_SCHEMA":schema,"metadata":[String:Any](),"name":name,"source_range":range,
         "effects":[Any](),"markers":[Any](),"enabled":true,"color":NSNull()]
    }

    private static func timeRange(start:Int64,duration:Int64,rate:EditRate) -> [String:Any] {
        func time(_ ticks:Int64) -> [String:Any] {
            ["OTIO_SCHEMA":"RationalTime.1","rate":Double(rate.rawValue),
             "value":Double(ticks/rate.ticksPerUnit)]
        }
        return ["OTIO_SCHEMA":"TimeRange.1","start_time":time(start),"duration":time(duration)]
    }
}
