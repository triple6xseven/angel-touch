// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Bounded local header evidence for unsupported Matroska/WebM media.
/// CodecID is a declaration in container metadata. It is not proof of an
/// actual bitstream, native decoding capability, playability, or duration.
/// No decoding, external references or network access occurs here. The
/// optional staged-file adapter reads only a bounded local prefix.
public enum MediaIOEBMLProbe {
    public static let maximumPrefixBytes = 64 * 1024
    public static let maximumTracks = 32

    public enum DocumentType: String, Equatable, Sendable {
        case webm, matroska
    }

    public struct Track: Equatable, Sendable {
        public let number: UInt64
        /// Matroska TrackType values, e.g. 1 video, 2 audio, 17 subtitles.
        public let type: UInt64
        public let codecID: String
        /// Optional declared VFW BITMAPINFOHEADER compression tag. A
        /// V_MS/VFW/FOURCC codec ID alone does not identify a specific codec.
        public let declaredVFWFourCC: String?
    }

    public struct Evidence: Equatable, Sendable {
        public let documentType: DocumentType
        /// Nil means a complete, bounded Tracks element was not verified.
        /// Never publish a partial list from a truncated or malformed element.
        public let tracks: [Track]?
    }

    public struct StagedInspection: Equatable, Sendable {
        public let evidence: Evidence?
        public let bytesRead: Int
    }

    /// Use only after the privately staged input has been refused by native
    /// admission. Never reopen the borrowed provider URL or read the tail.
    /// A diagnostic failure must not replace the original admission error.
    public static func inspect(staged: MediaIOOwnedStage) throws -> StagedInspection {
        try Task.checkCancellation()
        let length = try staged.verifiedBytes()
        let count = Int(min(Int64(maximumPrefixBytes), length))
        let fd = staged.file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { throw MediaIOIssue.badPath }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              Int64(before.st_size) == length else { throw MediaIOIssue.failedVerification }
        var prefix = Data()
        while prefix.count < count {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: count - prefix.count), !chunk.isEmpty else {
                throw MediaIOIssue.failedVerification
            }
            prefix.append(chunk)
        }
        try Task.checkCancellation()
        // Path belongs to a serialized private stage. Ensure it still names
        // the opened file and that the bounded read did not see a size change.
        var after = stat(), named = stat()
        let namedStatus = staged.file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &named)
        }
        guard fstat(fd, &after) == 0, namedStatus == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              after.st_dev == named.st_dev, after.st_ino == named.st_ino,
              before.st_size == after.st_size, after.st_size == named.st_size,
              (named.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw MediaIOIssue.failedVerification
        }
        try Task.checkCancellation()
        return StagedInspection(evidence: inspect(prefix: prefix), bytesRead: prefix.count)
    }

    /// The caller supplies only the prefix of a staged local original. A
    /// recognized DocType is useful even when Tracks is beyond the budget;
    /// arbitrary bytes matching a CodecID do not establish metadata.
    public static func inspect(prefix: Data) -> Evidence? {
        let bytes = Array(prefix.prefix(maximumPrefixBytes))
        let parser = Parser(bytes: bytes)
        guard let header = parser.element(at: 0, limit: bytes.count),
              header.id == 0x1A45DFA3,
              let headerEnd = header.end, headerEnd <= bytes.count,
              let type = parser.documentType(header, end: headerEnd)
        else { return nil }

        var cursor = headerEnd
        while cursor < bytes.count {
            guard let item = parser.element(at: cursor, limit: bytes.count) else { break }
            if item.id == 0x18538067 { // Segment may be unknown-sized or extend past the prefix.
                let limit = min(item.end ?? bytes.count, bytes.count)
                return Evidence(documentType: type, tracks: parser.segmentTracks(from: item.payload, limit: limit))
            }
            // Only explicitly skippable top-level padding/checksum before Segment.
            guard item.id == 0xEC || item.id == 0xBF,
                  let end = item.end, end <= bytes.count else { break }
            cursor = end
        }
        return Evidence(documentType: type, tracks: nil)
    }

    private struct Element {
        let id: UInt64
        let payload: Int
        /// Nil is the EBML unknown-length marker, allowed only for Segment.
        let end: Int?
    }

    private struct Parser {
        let bytes: [UInt8]

        private func vint(at offset: Int, limit: Int, id: Bool) -> (UInt64, Int, Bool)? {
            guard offset >= 0, offset < limit, limit <= bytes.count else { return nil }
            let first = bytes[offset]
            guard first != 0 else { return nil }
            var marker: UInt8 = 0x80
            var count = 1
            while first & marker == 0 {
                marker >>= 1
                count += 1
            }
            guard count <= (id ? 4 : 8), count <= limit - offset else { return nil }
            var value = UInt64(id ? first : first & (marker - 1))
            for i in 1..<count { value = (value << 8) | UInt64(bytes[offset+i]) }
            let unknown = !id && value == ((UInt64(1) << (7*count))-1)
            return (value, offset+count, unknown)
        }

        func element(at offset: Int, limit: Int) -> Element? {
            guard let (id, afterID, _) = vint(at: offset, limit: limit, id: true),
                  let (length, payload, unknown) = vint(at: afterID, limit: limit, id: false)
            else { return nil }
            if unknown { return Element(id: id, payload: payload, end: nil) }
            guard let size = Int(exactly: length) else { return nil }
            let sum = payload.addingReportingOverflow(size)
            guard !sum.overflow else { return nil }
            return Element(id: id, payload: payload, end: sum.partialValue)
        }

        func documentType(_ header: Element, end: Int) -> DocumentType? {
            var cursor = header.payload
            var type: DocumentType?
            while cursor < end {
                guard let child = element(at: cursor, limit: end),
                      let next = child.end, next <= end else { return nil }
                if child.id == 0x4282 {
                    guard type == nil, let name = ebmlString(child.payload, next, maximum: 16),
                          let known = DocumentType(rawValue: name) else { return nil }
                    type = known
                }
                cursor = next
            }
            return type
        }

        func segmentTracks(from start: Int, limit: Int) -> [Track]? {
            var cursor = start
            while cursor < limit {
                guard let child = element(at: cursor, limit: limit),
                      let next = child.end, next <= limit else { return nil }
                if child.id == 0x1654AE6B {
                    return tracks(child, end: next)
                }
                // Do not search byte patterns inside complete non-Tracks
                // elements (e.g. SeekHead, Info, Cluster or Void).
                cursor = next
            }
            return nil
        }

        private func tracks(_ item: Element, end: Int) -> [Track]? {
            var cursor = item.payload
            var seen = Set<UInt64>()
            var result: [Track] = []
            while cursor < end {
                guard let entry = element(at: cursor, limit: end),
                      let next = entry.end, next <= end else { return nil }
                if entry.id == 0xAE {
                    guard result.count < MediaIOEBMLProbe.maximumTracks,
                          let track = track(entry, end: next),
                          seen.insert(track.number).inserted else { return nil }
                    result.append(track)
                } else if entry.id != 0xEC && entry.id != 0xBF { return nil }
                cursor = next
            }
            return result.isEmpty ? nil : result
        }

        private func track(_ item: Element, end: Int) -> Track? {
            var cursor = item.payload
            var number: UInt64?, type: UInt64?, codec: String?
            var privateRange: Range<Int>?
            while cursor < end {
                guard let child = element(at: cursor, limit: end),
                      let next = child.end, next <= end else { return nil }
                switch child.id {
                case 0xD7:
                    guard number == nil, let value = unsigned(child.payload, next), value > 0 else { return nil }
                    number = value
                case 0x83:
                    guard type == nil, let value = unsigned(child.payload, next), value > 0 else { return nil }
                    type = value
                case 0x86:
                    guard codec == nil, let value = ebmlString(child.payload, next, maximum: 64) else { return nil }
                    codec = value
                case 0x63A2:
                    guard privateRange == nil else { return nil }
                    privateRange = child.payload..<next
                default: break // Skip only whole, length-delimited child elements.
                }
                cursor = next
            }
            guard let number, let type, let codec else { return nil }
            let fourCC = type == 1 && codec == "V_MS/VFW/FOURCC"
                ? privateRange.flatMap(vfwFourCC) : nil
            return Track(number: number, type: type, codecID: codec, declaredVFWFourCC: fourCC)
        }

        private func vfwFourCC(_ range: Range<Int>) -> String? {
            guard range.count >= 40 else { return nil }
            let start = range.lowerBound
            let headerSize = UInt32(bytes[start]) | (UInt32(bytes[start+1]) << 8) |
                (UInt32(bytes[start+2]) << 16) | (UInt32(bytes[start+3]) << 24)
            guard headerSize >= 40, UInt64(headerSize) <= UInt64(range.count) else { return nil }
            return text(start+16, start+20, maximum: 4)
        }

        private func unsigned(_ start: Int, _ end: Int) -> UInt64? {
            guard (1...8).contains(end-start) else { return nil }
            var result: UInt64 = 0
            for b in bytes[start..<end] { result = (result << 8) | UInt64(b) }
            return result
        }

        // RFC 8794 section 13: the first NUL terminates the semantic
        // value, including when old nonzero bytes remain after it. The
        // caller still requires the whole declared element in this prefix.
        // Bound the semantic value, not its padding; binary FourCC does
        // not use this interpretation.
        private func ebmlString(_ start: Int, _ end: Int, maximum: Int) -> String? {
            let stop = bytes[start..<end].firstIndex(of: 0) ?? end
            return text(start, stop, maximum: maximum)
        }

        private func text(_ start: Int, _ end: Int, maximum: Int) -> String? {
            guard (1...maximum).contains(end-start),
                  bytes[start..<end].allSatisfy({ (0x21...0x7E).contains($0) })
            else { return nil }
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }
    }
}
