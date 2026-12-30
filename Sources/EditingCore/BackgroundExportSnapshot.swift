import Foundation

/// A render request captures an immutable project before entering a separate
/// worker lane. Later edits must never be substituted into its output.
public struct BackgroundExportSnapshot: Identifiable, Equatable, Sendable, Codable {
    public static let maxDimension=1920
    public static let maxPixels=1920*1080
    public let id:UUID
    public let projectKey:String
    public let sequenceID:UUID?
    public let project:Project
    public let captionStyle:CaptionBurnStyle?

    public enum Issue:LocalizedError {
        case empty, busy, tooLarge, reversed, noCaptions
        public var errorDescription:String? {
            switch self {
            case .empty:"Add a clip before exporting."
            case .busy:"Finish the current editor operation or media scan before starting a background export."
            case .tooLarge:"Background export is limited to 1080p for now. Use regular Export for larger canvases."
            case .reversed:"Reverse rendering is not available in this build."
            case .noCaptions:"This snapshot does not contain captions."
            }
        }
    }

    public init(projectKey:String,project:Project,captionStyle:CaptionBurnStyle?=nil,sequenceID:UUID?=nil)throws {
        try self.init(id:UUID(), projectKey:projectKey, project:project, captionStyle:captionStyle,sequenceID:sequenceID)
    }

    private init(id:UUID, projectKey:String, project:Project, captionStyle:CaptionBurnStyle?,sequenceID:UUID?)throws {
        try project.validate()
        guard !project.clips.isEmpty,!projectKey.isEmpty else { throw Issue.empty }
        let w=project.canvasWidth,h=project.canvasHeight
        guard w>0,h>0,w<=Self.maxDimension,h<=Self.maxDimension,w<=Self.maxPixels/h
        else { throw Issue.tooLarge }
        guard !project.clips.contains(where:{$0.reversed}) else { throw Issue.reversed }
        if let style=captionStyle,try CaptionBurnPlan.make(project:project,style:style)==nil { throw Issue.noCaptions }
        self.id=id;self.projectKey=projectKey;self.sequenceID=sequenceID;self.project=project;self.captionStyle=captionStyle
    }

    private enum CodingKeys: CodingKey { case id, projectKey, project, captionStyle, sequenceID }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let style = try fields.decodeIfPresent(String.self, forKey: .captionStyle).map { value in
            guard let style = CaptionBurnStyle(rawValue: value) else { throw Issue.noCaptions }
            return style
        }
        try self.init(id: fields.decode(UUID.self, forKey: .id),
                      projectKey: fields.decode(String.self, forKey: .projectKey),
                      project: fields.decode(Project.self, forKey: .project), captionStyle: style,
                      sequenceID: fields.decodeIfPresent(UUID.self,forKey:.sequenceID))
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(projectKey, forKey: .projectKey)
        try fields.encode(project, forKey: .project)
        try fields.encodeIfPresent(sequenceID,forKey:.sequenceID)
        try fields.encodeIfPresent(captionStyle?.rawValue, forKey: .captionStyle)
    }

    public func matches(projectKey:String,project:Project,sequenceID:UUID?=nil)->Bool {
        self.projectKey==projectKey && self.sequenceID==sequenceID && self.project==project
    }
}
