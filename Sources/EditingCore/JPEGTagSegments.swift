// SPDX-License-Identifier: MIT
import Foundation

/// Inspect the complete marker stream before moving any offsets. One frame,
/// no MPF, external image trailer, JUMBF or split Photoshop resources.
/// Entropy data remains compressed. Image decoding belongs to the host.
struct JPEGTagSegments {
    static let maximumBytes = 32 * 1024 * 1024
    let range: Range<Int>
    let app13: Data

    static func read(from source: MediaTagIO.Reader) throws -> Self {
        guard source.count <= maximumBytes else { throw JPEGTagIssue.unsupported }
        let data = try source.bytes(at: 0, count: source.count)
        return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let range = try locate(in: bytes)
            return Self(range: range, app13: data.subdata(in: range))
        }
    }

    private static func locate(in bytes: UnsafeRawBufferPointer) throws -> Range<Int> {
        guard bytes.count >= 4, bytes[0] == 255, bytes[1] == 216 else { throw JPEGTagIssue.unsupported }
        var index = 2, insertion = 2, segmentCount = 0
        var app13: Range<Int>?
        var channels = Set<UInt8>(), scanned = Set<UInt8>()
        var quantization = false, huffman = false, progressive = false
        var entropy: Int?
        while index < bytes.count {
            try Task.checkCancellation()
            if entropy != nil {
                while index < bytes.count, bytes[index] != 255 {
                    if index & 0x3ffff == 0 { try Task.checkCancellation() }
                    index += 1
                }
            }
            guard index < bytes.count, bytes[index] == 255 else { throw JPEGTagIssue.unsupported }
            let start = index
            repeat { index += 1 } while index < bytes.count && bytes[index] == 255 && index - start < 65536
            guard index < bytes.count else { throw JPEGTagIssue.unsupported }
            let marker = bytes[index]
            index += 1
            if let begin = entropy {
                if marker == 0, index == start + 2 { continue } // stuffed 0xff
                guard start > begin else { throw JPEGTagIssue.unsupported }
                if (0xd0...0xd7).contains(marker) {
                    entropy = index
                    continue
                }
                entropy = nil
            }

            segmentCount += 1
            guard segmentCount <= 8192 else { throw JPEGTagIssue.unsupported }
            if marker == 0xd9 {
                guard index == bytes.count, !channels.isEmpty, channels == scanned else {
                    throw JPEGTagIssue.unsupported
                }
                return app13 ?? (insertion..<insertion)
            }
            guard index + 2 <= bytes.count else { throw JPEGTagIssue.unsupported }
            let length = Int(bytes[index]) * 256 + Int(bytes[index + 1])
            guard length >= 2, index + length <= bytes.count else { throw JPEGTagIssue.unsupported }
            let markerOffset = index - 2
            let payload = index + 2
            index += length
            let size = length - 2
            switch marker {
            case 0xe0...0xef:
                guard scanned.isEmpty, marker != 0xeb else { throw JPEGTagIssue.unsupported }
                let body = bytes[payload..<index]
                if marker == 0xe2, !body.starts(with: "ICC_PROFILE\0".utf8) { throw JPEGTagIssue.unsupported }
                // Do not relocate later EXIF maker notes that may use absolute offsets.
                if marker == 0xe1, app13 != nil, body.starts(with: "Exif\0\0".utf8) {
                    throw JPEGTagIssue.unsupported
                }
                if marker == 0xed {
                    guard app13 == nil else { throw JPEGTagIssue.unsupported }
                    app13 = markerOffset..<index
                }
                insertion = index
            case 0xc0, 0xc2:
                guard channels.isEmpty, size >= 6, bytes[payload] == 8,
                      bytes[payload + 1] != 0 || bytes[payload + 2] != 0,
                      bytes[payload + 3] != 0 || bytes[payload + 4] != 0 else { throw JPEGTagIssue.unsupported }
                let count = Int(bytes[payload + 5])
                guard (count == 1 || count == 3), size == 6 + 3 * count else { throw JPEGTagIssue.unsupported }
                for n in 0..<count {
                    let p = payload + 6 + 3 * n
                    let sampling = bytes[p + 1]
                    guard channels.insert(bytes[p]).inserted, bytes[p + 2] <= 3,
                          (1...4).contains(sampling >> 4), (1...4).contains(sampling & 15) else {
                        throw JPEGTagIssue.unsupported
                    }
                }
                progressive = marker == 0xc2
            case 0xdb, 0xc4:
                try validateTables(bytes[payload..<index], quantization: marker == 0xdb)
                if marker == 0xdb { quantization = true } else { huffman = true }
            case 0xda:
                guard quantization, huffman, size >= 6 else { throw JPEGTagIssue.unsupported }
                let count = Int(bytes[payload])
                guard count > 0, count <= channels.count, size == 4 + 2 * count else {
                    throw JPEGTagIssue.unsupported
                }
                let first = bytes[index - 3], last = bytes[index - 2]
                guard first <= last, last <= 63,
                      progressive || (first == 0 && last == 63 && bytes[index - 1] == 0) else {
                    throw JPEGTagIssue.unsupported
                }
                var present = Set<UInt8>()
                for n in 0..<count {
                    let id = bytes[payload + 1 + 2 * n]
                    guard channels.contains(id), present.insert(id).inserted, progressive || !scanned.contains(id)
                    else { throw JPEGTagIssue.unsupported }
                }
                scanned.formUnion(present)
                entropy = index
            case 0xdd where size == 2: break // restart interval
            case 0xfe: break // comment
            default: throw JPEGTagIssue.unsupported
            }
        }
        throw JPEGTagIssue.unsupported
    }

    private static func validateTables(_ data: Slice<UnsafeRawBufferPointer>, quantization: Bool) throws {
        var p = data.startIndex
        guard !data.isEmpty else { throw JPEGTagIssue.unsupported }
        while p < data.endIndex {
            let code = data[p]
            guard code & 15 <= 3, code >> 4 <= 1 else { throw JPEGTagIssue.unsupported }
            if quantization {
                p += (code >> 4 == 0) ? 65 : 129
            } else {
                guard p + 17 <= data.endIndex else { throw JPEGTagIssue.unsupported }
                let count = data[(p + 1)..<(p + 17)].reduce(0) { $0 + Int($1) }
                guard (1...256).contains(count) else { throw JPEGTagIssue.unsupported }
                p += 17 + count
            }
            guard p <= data.endIndex else { throw JPEGTagIssue.unsupported }
        }
    }
}
