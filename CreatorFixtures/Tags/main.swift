// SPDX-License-Identifier: MIT
// Build only in the isolated media tag proof, using the same EditingCore.
import Foundation
import EditingCore

let source = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = URL(fileURLWithPath: CommandLine.arguments[2])
var update = MediaTagFields(title: "Кадр 2", artist: "Лина", album: "Desk",
                            genre: "Documentary", date: "2026", comment: "日本語",
                            copyright: "© 2026")
switch source.pathExtension {
case "jpg":
    update.album = ""
    update.genre = ""
    update.date = ""
    try JPEGInfoTags.copy(from: source, to: destination, applying: update)
case "m4a", "mp4":
    try MovieInfoTags.copy(from: source, to: destination, applying: update)
case "wav":
    try WaveInfoTags.copy(from: source, to: destination, applying: update)
default:
    throw CocoaError(.fileReadUnsupportedScheme)
}
