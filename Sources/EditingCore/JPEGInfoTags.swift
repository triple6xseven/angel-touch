// SPDX-License-Identifier: MIT
import Foundation

enum JPEGTagIssue: Error { case unsupported, invalidFields, verification }

/// Four editorial IPTC-IIM fields in a single JPEG Photoshop APP13 resource.
/// EXIF, XMP, GPS and other namespaces remain present and are never synchronized.
public enum JPEGInfoTags {
    public static func read(from url: URL) throws -> MediaTagFields {
        try MediaTagIO.read(url) { file in
            try PhotoshopIPTC(JPEGTagSegments.read(from: file).app13).fields
        }
    }

    public static func copy(from url: URL, to output: URL, applying fields: MediaTagFields) throws {
        guard fields.invalidFields(in: .jpeg).isEmpty else { throw JPEGTagIssue.invalidFields }
        try MediaTagIO.read(url) { source in
            let original = try JPEGTagSegments.read(from: source)
            let resource = try PhotoshopIPTC(original.app13)
            let segment: Data
            if resource.fields == fields { segment = original.app13 }
            else { segment = try resource.encoding(fields) }
            let size = source.count - original.range.count + segment.count
            guard size <= JPEGTagSegments.maximumBytes else { throw JPEGTagIssue.unsupported }
            let prefix = 0..<original.range.lowerBound
            let suffix = original.range.upperBound..<source.count
            try MediaTagIO.write(to: output, source: source) { destination in
                try source.copy(prefix, to: destination)
                if !segment.isEmpty { try destination.append(segment) }
                try source.copy(suffix, to: destination)
            } verify: { copy in
                let result = try JPEGTagSegments.read(from: copy)
                guard copy.count == size, result.range.lowerBound == prefix.count,
                      result.app13 == segment, try PhotoshopIPTC(result.app13).fields == fields,
                      try source.equals(prefix, other: copy, at: 0),
                      try source.equals(suffix, other: copy, at: result.range.upperBound) else {
                    throw JPEGTagIssue.verification
                }
            }
        }
    }
}

/// Photoshop image resources use Pascal names and even padding. Preserve
/// everything except the 0x0404 length, its IIM payload and its alignment byte.
private struct PhotoshopIPTC {
    private static let signature = Data("Photoshop 3.0\0".utf8)
    private static let resource = Data([56, 66, 73, 77, 4, 4, 0, 0]) // 8BIM 0x0404 unnamed
    private static let charset = Data([28, 1, 90, 0, 3, 27, 37, 71]) // ESC % G
    private static let keys: [(id: UInt8, field: MediaTagFields.Field)] = [
        (5, .title), (80, .artist), (116, .copyright), (120, .comment)
    ]

    private var before = PhotoshopIPTC.signature + PhotoshopIPTC.resource
    private var after = Data()
    private var envelope = Data()
    private var version = Data([28, 2, 0, 0, 2, 0, 4])
    private var preserved: [(id: UInt8, raw: Data)] = []
    private var declaresUTF8 = false
    private(set) var fields = MediaTagFields()

    init(_ segment: Data) throws {
        guard !segment.isEmpty else { return }
        let bytes = Array(segment.dropFirst(4))
        guard bytes.starts(with: Self.signature) else { throw JPEGTagIssue.unsupported }
        var p = Self.signature.count
        var found = false
        while p < bytes.count {
            guard p + 12 <= bytes.count, bytes[p...].starts(with: "8BIM".utf8) else {
                throw JPEGTagIssue.unsupported
            }
            let id = (Int(bytes[p + 4]) << 8) | Int(bytes[p + 5])
            // A linked IPTC digest or a second legacy copy cannot remain valid.
            guard id != 0x0425, id != 10000 else { throw JPEGTagIssue.unsupported }
            let nameLength = 1 + Int(bytes[p + 6])
            let lengthOffset = p + 6 + nameLength + nameLength % 2
            let start = lengthOffset + 4
            guard start <= bytes.count else { throw JPEGTagIssue.unsupported }
            let size = bytes[lengthOffset..<start].reduce(0) { $0 * 256 + Int($1) }
            let end = start + size
            p = end + size % 2
            guard p <= bytes.count else { throw JPEGTagIssue.unsupported }
            if id == 0x0404 {
                guard !found else { throw JPEGTagIssue.unsupported }
                found = true
                before = Data(bytes[..<lengthOffset])
                after = Data(bytes[p...])
                try parseIIM(Array(bytes[start..<end]))
            }
        }
        if !found { before = Data(bytes) + Self.resource }
    }

    private mutating func parseIIM(_ bytes: [UInt8]) throws {
        var p = 0
        var seen = Set<UInt8>()
        while p < bytes.count {
            guard p + 5 <= bytes.count, bytes[p] == 28, bytes[p + 3] < 128 else {
                throw JPEGTagIssue.unsupported
            }
            let record = bytes[p + 1], id = bytes[p + 2]
            let end = p + 5 + Int(bytes[p + 3]) * 256 + Int(bytes[p + 4])
            guard end <= bytes.count else { throw JPEGTagIssue.unsupported }
            let value = bytes[(p + 5)..<end]
            let raw = Data(bytes[p..<end])
            p = end
            if record == 1, seen.isEmpty {
                if id == 90 {
                    guard !declaresUTF8, raw == Self.charset else { throw JPEGTagIssue.unsupported }
                    declaresUTF8 = true
                }
                envelope.append(raw)
                continue
            }
            guard record == 2 else { throw JPEGTagIssue.unsupported }
            if id == 0 {
                guard seen.insert(id).inserted, value.count == 2, value.first == 0,
                      value.last == 2 || value.last == 4 else { throw JPEGTagIssue.unsupported }
                version = raw
                continue
            }
            // Never guess a legacy code page, including for fields we preserve.
            guard seen.contains(0), declaresUTF8 || value.allSatisfy({ $0 < 128 && $0 != 27 }) else {
                throw JPEGTagIssue.unsupported
            }
            if let key = Self.keys.first(where: { $0.id == id }) {
                guard seen.insert(id).inserted, let text = String(bytes: value, encoding: .utf8) else {
                    throw JPEGTagIssue.unsupported
                }
                fields[key.field] = text
            } else {
                preserved.append((id, raw))
            }
        }
        guard seen.contains(0), fields.invalidFields(in: .jpeg).isEmpty else { throw JPEGTagIssue.unsupported }
    }

    func encoding(_ values: MediaTagFields) throws -> Data {
        var body = envelope
        if !declaresUTF8 { body.append(Self.charset) }
        body.append(version)
        var remaining = preserved[...]
        for (id, field) in Self.keys {
            while let next = remaining.first, next.id < id {
                body.append(next.raw)
                remaining = remaining.dropFirst()
            }
            let value = values[field].utf8
            guard !value.isEmpty else { continue }
            body.append(contentsOf: [28, 2, id, UInt8(value.count >> 8), UInt8(value.count & 255)])
            body.append(contentsOf: value)
        }
        for item in remaining { body.append(item.raw) }

        let length = 2 + before.count + 4 + body.count + body.count % 2 + after.count
        guard length <= 65535 else { throw JPEGTagIssue.unsupported }
        var segment = Data([255, 237, UInt8(length >> 8), UInt8(length & 255)])
        segment.append(before)
        segment.append(contentsOf: [0, 0, UInt8(body.count >> 8), UInt8(body.count & 255)])
        segment.append(body)
        if body.count % 2 == 1 { segment.append(0) }
        segment.append(after)
        return segment
    }
}
