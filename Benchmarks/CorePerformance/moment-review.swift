// SPDX-License-Identifier: MIT
// Intentional policy change: compare old and new applicant review output separately.
import Foundation

struct Row: Decodable {
    let time: Double
    let a: Double?
    let m: Double?
    let e: Double?
    var sample: HighlightSample { .init(time:time,audioRMS:a,sceneActivity:m,textEvidence:e) }
}
let args=CommandLine.arguments
precondition(args.count==4)
let rows=try JSONDecoder().decode([String:[Row]].self,from:Data(contentsOf:URL(fileURLWithPath:args[1])))
func review(_ rows:[HighlightSample],duration:Double)->[HighlightSuggestion] {
#if CANDIDATE
    return HighlightRanker.reviewSuggestions(from:rows,duration:duration,limit:16).suggestions
#else
    let strict=HighlightRanker.suggestions(from:rows,duration:duration,limit:16)
    return strict.isEmpty ? HighlightRanker.suggestions(from:rows,duration:duration,limit:16,sensitive:true) : strict
#endif
}
var times:[String:[Double]]=[:]
var witness:[String:Any]=[:]
for name in rows.keys.sorted() {
    let samples=rows[name]!.map(\.sample)
    let warm=review(samples,duration:900)
    let start=DispatchTime.now().uptimeNanoseconds
    let actual=review(samples,duration:900)
    let elapsed=DispatchTime.now().uptimeNanoseconds-start
    precondition(warm==actual)
    times[name]=[Double(elapsed)/1e6]
    witness[name]=actual.map {
        ["peak":String($0.peakTime.bitPattern),"start":String($0.start.bitPattern),"end":String($0.end.bitPattern),
         "score":String($0.score.bitPattern),"evidence":$0.evidence.map(\.rawValue)] as [String:Any]
    }
}
// Independent known-event labels, no subjective interpretation of real clips.
let floor=(0..<17).map { HighlightSample(time:Double($0)*0.5,audioRMS:0,sceneActivity:0) }
var fp=0,fn=0,tp=0,tn=0
for gap in 24...60 {
    for padding in 0...15 {
        for padFirst in [false,true] {
            let t=10.0, d=Double(gap)/64, other=t+d
            let pad=(padFirst ? t : other)-Double(padding)/64
            let samples=floor+[.init(time:t,audioRMS:1), .init(time:other,sceneActivity:1),
                               .init(time:pad,audioRMS:0,sceneActivity:0)]
            let found=HighlightRanker.suggestions(from:samples,duration:20)
            if d<=0.65 { if found.isEmpty {fn+=1} else {tp+=1} }
            else { if found.isEmpty {tn+=1} else {fp+=1} }
        }
    }
}
let steady=(0..<120).map{HighlightSample(time:Double($0)*0.5,audioRMS:0.04,sceneActivity:0.08)}
let strong=HighlightSample(time:15,audioRMS:1,sceneActivity:1)
let moderate=HighlightSample(time:41,audioRMS:0.10,sceneActivity:0.20)
let mixed=review(steady+[strong,moderate],duration:60)
let negative=review(steady+[strong,.init(time:41,audioRMS:0.10)],duration:60)
witness["alignment"]=["TP":tp,"TN":tn,"FP":fp,"FN":fn]
witness["mixed_moments"]=mixed.map(\.peakTime)
witness["single_cue_control"]=negative.map(\.peakTime)
#if CANDIDATE
precondition(tp==576 && tn==608 && fp==0 && fn==0)
precondition(mixed.map(\.peakTime)==[15,41] && negative.map(\.peakTime)==[15])
#else
precondition(tp==456 && tn==488 && fp==120 && fn==120)
precondition(mixed.map(\.peakTime)==[15] && negative.map(\.peakTime)==[15])
#endif
func write(_ value:Any,_ path:String) throws {
    try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.prettyPrinted])
        .write(to:URL(fileURLWithPath:path),options:.withoutOverwriting)
}
try write(times,args[2]);try write(witness,args[3])
