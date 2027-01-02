// SPDX-License-Identifier: MIT
// Compare exact core ranker outputs; synthetic scalar observations only.
import Foundation

struct Row: Decodable {
    let time: Double
    let a: Double?
    let m: Double?
    let e: Double?
    var sample: HighlightSample { .init(time:time,audioRMS:a,sceneActivity:m,textEvidence:e) }
}
let args = CommandLine.arguments
precondition(args.count == 6 && args[1] == "check" && args[5] == "1")
let rows = try JSONDecoder().decode([String:[Row]].self,from:Data(contentsOf:URL(fileURLWithPath:args[2])))
var times: [String:[Double]] = [:]
var witness: [String:Any] = [:]
for name in rows.keys.sorted() {
    let samples=rows[name]!.map(\.sample)
    for (profile, required, sensitive) in [("strict",nil,false),("sensitive",nil,true),("event",HighlightEvidence.eventText,false)] as [(String,HighlightEvidence?,Bool)] {
        let key=name+"_"+profile
        func rank() -> [HighlightSuggestion] {
            HighlightRanker.suggestions(from:samples,duration:900,limit:16,requiredEvidence:required,sensitive:sensitive)
        }
        let warm=rank()
        let start=DispatchTime.now().uptimeNanoseconds
        let result=rank()
        let elapsed=DispatchTime.now().uptimeNanoseconds-start
        precondition(warm==result)
        times[key]=[Double(elapsed)/1e6]
        witness[key]=result.map { row in
            ["start":String(row.start.bitPattern), "end":String(row.end.bitPattern),
             "peak":String(row.peakTime.bitPattern), "score":String(row.score.bitPattern),
             "evidence":row.evidence.map(\.rawValue)] as [String:Any]
        }
    }
}
func write(_ value:Any,_ path:String) throws {
    try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.prettyPrinted])
        .write(to:URL(fileURLWithPath:path),options:.withoutOverwriting)
}
try write(times,args[3]);try write(witness,args[4])
