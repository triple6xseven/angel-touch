// SPDX-License-Identifier: MIT
import Foundation

/// Edits just the seven UTF-8 LIST/INFO strings in a local RIFF WAVE file.
/// Audio and unrelated chunks retain their original bytes and file offsets.
/// Other metadata, including BWF and iXML, is outside the scope of this edit.
public enum WaveInfoTags {
    private enum Issue: Error { case unsupported, invalid, tooLarge, verification }
    private typealias Reader = MediaTagIO.Reader
    private typealias Field = MediaTagFields.Field
    private static let maximumInfoBytes = 1_048_576
    private static let maximumTags = 512
    private static let maximumChunks = 4_096
    private static let ids: [(String, Field)] = [
        ("INAM", .title), ("IART", .artist), ("IPRD", .album), ("IGNR", .genre),
        ("ICRD", .date), ("ICMT", .comment), ("ICOP", .copyright)
    ]

    public static func read(from url: URL) throws -> MediaTagFields {
        try Task.checkCancellation()
        return try MediaTagIO.read(url) { try scan($0).fields }
    }

    /// Synchronous, cancellable streaming operation. Run on the caller's
    /// background worker and only publish the new URL after this returns.
    public static func copy(from url: URL, to output: URL, applying fields: MediaTagFields) throws {
        try Task.checkCancellation()
        guard fields.isValid else { throw Issue.invalid }
        try MediaTagIO.read(url) { source in
            let layout = try scan(source)
            let parts = try layout.rewrite(size: source.count, applying: fields)
            try MediaTagIO.write(to: output, source: source) { destination in
                for part in parts where part.count > 0 {
                    switch part {
                    case .original(let range): try source.copy(range, to: destination)
                    case .new(let data): try destination.append(data)
                    }
                }
            } verify: { copy in
                guard try scan(copy).fields == fields else { throw Issue.verification }
                // Compare every byte, including the last audio block, unknown
                // chunks and padding. No digest or decoder tolerance involved.
                var offset = 0
                for part in parts where part.count > 0 {
                    switch part {
                    case .original(let range):
                        guard try source.equals(range, other: copy, at: offset) else { throw Issue.verification }
                    case .new(let data):
                        guard try copy.bytes(at: offset, count: data.count) == data else { throw Issue.verification }
                    }
                    offset += part.count
                }
                guard offset == copy.count else { throw Issue.verification }
            }
        }
    }

    private enum Part {
        case original(Range<Int>), new(Data)

        var count: Int {
            switch self {
            case .original(let range): range.count
            case .new(let data): data.count
            }
        }
    }

    private struct Layout {
        var fields = MediaTagFields()
        var info: Range<Int>?
        var tags: [(field: Field?, raw: Data)] = []
        var chunks = 0

        func rewrite(size: Int, applying next: MediaTagFields) throws -> [Part] {
            let old = info ?? size..<size
            let updated = try newList(applying: next)
            // Do not move any following chunk or leave the old text hidden in
            // unused space. A resized interior LIST becomes zero-filled JUNK.
            // A trailing LIST can always be replaced without further growth.
            let move = old.upperBound < size && updated.count != old.count
            let replacement = move ? chunk("JUNK", Data(repeating: 0, count: old.count - 8)) : updated
            let appended = move ? updated : Data()
            let adding = info == nil || move
            let total = size - old.count + replacement.count + appended.count
            guard total <= 2_147_483_648, !adding || updated.isEmpty || chunks < maximumChunks
            else { throw Issue.tooLarge }
            let header = Data("RIFF".utf8) + little(total - 8)
            return [.new(header), .original(8..<old.lowerBound), .new(replacement),
                    .original(old.upperBound..<size), .new(appended)]
        }

        func newList(applying next: MediaTagFields) throws -> Data {
            var body = Data("INFO".utf8)
            var retained = Set<Field>()
            var count = 0
            for tag in tags {
                if let field = tag.field {
                    guard !next[field].isEmpty,
                          fields[field].utf8.elementsEqual(next[field].utf8) else { continue }
                    retained.insert(field)
                }
                body += tag.raw
                count += 1
            }
            for (id, field) in ids where !retained.contains(field) && !next[field].isEmpty {
                body += chunk(id, Data(next[field].utf8) + Data([0]))
                count += 1
            }
            guard count <= maximumTags, body.count <= maximumInfoBytes else { throw Issue.tooLarge }
            return count == 0 ? Data() : chunk("LIST", body)
        }
    }

    private static func scan(_ file: Reader) throws -> Layout {
        guard file.count >= 12 else { throw Issue.invalid }
        let header = [UInt8](try file.bytes(at: 0, count: 12))
        guard header.prefix(4).elementsEqual("RIFF".utf8), header.suffix(4).elementsEqual("WAVE".utf8),
              u32(header, 4) == file.count - 8 else { throw Issue.unsupported }
        var result = Layout()
        var stride: Int?
        var frames: Int?
        var fact: Int?
        try walk(file, in: 12..<file.count, limit: maximumChunks) { id, data, whole in
            result.chunks += 1
            switch id {
            case "fmt ":
                guard stride == nil else { throw Issue.invalid }
                stride = try frameSize(file, in: data)
            case "data":
                guard let stride, frames == nil, !data.isEmpty, data.count % stride == 0
                else { throw Issue.invalid }
                frames = data.count / stride
            case "fact":
                guard fact == nil, data.count >= 4 else { throw Issue.invalid }
                fact = u32([UInt8](try file.bytes(at: data.lowerBound, count: 4)), 0)
            case "LIST":
                guard data.count >= 4 else { throw Issue.invalid }
                let type = try file.bytes(at: data.lowerBound, count: 4)
                guard !type.elementsEqual("wavl".utf8) else { throw Issue.unsupported }
                guard type.elementsEqual("INFO".utf8) else { return }
                guard result.info == nil, data.count <= maximumInfoBytes else { throw Issue.unsupported }
                result.info = whole
                try readInfo(file, in: (data.lowerBound + 4)..<data.upperBound, into: &result)
            case "CSET":
                guard data.count == 8,
                      u16([UInt8](try file.bytes(at: data.lowerBound, count: 2)), 0) == 65_001
                else { throw Issue.unsupported }
            case "id3 ", "ID3 ", "ds64", "slnt", "RIFF":
                // Refuse ambiguous alternate tags or multiplexed audio layouts.
                throw Issue.unsupported
            default: break
            }
        }
        guard let frames, fact == nil || fact == frames, result.fields.isValid else { throw Issue.invalid }
        return result
    }

    private static func readInfo(_ file: Reader, in range: Range<Int>, into layout: inout Layout) throws {
        var seen = Set<Field>()
        try walk(file, in: range, limit: maximumTags) { id, data, whole in
            let field = ids.first { $0.0 == id }?.1
            let raw = try file.bytes(at: whole.lowerBound, count: whole.count)
            if let field {
                guard seen.insert(field).inserted, data.count <= 2_001 else { throw Issue.invalid }
                var bytes = raw.dropFirst(8).prefix(data.count)
                // Accept legacy unterminated UTF-8 as well. Keep its exact
                // bytes when unchanged. Never silently truncate at a NUL.
                if bytes.last == 0 { bytes = bytes.dropLast() }
                guard !bytes.contains(0), let text = String(bytes: bytes, encoding: .utf8)
                else { throw Issue.invalid }
                layout.fields[field] = text
            }
            layout.tags.append((field, raw))
        }
    }

    /// Validate the stored format, byte rate and whole-frame alignment before
    /// copying. The data chunk is never loaded while inspecting tags.
    private static func frameSize(_ file: Reader, in range: Range<Int>) throws -> Int {
        guard [16, 18, 40].contains(range.count) else { throw Issue.unsupported }
        let bytes = [UInt8](try file.bytes(at: range.lowerBound, count: range.count))
        var code = u16(bytes, 0)
        let channels = u16(bytes, 2)
        let rate = u32(bytes, 4)
        let stride = u16(bytes, 12)
        let bits = u16(bytes, 14)
        if code == 0xfffe {
            let suffix: [UInt8] = [0,0,16,0,128,0,0,170,0,56,155,113]
            guard bytes.count == 40, u16(bytes, 16) == 22, bytes.suffix(12).elementsEqual(suffix)
            else { throw Issue.unsupported }
            code = u32(bytes, 24)
            let valid = u16(bytes, 18)
            let mask = u32(bytes, 20)
            guard valid > 0, valid <= bits, code != 3 || valid == bits,
                  mask == 0 || mask.nonzeroBitCount == channels else { throw Issue.invalid }
        } else {
            guard bytes.count == 16 || (bytes.count == 18 && u16(bytes, 16) == 0)
            else { throw Issue.unsupported }
        }
        guard (code == 1 && [8, 16, 24, 32].contains(bits)) || (code == 3 && bits == 32),
              (1...8).contains(channels), (8_000...384_000).contains(rate),
              stride == channels * (bits / 8), u32(bytes, 8) == rate * stride
        else { throw Issue.unsupported }
        return stride
    }

    /// RIFF chunk sizes exclude the 8-byte header and the optional alignment
    /// byte. Both still have to fit in their immediate enclosing chunk.
    private static func walk(_ file: Reader, in range: Range<Int>, limit: Int,
                             visit: (String, Range<Int>, Range<Int>) throws -> Void) throws {
        var start = range.lowerBound
        var count = 0
        while start < range.upperBound {
            try Task.checkCancellation()
            guard count < limit, range.upperBound - start >= 8 else { throw Issue.invalid }
            let header = [UInt8](try file.bytes(at: start, count: 8))
            let size = u32(header, 4)
            let end = start + 8 + size
            let next = end + (size & 1)
            guard next <= range.upperBound else { throw Issue.invalid }
            let id = String(decoding: header.prefix(4), as: UTF8.self)
            try visit(id, (start + 8)..<end, start..<next)
            start = next
            count += 1
        }
    }

    private static func u16(_ bytes: [UInt8], _ i: Int) -> Int {
        Int(bytes[i]) | (Int(bytes[i+1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ i: Int) -> Int {
        u16(bytes, i) | (u16(bytes, i+2) << 16)
    }

    private static func little(_ n: Int) -> Data {
        withUnsafeBytes(of: UInt32(n).littleEndian) { Data($0) }
    }

    private static func chunk(_ id: String, _ payload: Data) -> Data {
        var data = Data(id.utf8) + little(payload.count) + payload
        if payload.count % 2 == 1 { data.append(0) }
        return data
    }
}
