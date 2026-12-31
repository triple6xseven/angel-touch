// SPDX-License-Identifier: MIT
import Foundation

/// A view over already ordered host summaries. No filesystem reads, media
/// decoding, secondary project index or disk-usage inference.
public enum VisionLibraryScope: String, CaseIterable, Sendable {
    case all = "All", video = "Video", audio = "Audio", images = "Images", recovery = "Recovery"
    public var kind: MediaAsset.Kind? {
        switch self {
        case .video: .video
        case .audio: .audio
        case .images: .image
        case .all, .recovery: nil
        }
    }
}

public enum VisionLibrarySearch {
    public struct Match: Equatable, Sendable {
        public let index: Int
        public let matchingFilename: String?
    }
    public struct Page: Equatable, Sendable {
        public let rows: [Match]
        public let total: Int
    }
    /// Preserve the source snapshot's canonical modified-descending order.
    /// Count all matches before truncating presentation, so a late hit is
    /// never lost merely because the first page contains no matching project.
    public static func page<Row>(rows: [Row],query:String,scope:VisionLibraryScope,limit:Int,
                                  title:(Row)->String,clipCount:(Row)->Int?,references:(Row)->[MediaAsset])->Page {
        let term=query.trimmingCharacters(in:.whitespacesAndNewlines),bound=max(0,limit)
        if term.isEmpty,scope == .all {
            return Page(rows:rows.indices.prefix(bound).map{Match(index:$0,matchingFilename:nil)},total:rows.count)
        }
        var result:[Match]=[],total=0
        for (index,row) in rows.enumerated() {
            if scope == .recovery,clipCount(row) != nil { continue }
            let titleMatches=term.isEmpty || title(row).localizedStandardContains(term)
            let refs=references(row)
            var admittedType=scope.kind == nil, matchedName:String?
            for asset in refs where scope.kind == nil || asset.kind == scope.kind {
                admittedType=true
                if !term.isEmpty,asset.filename.localizedStandardContains(term) { matchedName=asset.filename;break }
            }
            guard admittedType,titleMatches || matchedName != nil else { continue }
            total+=1
            if result.count<bound { result.append(Match(index:index,matchingFilename:matchedName)) }
        }
        return Page(rows:result,total:total)
    }
}
