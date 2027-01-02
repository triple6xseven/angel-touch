// SPDX-License-Identifier: MIT
// Standalone generated grayscale rectangles. No decoder or Vision timing.
import Foundation
let args = CommandLine.arguments
precondition(args.count == 6 && args[1] == "check" && args[5] == "1")
let requested=try JSONDecoder().decode([Int].self,from:Data(contentsOf:URL(fileURLWithPath:args[2])))
precondition(requested == [0,25,100])
func gen(_ seed:UInt64,_ w:Int,_ h:Int)->GrayFrame {
    var a=seed; var r=[UInt8]();r.reserveCapacity(w*h)
    for _ in 0..<w*h {a = a &* 6364136223846793005 &+ 1; r.append(UInt8(truncatingIfNeeded:a>>27))}
    return GrayFrame(width:w,height:h,luminance:r)
}
func shape(_ value:Difference?) -> String {
    value.map { "\($0.activity.bitPattern):\($0.broadJump)" } ?? "nil"
}
func run(_ pairs:[(GrayFrame,GrayFrame)]) -> [String] {
    (0..<512).map { i in let p=pairs[i%pairs.count]; return shape(compare(p.0,p.1)) }
}
var times:[String:[Double]]=[:]
var witness:[String:Any]=[:]
for ratio in requested {
    let pairs=(0..<32).map { i in
        let seed=UInt64(i+1);let a=gen(seed,160,90)
        return (a,gen(i*100/32 < ratio ? seed : seed+831,160,90))
    }
    let warm=run(pairs)
    let start=DispatchTime.now().uptimeNanoseconds
    let result=run(pairs)
    let elapsed=DispatchTime.now().uptimeNanoseconds-start
    precondition(warm==result)
    times["static_\(ratio)_percent"]=[Double(elapsed)/1e6]
    witness["static_\(ratio)_percent"]=result
}
var checks:[String]=[]
for (w,h) in [(1,1),(3,2),(3,3),(7,5),(21,15),(160,90),(60,90)] {
    for seed in 0..<4 {
        let a=gen(UInt64(seed+1),w,h), d=gen(UInt64(seed+1002),w,h)
        for delta in [-255,-32,-9,-8,-1,0,1,8,9,31,32,255] {
            for mode in 0..<7 {
                let v=a.luminance.enumerated().map { pair -> UInt8 in
                    let noise=Int(d.luminance[pair.offset])
                    let add:Int
                    switch mode {
                    case 0:add=delta
                    case 1:add=(noise%17)-8+delta
                    case 2:add=(noise%19)-9+delta
                    case 3:add=pair.offset%19==0 ? delta : 0
                    case 4:add=(pair.offset%w)<(w/2) ? delta : -delta
                    case 5:return d.luminance[pair.offset]
                    default:add=(noise%2==0 ? 8 : -8)
                    }
                    return UInt8(clamping:Int(pair.element)+add)
                }
                checks.append(shape(compare(a,.init(width:w,height:h,luminance:v))))
            }
        }
    }
}
precondition(checks.count==2352)
witness["boundary_checks"]=checks
func write(_ value:Any,_ path:String) throws {
    try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.prettyPrinted])
        .write(to:URL(fileURLWithPath:path),options:.withoutOverwriting)
}
try write(times,args[3]);try write(witness,args[4])
