// SPDX-License-Identifier: MIT
// Build against exactly SoundShelf.swift and SoundShelfSearch.swift from each
// revision. Metadata-only synthetic library, no file opens or audio decoding.
import Foundation

struct Row: Decodable {
    let title: String
    let suffix: String
    let tags: [String]
    let favorite: Bool
    let seconds: Double
    let bytes: Int64
    let date: Double
}
let args = CommandLine.arguments
precondition(args.count == 6 && args[1] == "check" && args[5] == "1")
let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: URL(fileURLWithPath:args[2])))
precondition(rows.count == SoundShelf.maximumItems)
let items = try rows.enumerated().map { i, row in
    try SoundShelf.Item(id: UUID(uuidString: String(format:"00000000-0000-4000-8000-%012llX",Int64(i)))!,
        title: row.title, duration: row.seconds, bytes: row.bytes, fileExtension: row.suffix,
        digest: Data([UInt8(i>>8),UInt8(i&255)] + Array(repeating:0,count:30)),
        added:Date(timeIntervalSince1970:row.date))
        .editing(title:row.title,tags:row.tags,favorite:row.favorite)
}

func queries(_ index: SoundShelfSearch) -> [[SoundShelf.Item]] {
    var result = [[SoundShelf.Item]]()
    for sort in SoundShelfSearch.Sort.allCases {
        for (text, favorites, tag) in [
            ("", false, nil), ("", true, nil), ("beat", false, nil),
            ("café", false, "night"), ("m4a", true, nil), ("absent", false, "rain")
        ] as [(String, Bool, String?)] {
            result.append(index.results(query: text, favorites: favorites, tag: tag, sort: sort))
        }
    }
    return result
}

let warm = SoundShelfSearch(items)
let start = DispatchTime.now().uptimeNanoseconds
let search = SoundShelfSearch(items)
let built = DispatchTime.now().uptimeNanoseconds - start
let expected = queries(warm)
let searchStart = DispatchTime.now().uptimeNanoseconds
let found = queries(search)
let elapsed = DispatchTime.now().uptimeNanoseconds - searchStart
precondition(found == expected && found.count == 30 && found[0].count == items.count)
precondition(search.tags == warm.tags && search.bytes == warm.bytes && search.count == warm.count)
func write(_ value: Any, to path: String) throws {
    try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted])
        .write(to: URL(fileURLWithPath:path), options:.withoutOverwriting)
}
try write(["sound_shelf_rebuild":[Double(built)/1e6],"sound_shelf_30_queries":[Double(elapsed)/1e6]],to:args[3])
// Each ID identifies the same deterministic fixture row. Include tags and all
// query orderings, not just hit counts, and compare complete Item arrays above.
try write(["ids":found.map{$0.map{$0.id.uuidString}}, "tags":search.tags,
           "count":search.count,"bytes":search.bytes],to:args[4])
