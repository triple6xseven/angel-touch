import Foundation

/// User preference is a proposed mode, never the consent to a Photos write.
public enum FastCropOutputMode: String, CaseIterable, Sendable {
    case copies, reversibleEdit
    public static let storageKey="angel.fastCrop.outputMode.v1"
    public static func read(_ value:String?) -> Self { value.flatMap(Self.init(rawValue:)) ?? .copies }
}

/// The identity proof is ephemeral. It binds a staged crop to the same current
/// source bytes, asset, dimensions and rectangle before a PhotoKit edit.
/// A mismatch must refuse the in-place write, not silently create/delete copies.
public enum FastCropOriginalGuard {
    public struct Snapshot: Equatable, Sendable {
        public let assetID:String
        public let sha256:Data
        public let width:Int
        public let height:Int
        public let crop:PixelRect
        public init(assetID:String,sha256:Data,width:Int,height:Int,crop:PixelRect) {
            self.assetID=assetID;self.sha256=sha256;self.width=width;self.height=height;self.crop=crop
        }
        public var valid:Bool {
            !assetID.isEmpty && assetID.utf8.count<=1024 && sha256.count==32 &&
            width>0 && height>0 && width<=4096 && height<=4096 &&
            crop.x>=0 && crop.y>=0 && crop.width>0 && crop.height>0 &&
            crop.x<width && crop.y<height && crop.width<=width-crop.x && crop.height<=height-crop.y &&
            crop != PixelRect(x:0,y:0,width:width,height:height)
        }
    }

    public static func admits(staged:Snapshot,current:Snapshot)->Bool {
        staged.valid && current.valid && staged==current
    }

    public static let maximumEdits=6
    public static func validBatch(_ ids:[String])->Bool {
        !ids.isEmpty && ids.count<=maximumEdits && Set(ids).count==ids.count &&
        ids.allSatisfy{ !$0.isEmpty && $0.utf8.count<=1024 }
    }
}
