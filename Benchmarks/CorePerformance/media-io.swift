// SPDX-License-Identifier: MIT
// Run only on a generated PCM fixture. WaveInfoTags verifies every copied byte.
import Foundation
import EditingCore

let args = CommandLine.arguments
precondition(args.count == 5)
let source = URL(fileURLWithPath: args[1])
let directory = URL(fileURLWithPath: args[2], isDirectory: true)
let timesPath = URL(fileURLWithPath: args[3])
let repeats = Int(args[4])!
precondition((1...20).contains(repeats))
let fields = MediaTagFields(title: "Synthetic buffer diagnostic", comment: "Not music; generated PCM")
var samples = [Double]()
let fm = FileManager.default
for i in 0...repeats {
    let output = directory.appendingPathComponent(String(format: "copy-%02d.wav", i))
    let start = DispatchTime.now().uptimeNanoseconds
    try WaveInfoTags.copy(from: source, to: output, applying: fields)
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    precondition(try! WaveInfoTags.read(from: output) == fields)
    if i > 0 { samples.append(Double(elapsed) / 1e6) }
    if i != repeats { try fm.removeItem(at: output) }
}
let raw = try JSONSerialization.data(withJSONObject: samples, options: [.prettyPrinted])
try raw.write(to: timesPath, options: .withoutOverwriting)
