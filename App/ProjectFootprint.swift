import Foundation
import EditingCore

/// Logical referenced project size, not "space freed on deletion". Shared
/// media is counted once per project; suppress unknown sizes rather than
/// presenting a misleading partial count. File data is never read.
enum ProjectFootprint {
    struct Input: Sendable {
        let id: String
        let documentBytes: Int64
        let sources: Set<URL>
    }

    @MainActor static func inputs(_ drafts: [WorkspaceDraft]) -> [Input] {
        drafts.compactMap { draft in
            guard let documentBytes = draft.documentBytes, documentBytes >= 0 else { return nil }
            var urls = Set<URL>()
            for asset in draft.mediaReferences {
                guard let url = try? MediaPipeline.mediaURL(for: asset) else { return nil }
                urls.insert(url.standardizedFileURL)
            }
            return Input(id: draft.id, documentBytes: documentBytes, sources: urls)
        }
    }

    private enum FileSize { case known(Int64), unavailable }

    static func measure(_ inputs: [Input]) -> [String: Int64] {
        // Count each unique URL only once per list refresh, even if several
        // saved drafts reference it. No directory walks or decoded media.
        var cache: [URL: FileSize] = [:]
        var result: [String: Int64] = [:]
        for input in inputs {
            if Task.isCancelled { return [:] }
            var total = input.documentBytes
            var complete = true
            for source in input.sources {
                if Task.isCancelled { return [:] }
                let measured: FileSize
                if let cached = cache[source] { measured = cached }
                else {
                    if let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                       values.isRegularFile == true, values.isSymbolicLink == false,
                       let bytes = values.fileSize, bytes >= 0 {
                        measured = .known(Int64(bytes))
                    } else { measured = .unavailable }
                    cache[source] = measured
                }
                guard case let .known(bytes) = measured else { complete = false; break }
                let (next, overflow) = total.addingReportingOverflow(bytes)
                guard !overflow else { complete = false; break }
                total = next
            }
            if complete { result[input.id] = total }
        }
        return result
    }
}
