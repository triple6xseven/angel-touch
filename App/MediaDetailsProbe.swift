// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import ImageIO
import CoreGraphics
import AudioToolbox
import UniformTypeIdentifiers
import EditingCore

/// Technical fields and other tag namespaces are observations only. Never
/// seed an IPTC, LIST or ilst edit from a similarly named common property.
struct MediaDetailsProbe: Sendable {
    struct Line: Identifiable, Sendable {
        let id = UUID()
        let key: String
        let value: String
        let namespace: String
    }

    struct Track: Equatable, Sendable {
        let id: CMPersistentTrackID
        let type: String
        let codec: String
        let start: CMTime
        let duration: CMTime
        let language: String
        let size: CGSize
        let transform: CGAffineTransform
        let fps: Float
        let channels: UInt32
        let rate: Double
    }

    enum Identity: Equatable, Sendable {
        case still(type: String, images: Int, width: Int, height: Int, orientation: Int, depth: Int, profile: String)
        case recording(duration: CMTime, tracks: [Track])
    }

    let identity: Identity
    var technical: [Line] = []
    var descriptive: [Line] = []
    var locationDetected = false
    var incomplete = false

    var libraryCompatible: Bool {
        guard case .recording(_, let tracks) = identity else { return false }
        return tracks.filter { $0.type == AVMediaType.audio.rawValue }.count == 1 &&
            !tracks.contains { $0.type == AVMediaType.video.rawValue }
    }

    static func read(url: URL, kind: MediaAsset.Kind) async throws -> Self {
        try Task.checkCancellation()
        if kind == .image { return try photo(url) }
        return try await recording(url, kind: kind)
    }

    private mutating func add(_ key: String, _ value: String, _ namespace: String = "") {
        guard !value.isEmpty else { return }
        technical.append(Line(key: key, value: Self.display(value), namespace: namespace))
    }

    private mutating func tag(_ key: String, _ value: String?, _ group: String) {
        guard let value, !value.isEmpty else { return }
        guard descriptive.count < 36 else { incomplete = true; return }
        if value.utf8.count > 512 { incomplete = true }
        descriptive.append(Line(key: key, value: Self.display(value), namespace: Self.display(group)))
    }

    private static func display(_ value: String) -> String {
        var shown = ""
        for scalar in value.unicodeScalars.prefix(512) {
            switch scalar.value {
            case 0...31, 127...159, 0x061C, 0x200B, 0x200E...0x200F,
                 0x2028...0x202E, 0x2066...0x2069, 0xFEFF: shown.append(" ")
            default: shown.unicodeScalars.append(scalar)
            }
        }
        return shown
    }

    private static func photo(_ url: URL) throws -> Self {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let type = CGImageSourceGetType(source) as String?,
              CGImageSourceGetCount(source) > 0,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
              let w = info[kCGImagePropertyPixelWidth as String] as? Int,
              let h = info[kCGImagePropertyPixelHeight as String] as? Int, w > 0, h > 0
        else { throw MediaDetailsIssue.unavailable }
        let count = CGImageSourceGetCount(source)
        let orientation = info[kCGImagePropertyOrientation as String] as? Int ?? 1
        let depth = info[kCGImagePropertyDepth as String] as? Int ?? 0
        let profile = info[kCGImagePropertyProfileName as String] as? String ?? ""
        var result = Self(identity: .still(type: type, images: count, width: w, height: h,
                                           orientation: orientation, depth: depth, profile: profile))
        result.add("Format", UTType(type)?.localizedDescription ?? type)
        result.add("Encoded dimensions", "\(w) × \(h)")
        result.add("Orientation", String(orientation), "EXIF")
        result.add("Color profile", profile)
        if depth > 0 { result.add("Bit depth", String(depth)) }
        if count > 1 { result.add("Image count", String(count)) }
        let tiff = info[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let exif = info[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let iptc = info[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]
        result.locationDetected = info[kCGImagePropertyGPSDictionary as String] != nil
        for (key, title) in [("Make", "Camera make"), ("Model", "Camera model"), ("Software", "Software"),
                             ("Artist", "Artist"), ("Copyright", "Copyright"), ("DateTime", "Date"),
                             ("ImageDescription", "Description")] {
            result.tag(title, tiff[key] as? String, "TIFF")
        }
        for (key, title) in [("DateTimeOriginal", "Recorded"), ("OffsetTimeOriginal", "Time zone"),
                             ("LensModel", "Lens"), ("FNumber", "Aperture"), ("ExposureTime", "Exposure (s)"),
                             ("FocalLength", "Focal length (mm)")] {
            result.tag(title, exif[key] as? String ?? (exif[key] as? NSNumber)?.stringValue, "EXIF")
        }
        for (key, title) in [("ObjectName", "Title"), ("Byline", "Creator"), ("CopyrightNotice", "Copyright"),
                             ("Caption/Abstract", "Caption"), ("DateCreated", "Date")] {
            let value = iptc[key] as? String ?? (iptc[key] as? [String])?.first
            result.tag(title, value, "IPTC")
        }
        return result
    }

    private static func recording(_ url: URL, kind: MediaAsset.Kind) async throws -> Self {
        let source = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let protected = try await source.load(.hasProtectedContent)
        guard !protected else { throw MediaDetailsIssue.unavailable }
        let duration = try await source.load(.duration)
        let tracks = try await source.load(.tracks)
        let required: AVMediaType = kind == .audio ? .audio : .video
        guard duration.isNumeric, duration > .zero, duration.seconds.isFinite,
              tracks.count <= 64, tracks.contains(where: { $0.mediaType == required })
        else { throw MediaDetailsIssue.unavailable }
        var entries: [Track] = []
        for track in tracks {
            try Task.checkCancellation()
            let range = try await track.load(.timeRange)
            let formats = try await track.load(.formatDescriptions)
            guard formats.count <= 32, range.isValid else { throw MediaDetailsIssue.unavailable }
            let codes = formats.map { code(CMFormatDescriptionGetMediaSubType($0)) }.joined(separator: ", ")
            let language = (try? await track.load(.extendedLanguageTag)) ?? ""
            let video = track.mediaType == .video
            let size = video ? try await track.load(.naturalSize) : .zero
            let transform = video ? try await track.load(.preferredTransform) : .identity
            let fps = video ? try await track.load(.nominalFrameRate) : 0
            let asbd = track.mediaType == .audio ? formats.first.flatMap {
                CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
            } : nil
            entries.append(Track(id: track.trackID, type: track.mediaType.rawValue, codec: codes,
                                 start: range.start, duration: range.duration, language: language,
                                 size: size, transform: transform, fps: fps,
                                 channels: asbd?.mChannelsPerFrame ?? 0, rate: asbd?.mSampleRate ?? 0))
        }
        var result = Self(identity: .recording(duration: duration, tracks: entries))
        result.add("Duration", tagFormat("%.3f s", duration.seconds))
        for track in entries {
            let name = tagFormat("Track %lld", Int64(track.id))
            let type: String
            if track.type == AVMediaType.video.rawValue { type = tagText("Video") }
            else if track.type == AVMediaType.audio.rawValue { type = tagText("Audio") }
            else { type = track.type }
            let namespace = name + " · " + type
            result.add("Codec", track.codec, namespace)
            if track.size != .zero {
                result.add("Encoded dimensions", tagFormat("%.0f × %.0f", Double(track.size.width),
                                                             Double(track.size.height)), namespace)
            }
            if track.fps > 0 { result.add("Nominal rate", tagFormat("%.3f fps", Double(track.fps)), namespace) }
            if track.rate > 0 { result.add("Sample rate", tagFormat("%.0f Hz", track.rate), namespace) }
            if track.channels > 0 { result.add("Channels", String(track.channels), namespace) }
            if track.duration.isNumeric { result.add("Track duration", tagFormat("%.3f s", track.duration.seconds), namespace) }
            result.add("Language", track.language, namespace)
        }
        let items = try? await source.load(.metadata)
        if let items {
            try await result.addTags(items)
        } else { result.incomplete = true }
        return result
    }

    private mutating func addTags(_ items: [AVMetadataItem]) async throws {
        if items.count > 128 { incomplete = true }
        let fields: [AVMetadataKey: String] = [
            .commonKeyTitle: "Title", .commonKeyArtist: "Artist", .commonKeyCreator: "Creator",
            .commonKeyAlbumName: "Album", .commonKeyAuthor: "Author", .commonKeyCreationDate: "Recorded",
            .commonKeyDescription: "Description", .commonKeyCopyrights: "Copyright",
            .commonKeyMake: "Camera make", .commonKeyModel: "Camera model", .commonKeySoftware: "Software"
        ]
        for item in items.prefix(128) {
            try Task.checkCancellation()
            let space = item.keySpace?.rawValue ?? "AVFoundation"
            let id = item.identifier
            if item.commonKey == .commonKeyLocation || id == .quickTimeMetadataLocationISO6709 ||
                id == .quickTimeMetadataLocationName {
                locationDetected = true
                continue
            }
            if item.commonKey == .commonKeyArtwork || id == .iTunesMetadataCoverArt {
                tag("Cover art", tagText("Present"), space)
                continue
            }
            // Avoid loading raw artwork, arbitrary binary blobs or timed text.
            var label = item.commonKey.flatMap { fields[$0] }
            if id == .iTunesMetadataUserGenre || id == .quickTimeMetadataGenre { label = "Genre" }
            if id == .id3MetadataTrackNumber { label = "Track number" }
            if id == .iTunesMetadataUserComment || id == .id3MetadataComments || id == .quickTimeMetadataComment || id == .quickTimeUserDataComment { label = "Comment" }
            guard let label else { continue }
            let value = try? await item.load(.stringValue)
            tag(label, value, space)
        }
    }

    private static func code(_ value: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
        if bytes.allSatisfy({ (32...126).contains($0) }) { return String(decoding: bytes, as: UTF8.self) }
        return String(format: "0x%08X", value)
    }
}
