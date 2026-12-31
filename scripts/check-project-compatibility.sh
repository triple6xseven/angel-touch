#!/usr/bin/env bash
# Compare two real Linux SwiftPM readers without modifying either checkout.
# Intended for the v1...11 reader and the v12/v13 creative/multizone reader.
# First run swift build in both checkouts with the same Swift toolchain. Pass their debug binary directories
# (swift build --show-bin-path) in prior/current order.
set -euo pipefail
if [[ $# != 2 ]]; then
    echo "Usage: $0 PRIOR_DEBUG_BIN_DIR CURRENT_DEBUG_BIN_DIR" >&2
    exit 2
fi
prior="$(cd "$1" && pwd)"
current="$(cd "$2" && pwd)"
for bin in "$prior" "$current"; do
    test -f "$bin/Modules/EditingCore.swiftmodule" || {
        echo "Build EditingCore first: $bin" >&2; exit 2;
    }
done
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/write.swift" <<'SWIFT'
import Foundation
import EditingCore
let root=URL(fileURLWithPath:CommandLine.arguments[1])
let photo=MediaAsset(filename:"synthetic.png",kind:.image,durationTicks:1800)
let a=Clip(assetID:photo.id,sourceDurationTicks:600)
let b=Clip(assetID:photo.id,sourceDurationTicks:600,timelineStartTicks:600)
let original=Project(assets:[photo],clips:[a,b])
func save(_ name:String,_ p:Project) throws {
    let dir=root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    try JSONEncoder().encode(p).write(to:dir.appendingPathComponent("flat.json"))
    var doc=try ProjectDocument(legacy:p)
    let edited=doc.activeSequenceID
    _=try doc.create(title:"Unedited active sequence",canvasWidth:1080,canvasHeight:1920)
    precondition(edited != doc.activeSequenceID)
    try JSONEncoder().encode(doc).write(to:dir.appendingPathComponent("document.json"))
    let manifest=try PortableDraftManifest(title:"Compatibility",document:doc,originals:[.init(id:photo.id,byteCount:100)])
    try manifest.encoded().write(to:dir.appendingPathComponent("manifest.json"))
}
try save("legacy",original)
var black=original
try black.setDip(into:b.id,durationTicks:240)
try save("black",black)
var dual=black
dual.clips[0].visualLayout=ClipVisualLayout(webcam:.full)
try save("dual",dual)
var creative=original
try creative.setTransition(into:b.id,durationTicks:240,style:.white)
try save("creative",creative)
var multi=original
multi.clips[0].visualLayout=ClipVisualLayout(webcam:.full,extraWindows:[.full,.full])
try save("multi",multi)
try multi.setTransition(into:b.id,durationTicks:240,style:.softBlur)
try save("combined",multi)
SWIFT
cat > "$tmp/read.swift" <<'SWIFT'
import Foundation
import EditingCore
let root=URL(fileURLWithPath:CommandLine.arguments[1])
let newer=CommandLine.arguments[2]=="new"
var count=0
for name in ["legacy","black","dual","creative","multi","combined"] {
    for kind in ["flat","document","manifest"] {
        let data=try Data(contentsOf:root.appendingPathComponent(name).appendingPathComponent(kind+".json"))
        let shouldOpen=newer || ["legacy","black","dual"].contains(name)
        var accepted=false
        do {
            switch kind {
            case "flat": _=try JSONDecoder().decode(Project.self,from:data)
            case "document":
                let doc=try JSONDecoder().decode(ProjectDocument.self,from:data)
                precondition(doc.sequences.count==2 && doc.activeProject.clips.isEmpty)
            default: _=try PortableDraftManifest.decode(data)
            }
            accepted=true
        } catch { print("\(name)/\(kind) rejected: \(error)") }
        precondition(accepted==shouldOpen,"\(name)/\(kind) accepted=\(accepted), expected=\(shouldOpen)")
        count+=1
    }
}
print("PASS \(count)/18 cases (\(newer ? "new" : "prior") reader)")
SWIFT
swiftc -I "$current/Modules" "$tmp/write.swift" "$current"/EditingCore.build/*.swift.o -o "$tmp/write"
swiftc -I "$current/Modules" "$tmp/read.swift" "$current"/EditingCore.build/*.swift.o -o "$tmp/read-new"
swiftc -I "$prior/Modules" "$tmp/read.swift" "$prior"/EditingCore.build/*.swift.o -o "$tmp/read-prior"
"$tmp/write" "$tmp"
"$tmp/read-new" "$tmp" new
"$tmp/read-prior" "$tmp" old
