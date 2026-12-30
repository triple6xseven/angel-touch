import Foundation

/// A render request captures an immutable project before entering a separate
/// worker lane. Later edits must never be substituted into its output.
public struct BackgroundExportSnapshot: Identifiable, Equatable, Sendable {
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

    public init(projectKey:String, project:Project,captionStyle:CaptionBurnStyle?=nil, sequenceID:UUID?=nil)throws {
        try project.validate()
        guard !project.clips.isEmpty,!projectKey.isEmpty else { throw Issue.empty }
        let w=project.canvasWidth,h=project.canvasHeight
        guard w>0,h>0,w<=Self.maxDimension,h<=Self.maxDimension,w<=Self.maxPixels/h
        else { throw Issue.tooLarge }
        guard !project.clips.contains(where:{$0.reversed}) else { throw Issue.reversed }
        if let style=captionStyle,try CaptionBurnPlan.make(project:project,style:style)==nil { throw Issue.noCaptions }
        id=UUID();self.projectKey=projectKey;self.sequenceID=sequenceID;self.project=project;self.captionStyle=captionStyle
    }

    public func matches(projectKey:String,project:Project,sequenceID:UUID?=nil)->Bool {
        self.projectKey==projectKey && self.sequenceID==sequenceID && self.project==project
    }
}
