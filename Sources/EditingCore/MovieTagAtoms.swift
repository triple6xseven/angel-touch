// SPDX-License-Identifier: MIT
import Foundation

private typealias Issue = MovieInfoTags.Issue

/// Absolute offsets in the bounded, zero-based moov buffer. Descend only
/// through known containers. Opaque items (artwork, encoder, etc.) survive
/// byte for byte, regardless of their internal data encoding.
private struct MovieBox {
    let name: String
    let range: Range<Int>
    var start: Int { range.lowerBound + 8 }
    var length: Int { range.upperBound - start }

    func children(_ bytes: Data, skip: Int = 0) throws -> [MovieBox] {
        guard skip <= length else { throw Issue.invalid }
        var result: [MovieBox] = []
        var cursor = start + skip
        while cursor < range.upperBound {
            let remaining = range.upperBound - cursor
            guard remaining >= 8, result.count < 4096 else { throw Issue.invalid }
            let size = MovieInfoTags.word(bytes, cursor)
            guard size >= 8, size <= remaining else { throw Issue.invalid }
            result.append(MovieBox(name: MovieInfoTags.code(bytes, cursor + 4), range: cursor..<(cursor + size)))
            cursor += size
        }
        return result
    }
}

private extension Array where Element == MovieBox {
    func unique(_ name: String) throws -> MovieBox? {
        let matches = filter { $0.name == name }
        guard matches.count <= 1 else { throw Issue.unsupported }
        return matches.first
    }

    func required(_ name: String, minimum: Int = 0) throws -> MovieBox {
        guard let item = try unique(name), item.length >= minimum else { throw Issue.invalid }
        return item
    }
}

extension MovieInfoTags {
    struct MovieTagAtoms {
        let fields: MediaTagFields
        let bytes: Data
        private let parents: [MovieBox]
        private let items: [MovieBox]
        private static let names: [(String, MediaTagFields.Field)] = [
            ("©nam", .title), ("©ART", .artist), ("©alb", .album), ("©gen", .genre),
            ("©day", .date), ("©cmt", .comment), ("cprt", .copyright)
        ]

        init(bytes: Data, media: Range<Int>) throws {
            guard bytes.startIndex == 0, bytes.count >= 8, word(bytes, 0) == bytes.count,
                  code(bytes, 4) == "moov" else { throw Issue.invalid }
            let root = MovieBox(name: "moov", range: 0..<bytes.count)
            let movie = try root.children(bytes)
            let tracks = movie.filter { $0.name == "trak" }
            guard (1...32).contains(tracks.count),
                  movie.allSatisfy({ ["mvhd", "trak", "udta", "iods", "free", "skip"].contains($0.name) }) else {
                throw Issue.unsupported
            }
            _ = try movie.required("mvhd", minimum: 100)
            for track in tracks { try Self.checkTrack(track, bytes: bytes, media: media) }

            var path = [root]
            var entries: [MovieBox] = []
            if let user = try movie.unique("udta") {
                path.append(user)
                let children = try user.children(bytes)
                try Self.checkNames(children, outsideList: true)
                if let meta = try children.unique("meta") {
                    path.append(meta)
                    guard meta.length >= 4, word(bytes, meta.start) == 0 else { throw Issue.unsupported }
                    let members = try meta.children(bytes, skip: 4)
                    let handler = try members.required("hdlr", minimum: 24)
                    guard members.allSatisfy({ ["hdlr", "ilst", "free", "skip"].contains($0.name) }),
                          word(bytes, handler.start) == 0,
                          code(bytes, handler.start + 8) == "mdir" else { throw Issue.unsupported }
                    if let list = try members.unique("ilst") {
                        path.append(list)
                        entries = try list.children(bytes)
                    }
                }
            }

            try Self.checkNames(entries, outsideList: false)
            var tags = MediaTagFields()
            for (name, field) in Self.names {
                guard let entry = try entries.unique(name) else { continue }
                let parts = try entry.children(bytes)
                let value = try parts.required("data", minimum: 8)
                guard parts.count == 1, word(bytes, value.start) == 1,
                      word(bytes, value.start + 4) == 0,
                      value.length - 8 <= MediaTagFormat.movie.limit(field) else { throw Issue.unsupported }
                let utf8 = bytes[(value.start + 8)..<value.range.upperBound]
                guard let text = String(bytes: utf8, encoding: .utf8), text.utf8.elementsEqual(utf8) else {
                    throw Issue.invalid
                }
                tags[field] = text
            }
            guard tags.isValid else { throw Issue.invalid }
            self.bytes = bytes
            fields = tags
            parents = path
            items = entries
        }

        // A second representation can shadow an edit. Do not silently
        // change one of two competing values, or guess a numeric genre.
        private static func checkNames(_ entries: [MovieBox], outsideList: Bool) throws {
            for entry in entries {
                guard !["gnre", "©cpy", "©aut"].contains(entry.name),
                      !(outsideList && names.contains(where: { $0.0 == entry.name })) else {
                    throw Issue.unsupported
                }
            }
        }

        func applying(_ tags: MediaTagFields) throws -> Data {
            var body = Data()
            var retained = Set<String>()
            for entry in items {
                if let (_, field) = Self.names.first(where: { $0.0 == entry.name }) {
                    let value = tags[field]
                    retained.insert(entry.name)
                    if value.isEmpty { continue }
                    if !value.utf8.elementsEqual(fields[field].utf8) {
                        body.append(Self.item(entry.name, value))
                        continue
                    }
                }
                body.append(bytes[entry.range])
            }
            for (name, field) in Self.names where !retained.contains(name) && !tags[field].isEmpty {
                body.append(Self.item(name, tags[field]))
            }

            guard let target = parents.last else { throw Issue.invalid }
            let replaced: Range<Int>
            if target.name == "ilst" {
                replaced = target.start..<target.range.upperBound
            } else {
                if body.isEmpty { return bytes }
                replaced = target.range.upperBound..<target.range.upperBound
                body = box("ilst", body)
                if target.name != "meta" {
                    var handler = Data(repeating: 0, count: 8)
                    handler.append(Data("mdirappl".utf8))
                    handler.append(Data(repeating: 0, count: 9))
                    body = box("meta", encoded(0) + box("hdlr", handler) + body)
                }
                if target.name == "moov" { body = box("udta", body) }
            }
            let delta = body.count - replaced.count
            guard bytes.count + delta <= maximumMovieBytes else { throw Issue.unsupported }
            var result = bytes
            result.replaceSubrange(replaced, with: body)
            for ancestor in parents {
                let position = ancestor.range.lowerBound
                result.replaceSubrange(position..<(position + 4), with: encoded(ancestor.range.count + delta))
            }
            return result
        }

        private static func item(_ name: String, _ text: String) -> Data {
            box(name, box("data", encoded(1) + encoded(0) + Data(text.utf8)))
        }
    }
}

private extension MovieInfoTags.MovieTagAtoms {
    // Limit this writer to local, single-description, clear tracks. A
    // reference movie must never cause us to publish a remote reference
    // or to validate offsets against the wrong media extent.
    static func checkTrack(_ track: MovieBox, bytes: Data, media: Range<Int>) throws {
        let children = try track.children(bytes)
        _ = try children.required("tkhd", minimum: 84)
        let mdia = try children.required("mdia").children(bytes)
        _ = try mdia.required("mdhd", minimum: 24)
        let handler = try mdia.required("hdlr", minimum: 24)
        let type = MovieInfoTags.code(bytes, handler.start + 8)
        let minf = try mdia.required("minf").children(bytes)
        let refs = try minf.required("dinf").children(bytes).required("dref", minimum: 8)
        let local = try refs.children(bytes, skip: 8)
        guard MovieInfoTags.word(bytes, refs.start) == 0, MovieInfoTags.word(bytes, refs.start + 4) == 1,
              local.count == 1, local[0].name == "url ", local[0].length == 4,
              MovieInfoTags.word(bytes, local[0].start) == 1 else { throw Issue.unsupported }

        let tables = try minf.required("stbl").children(bytes)
        guard !tables.contains(where: { ["senc", "saiz", "saio", "stz2"].contains($0.name) }) else {
            throw Issue.unsupported
        }
        let description = try tables.required("stsd", minimum: 8)
        let entries = try description.children(bytes, skip: 8)
        guard MovieInfoTags.word(bytes, description.start) == 0,
              MovieInfoTags.word(bytes, description.start + 4) == 1, entries.count == 1,
              let entry = entries.first, entry.length >= 8,
              MovieInfoTags.word(bytes, entry.start + 4) == 1 else { throw Issue.unsupported }
        switch type {
        case "soun" where ["mp4a", "alac", "ac-3", "ec-3", "Opus", "fLaC"].contains(entry.name): break
        case "vide" where ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe", "mp4v", "av01", "vp09"].contains(entry.name): break
        default: throw Issue.unsupported
        }
        try checkChunks(tables, bytes: bytes, media: media)
    }

    // Validate the entire sample extent, not only the first byte of a
    // chunk. In particular, a bogus table cannot point at the old moov.
    static func checkChunks(_ tables: [MovieBox], bytes: Data, media: Range<Int>) throws {
        func value(_ offset: Int) -> Int { MovieInfoTags.word(bytes, offset) }
        let offsets = tables.filter { $0.name == "stco" || $0.name == "co64" }
        let sizes = try tables.required("stsz", minimum: 12)
        let map = try tables.required("stsc", minimum: 8)
        guard offsets.count == 1, let table = offsets.first, table.length >= 8,
              value(table.start) == 0, value(map.start) == 0, value(sizes.start) == 0 else {
            throw Issue.invalid
        }
        let width = table.name == "stco" ? 4 : 8
        let chunks = value(table.start + 4)
        let runs = value(map.start + 4)
        let fixed = value(sizes.start + 4)
        let samples = value(sizes.start + 8)
        guard chunks > 0, table.length == 8 + width * chunks, runs > 0, map.length == 8 + 12 * runs,
              value(map.start + 8) == 1, samples > 0,
              sizes.length == 12 + (fixed == 0 ? samples * 4 : 0) else { throw Issue.invalid }

        var sample = 0
        var end = media.lowerBound
        for run in 0..<runs {
            let entry = map.start + 8 + run * 12
            let first = value(entry)
            let next = run + 1 == runs ? chunks + 1 : value(entry + 12)
            let perChunk = value(entry + 4)
            guard first >= 1, next > first, next <= chunks + 1, value(entry + 8) == 1,
                  perChunk > 0, perChunk <= (samples - sample) / (next - first) else { throw Issue.invalid }
            for chunk in first..<next {
                if chunk.isMultiple(of: 512) { try Task.checkCancellation() }
                let location = table.start + 8 + (chunk - 1) * width
                guard width == 4 || value(location) == 0 else { throw Issue.invalid }
                let start = value(location + width - 4)
                guard start >= end, start < media.upperBound else { throw Issue.invalid }
                end = start
                if fixed > 0 {
                    guard perChunk <= (media.upperBound - end) / fixed else { throw Issue.invalid }
                    end += perChunk * fixed
                    sample += perChunk
                } else {
                    for _ in 0..<perChunk {
                        if sample.isMultiple(of: 1024) { try Task.checkCancellation() }
                        let size = value(sizes.start + 12 + sample * 4)
                        guard size > 0, size <= media.upperBound - end else { throw Issue.invalid }
                        end += size
                        sample += 1
                    }
                }
            }
        }
        guard sample == samples else { throw Issue.invalid }
    }
}
