// SPDX-License-Identifier: MIT
// Synthetic diagnostic workloads only; no customer media, hardware test or FPS claim.
import Foundation
import EditingCore

func uid(_ value: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-4000-8000-%012llX", Int64(value)))!
}

func json(_ value: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted])
}

let arguments = CommandLine.arguments
precondition(arguments.count >= 3)
let fixture = URL(fileURLWithPath: arguments[2])
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]

if arguments[1] == "make" {
    let assets = (0..<32).map { i in
        MediaAsset(id: uid(100 + i), filename: "asset-\(i).mov", kind: .video, durationTicks: 600,
                   captionCues: (0..<120).map { c in
                       CaptionCue(id: uid(1_000 + i * 120 + c), startTicks: Int64(c) * 2,
                                  durationTicks: 2, text: "Cue \(i)/\(c)")
                   })
    }
    let project = Project(assets: assets, clips: [Clip(id: uid(9_000), assetID: assets[0].id, sourceDurationTicks: 60)])
    let document = try ProjectDocument(legacy: project)
    var envelope = try JSONSerialization.jsonObject(with: encoder.encode(document)) as! [String: Any]
    let template = (envelope["sequences"] as! [[String: Any]])[0]
    var rows = [[String: Any]]()
    for i in 0..<32 {
        var row = template
        row["id"] = uid(10_000+i).uuidString
        row["title"] = "Sequence \(i)"
        var timeline = row["timeline"] as! [String: Any]
        var clips = timeline["clips"] as! [[String: Any]]
        clips[0]["id"] = uid(11_000+i).uuidString
        timeline["clips"] = clips
        row["timeline"] = timeline
        rows.append(row)
    }
    envelope["sequences"] = rows
    envelope["activeSequenceID"] = rows[0]["id"]
    let value = try JSONDecoder().decode(ProjectDocument.self, from: json(envelope))
    try encoder.encode(value).write(to: fixture, options: .withoutOverwriting)
} else {
    precondition(arguments.count == 6 && arguments[1] == "check")
    let runs = Int(arguments[5])!
    precondition((1...20).contains(runs))
    var timings = [String: [Double]]()
    var witness = [String: Any]()

    func measure<T: Equatable>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let warm = try body()
        var samples = [Double]()
        for _ in 0..<runs {
            let begin = DispatchTime.now().uptimeNanoseconds
            let result = try body()
            let elapsed = DispatchTime.now().uptimeNanoseconds - begin
            precondition(result == warm, "Result changed during repeats: \(name)")
            samples.append(Double(elapsed) / 1e6)
        }
        timings[name] = samples
        return warm
    }

    let assets = (0..<512).map {
        MediaAsset(id: uid(20_000+$0), filename: "f\($0).mov", kind: .video, durationTicks: 600)
    }
    let clips = (0..<8192).map {
        Clip(id: uid(30_000+$0), assetID: assets[$0 % 512].id,
             sourceDurationTicks: 600, timelineStartTicks: Int64($0) * 600)
    }
    let cuts = (8063..<8191).map {
        ClipTransition(fromClipID: clips[$0].id, toClipID: clips[$0+1].id, durationTicks: 360)
    }
    let p = Project(assets: assets, clips: clips, transitions: cuts)
    let accepted = measure("transition_prune") { var q = p; q.pruneTransitions(); return q.transitions }
    precondition(accepted == cuts)
    witness["transition_prune"] = try JSONSerialization.jsonObject(with: encoder.encode(accepted))
    // Inspector calls in the last section: exact adjacency and neighboring
    // transition limits, including a cut without its own transition.
    let inspectorIDs = [clips[8063].id, clips[8100].id, clips[8191].id]
    let predecessors = measure("transition_predecessor") {
        inspectorIDs.map { p.previousPicture(before: $0)?.id }
    }
    precondition(predecessors == [clips[8062].id, clips[8099].id, clips[8190].id])
    let limits = measure("transition_maximum") {
        inspectorIDs.map { p.maximumTransitionDuration(into: $0) }
    }
    precondition(limits == [840, 840, 840])
    witness["transition_predecessor"] = predecessors.map { $0!.uuidString }
    witness["transition_maximum"] = limits.map { $0! }

    let plan = VelocityPlan(pieces: (0..<256).map {
        VelocityPiece(sourceTicks: 600, timelineTicks: $0 % 2 == 0 ? 300 : 1200)!
    })!
    var source = Clip(id: uid(50_000), assetID: uid(50_001), sourceDurationTicks: plan.sourceDuration,
                      timelineStartTicks: Int64.max-plan.timelineDuration)
    source.velocityPlan = plan
    let markers = (0..<1024).map { BeatMarker(time: Double($0)*0.25, strength: 0.8) }
    let guide = BeatGuide(analysis: .init(markers: markers, estimatedBPM: nil), sourceClip: source)!
    let fractions = measure("velocity_guide") { guide.timelineTicks.map { guide.fraction(of: $0)! } }
    precondition(fractions.count == 1024)
    witness["velocity_guide"] = fractions.map { String($0.bitPattern, radix: 16) }

    func audio(_ level: (Int) -> Double) -> [HighlightSample] {
        (0..<15000).map { i in HighlightSample(time: (Double(i)+0.5)*0.02, audioRMS: level(i)) }
    }
    let scenarios: [(String, [HighlightSample])] = [
        ("beat_silence", audio { _ in 0 }),
        ("beat_tone", audio { _ in 0.9 }),
        ("beat_pulse", audio { $0 % 25 < 3 ? 0.4 : 0.02 })
    ]
    for (name, samples) in scenarios {
        let analysis = measure(name) { BeatAnalyzer.analyze(samples: samples, duration: 300) }
        precondition(analysis.markers.count == (name == "beat_pulse" ? 599 : 0))
        witness[name] = [
            "markers": analysis.markers.map { [String($0.time.bitPattern, radix: 16), String($0.strength.bitPattern, radix: 16)] },
            "bpm": analysis.estimatedBPM.map { String($0.bitPattern, radix: 16) } as Any? ?? NSNull()
        ]
    }
    let bytes = try Data(contentsOf: fixture)
    let document = try measure("document_decode") { try JSONDecoder().decode(ProjectDocument.self, from: bytes) }
    precondition(document.sequences.count == 32)
    _ = try measure("document_validate") { try document.validate(); return true }
    let encoded = try measure("document_encode") { try encoder.encode(document) }
    precondition(encoded == bytes)
    witness["document"] = encoded.base64EncodedString()

    let manifest = try PortableDraftManifest(title: "Synthetic benchmark", document: document,
        originals: document.assets.map { .init(id: $0.id, byteCount: 4096) })
    // Canonicalize outside measured intervals: default Codable JSON key order
    // is not a byte contract for this manifest.
    let manifestData = try manifest.encoded()
    let manifestRead = try measure("manifest_decode") { try PortableDraftManifest.decode(manifestData) }
    precondition(manifestRead == manifest)
    var encodeSamples = [Double]()
    for _ in 0..<runs {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try manifest.encoded()
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        precondition(try! PortableDraftManifest.decode(result) == manifest)
        encodeSamples.append(Double(elapsed) / 1e6)
    }
    timings["manifest_encode"] = encodeSamples
    let report = try measure("backup_preflight") {
        try BackupPreflight.evaluate(document: document, title: "Synthetic benchmark") { _ in .bytes(4096) }
    }
    precondition(report.fitsFormat)
    witness["manifest"] = try JSONSerialization.jsonObject(with: encoder.encode(manifestRead))
    witness["backup_preflight"] = [
        "originalCount": report.originalCount, "payloadBytes": report.payloadBytes!,
        "manifestBytes": report.manifestBytes!, "archiveBytes": report.archiveBytes!,
        "clipCounts": report.items.map(\.clipCount)
    ]
    try json(timings).write(to: URL(fileURLWithPath: arguments[3]), options: .withoutOverwriting)
    try json(witness).write(to: URL(fileURLWithPath: arguments[4]), options: .withoutOverwriting)
}
