// SPDX-License-Identifier: MIT
import Foundation

/// A narrow, offline iTunes-tag editor. Only self-contained, unfragmented
/// ISO movies with one media extent and conventional sound/video tracks
/// qualify. No codec is invoked and no sample table is rewritten.
public enum MovieInfoTags {
    enum Issue: Error { case unsupported, invalid, verification }

    static let maximumMovieBytes = 8 * 1024 * 1024

    public static func read(from url: URL) throws -> MediaTagFields {
        try MediaTagIO.read(url) { try Layout($0).movie.fields }
    }

    public static func copy(from url: URL, to output: URL, applying fields: MediaTagFields) throws {
        guard fields.isValid else { throw Issue.invalid }
        try MediaTagIO.read(url) { source in
            let layout = try Layout(source)
            let edited = try layout.movie.applying(fields)
            let old = layout.range
            let tail = old.upperBound..<source.count
            let move = !tail.isEmpty && old.count != edited.count
            let destination = move ? source.count : old.lowerBound
            let finalCount = move ? source.count + edited.count : source.count + edited.count - old.count
            guard finalCount <= 2 * 1024 * 1024 * 1024 else { throw Issue.unsupported }

            // Changing the size of a front-loaded moov cannot shift any
            // chunk, even by a single byte. Retire that extent as a free
            // box filled with zeroes, then append the new movie header.
            // Existing padding and unknown metadata are never scrubbed.
            let padding = move ? box("free", Data(repeating: 0, count: old.count - 8)) : Data()
            try MediaTagIO.write(to: output, source: source) { writer in
                try source.copy(0..<old.lowerBound, to: writer)
                try writer.append(move ? padding : edited)
                if !tail.isEmpty { try source.copy(tail, to: writer) }
                if move { try writer.append(edited) }
            } verify: { copy in
                let result = try Layout(copy)
                guard copy.count == finalCount, result.media == layout.media,
                      result.range.lowerBound == destination,
                      result.movie.fields == fields, result.movie.bytes == edited,
                      try source.equals(0..<old.lowerBound, other: copy, at: 0) else {
                    throw Issue.verification
                }
                if !tail.isEmpty {
                    guard try source.equals(tail, other: copy, at: old.upperBound) else {
                        throw Issue.verification
                    }
                }
                if move {
                    guard try copy.bytes(at: old.lowerBound, count: old.count) == padding else {
                        throw Issue.verification
                    }
                }
            }
        }
    }

    private struct Layout {
        let range: Range<Int>
        let media: Range<Int>
        let movie: MovieTagAtoms

        init(_ file: MediaTagIO.Reader) throws {
            var header: Range<Int>?
            var payload: Range<Int>?
            var offset = 0
            var boxes = 0
            while offset < file.count {
                try Task.checkCancellation()
                guard boxes < 256, file.count - offset >= 8 else { throw Issue.invalid }
                let prefix = try file.bytes(at: offset, count: 8)
                let name = code(prefix, 4)
                var size = word(prefix, 0)
                let extended = size == 1
                if extended {
                    guard name == "mdat" || name == "free", file.count - offset >= 16 else {
                        throw Issue.unsupported
                    }
                    let length = try file.bytes(at: offset + 8, count: 8)
                    guard word(length, 0) == 0 else { throw Issue.unsupported }
                    size = word(length, 4)
                }
                let start = offset + (extended ? 16 : 8)
                guard size >= start - offset, size <= file.count - offset,
                      (offset == 0) == (name == "ftyp") else { throw Issue.invalid }
                let end = offset + size
                switch name {
                case "ftyp":
                    guard (16...256).contains(size), size.isMultiple(of: 4) else { throw Issue.invalid }
                    let bytes = try file.bytes(at: start, count: size - 8)
                    let supported = ["M4A ", "M4V ", "isom", "mp41", "mp42", "avc1", "iso2", "iso4", "iso5", "iso6"]
                    guard supported.contains(code(bytes, 0)) else { throw Issue.unsupported }
                    for pos in stride(from: 8, to: bytes.count, by: 4) where code(bytes, pos) == "qt  " {
                        throw Issue.unsupported
                    }
                case "moov":
                    guard header == nil, size <= maximumMovieBytes else { throw Issue.unsupported }
                    header = offset..<end
                case "mdat":
                    guard payload == nil, start < end else { throw Issue.unsupported }
                    payload = start..<end
                case "free", "skip": break
                default: throw Issue.unsupported
                }
                boxes += 1
                offset = end
            }
            guard let header, let payload, boxes < 256 else { throw Issue.unsupported }
            range = header
            media = payload
            movie = try MovieTagAtoms(bytes: file.bytes(at: header.lowerBound, count: header.count),
                                      media: payload)
        }
    }

    // The caller has already checked the full 4-byte interval inside its
    // enclosing box. Decode Latin-1 identifiers without relying on a
    // platform's text codec for the non-UTF-8 copyright byte (0xA9).
    static func code(_ bytes: Data, _ pos: Int) -> String {
        String(decoding: bytes[pos..<(pos + 4)].map { UInt16($0) }, as: UTF16.self)
    }

    static func word(_ bytes: Data, _ pos: Int) -> Int {
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: pos, as: UInt32.self)))
        }
    }

    static func encoded(_ value: Int) -> Data {
        var big = UInt32(value).bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }

    static func box(_ name: String, _ body: Data) -> Data {
        encoded(body.count + 8) + Data(name.unicodeScalars.map { UInt8($0.value) }) + body
    }
}
