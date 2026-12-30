// SPDX-License-Identifier: MIT
import Foundation

/// A size choice for the existing MP4 renderer. Original means the captured
/// project canvas. No codec, quality or crop overrides are silently applied.
public struct ExportPreset: Codable, Hashable, Sendable {
    public let name: String
    public let width: Int?
    public let height: Int?

    public static let original = ExportPreset("Original", nil, nil)
    public static let shorts = ExportPreset("Shorts / Reels / TikTok", 1080, 1920)
    public static let youtube = ExportPreset("YouTube", 1920, 1080)
    public static let square = ExportPreset("Square", 1080, 1080)
    public static let standard: [Self] = [.original, .shorts, .youtube, .square]

    private init(_ name: String, _ width: Int?, _ height: Int?) {
        self.name = name
        self.width = width
        self.height = height
    }

    public init(name: String, width: Int, height: Int) throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 40, title.utf8.count <= 160,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              title.rangeOfCharacter(from: .newlines) == nil else { throw ExportIssue.name }
        guard let size = CanvasResolution(width: width, height: height),
              size.maximumDimension <= BackgroundExportSnapshot.maxDimension,
              width * height <= BackgroundExportSnapshot.maxPixels else { throw ExportIssue.canvas }
        self.init(title, width, height)
    }

    private enum CodingKeys: CodingKey { case name, width, height }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let name = try fields.decode(String.self, forKey: .name)
        let width = try fields.decodeIfPresent(Int.self, forKey: .width)
        let height = try fields.decodeIfPresent(Int.self, forKey: .height)
        if let width, let height {
            try self.init(name: name, width: width, height: height)
        } else {
            guard width == nil, height == nil, name == Self.original.name else { throw ExportIssue.canvas }
            self = .original
        }
    }

    public func applying(to snapshot: BackgroundExportSnapshot) throws -> Project {
        var copy = snapshot.project
        copy.canvasWidth = width ?? copy.canvasWidth
        copy.canvasHeight = height ?? copy.canvasHeight
        guard CanvasResolution(width: copy.canvasWidth, height: copy.canvasHeight) != nil
        else { throw ExportIssue.canvas }
        if copy != snapshot.project {
            // Validate caption geometry and the full project again before admission.
            _ = try BackgroundExportSnapshot(projectKey: snapshot.projectKey, project: copy,
                                             captionStyle: snapshot.captionStyle, sequenceID: snapshot.sequenceID)
        }
        return copy
    }
}
