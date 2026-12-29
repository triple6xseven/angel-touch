// SPDX-License-Identifier: MIT
import Foundation

/// A format is a candidate until its structure has passed the matching reader.
/// No filename extension alone authorizes a rewrite.
public enum MediaTagFormat: String, Sendable {
    case jpeg, wave, movie

    public init?(filename: String, kind: MediaAsset.Kind) {
        switch (kind, (filename as NSString).pathExtension.lowercased()) {
        case (.image, "jpg"), (.image, "jpeg"): self = .jpeg
        case (.audio, "wav"), (.audio, "wave"): self = .wave
        case (.audio, "m4a"), (.video, "mp4"): self = .movie
        default: return nil
        }
    }

    public var fields: [MediaTagFields.Field] {
        MediaTagFields.Field.allCases.filter { limit($0) > 0 }
    }

    public func limit(_ field: MediaTagFields.Field) -> Int {
        guard self == .jpeg else { return field == .comment ? 2_000 : 400 }
        switch field {
        case .title: return 64
        case .artist: return 32
        case .comment: return 2_000
        case .copyright: return 128
        case .album, .genre, .date: return 0
        }
    }
}

/// Values in one well-defined tag namespace. An empty value deletes its tag.
/// Do not infer a tag from unrelated namespaces, filenames or library labels.
public struct MediaTagFields: Sendable, Equatable {
    public enum Field: String, CaseIterable, Identifiable, Sendable {
        case title, artist, album, genre, date, comment, copyright
        public var id: String { rawValue }
    }

    public var title, artist, album, genre, date, comment, copyright: String

    public init(title: String = "", artist: String = "", album: String = "", genre: String = "",
                date: String = "", comment: String = "", copyright: String = "") {
        self.title = title
        self.artist = artist
        self.album = album
        self.genre = genre
        self.date = date
        self.comment = comment
        self.copyright = copyright
    }

    public subscript(_ field: Field) -> String {
        get {
            switch field {
            case .title: title
            case .artist: artist
            case .album: album
            case .genre: genre
            case .date: date
            case .comment: comment
            case .copyright: copyright
            }
        }
        set {
            switch field {
            case .title: title = newValue
            case .artist: artist = newValue
            case .album: album = newValue
            case .genre: genre = newValue
            case .date: date = newValue
            case .comment: comment = newValue
            case .copyright: copyright = newValue
            }
        }
    }

    public func invalidFields(in format: MediaTagFormat) -> [Field] {
        Field.allCases.filter { field in
            let value = self[field]
            let limit = format.limit(field)
            return value.utf8.prefix(limit + 1).count > limit || value.unicodeScalars.contains {
                switch $0.value {
                case 0...31, 127...159, 0x061C, 0x200B, 0x200E...0x200F,
                     0x2028...0x202E, 0x2066...0x2069, 0xFEFF: true
                default: false
                }
            }
        }
    }

    public var isValid: Bool { invalidFields(in: .movie).isEmpty }

    public func changes(from other: Self) -> [Field] {
        Field.allCases.filter { !self[$0].utf8.elementsEqual(other[$0].utf8) }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.changes(from: rhs).isEmpty
    }
}
