// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Complete bounded metadata inputs for the host's separate logical-size
/// measurement. Nothing here opens media, measures disk allocation or counts
/// bytes freed by deleting a project. Nil inputs mean unavailable, not zero.
public struct MediaIOProjectFootprintInputs: Equatable, Sendable {
    public let documentBytes: Int64
    public let mediaReferences: [MediaAsset]
}

/// A read-only library row, never a replacement for the canonical Project.
/// File identity is a cache key and does not prove content authenticity.
public struct MediaIOProjectRow: Equatable, Sendable {
    public let id: String
    public let title: String?
    public let fallbackTitle: String?
    public let clipCount: Int?
    public let modified: Date
    public let durationTicks: Int64
    public let coverAsset: MediaAsset?
    public let coverTick: Int64?
    public let footprintInputs: MediaIOProjectFootprintInputs?
}

/// Generation belongs to the calling workspace. The host must discard an
/// outdated generation before publishing the rows on MainActor.
public struct MediaIOProjectSnapshot: Sendable {
    public let generation: UUID
    public let rows: [MediaIOProjectRow]
    public let documentDecodes: Int
    public let titleReads: Int
}

/// A fast first page for display, not a complete title/search index.
/// Admission count is a discovery observation, not an atomic filesystem snapshot.
public struct MediaIORecentProjectPage: Sendable {
    public let snapshot: MediaIOProjectSnapshot
    public let admittedCount: Int
    /// Row coverage only; unreadable document/title metadata remains unknown.
    public var isComplete: Bool { snapshot.rows.count == admittedCount }
}

/// Inspired by ReflexCore File Intelligence's separate, generation-scoped
/// metadata view. No filesystem crawling, database, hash scan or permissions.
/// Only direct app-owned draft JSON + title siblings are admitted.
public actor MediaIOProjectIndex {
    private struct Stamp: Equatable, Sendable {
        let device: UInt64, inode: UInt64, size: Int64
        let modifiedSeconds: Int64, modifiedNanos: Int64, changedSeconds: Int64, changedNanos: Int64
        init?(_ info:stat) {
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),info.st_size>=0 else{return nil}
            device=UInt64(truncatingIfNeeded:info.st_dev);inode=UInt64(truncatingIfNeeded:info.st_ino);size=Int64(info.st_size)
            #if canImport(Darwin)
            modifiedSeconds=Int64(info.st_mtimespec.tv_sec);modifiedNanos=Int64(info.st_mtimespec.tv_nsec)
            changedSeconds=Int64(info.st_ctimespec.tv_sec);changedNanos=Int64(info.st_ctimespec.tv_nsec)
            #else
            modifiedSeconds=Int64(info.st_mtim.tv_sec);modifiedNanos=Int64(info.st_mtim.tv_nsec)
            changedSeconds=Int64(info.st_ctim.tv_sec);changedNanos=Int64(info.st_ctim.tv_nsec)
            #endif
        }
        var date:Date {Date(timeIntervalSince1970:Double(modifiedSeconds)+Double(modifiedNanos)/1e9)}
    }
    private struct Summary:Sendable {
        let fallback:String?
        let clips:Int
        let duration:Int64
        let cover:MediaAsset?
        let tick:Int64?
        let footprintReferences:[MediaAsset]?
        // The canonical Project format has no filename byte bound. Do not retain
        // arbitrarily large strings in either the summary cache or returned rows.
        // This is a presentation budget, not an on-disk filename validation rule.
        private static let maximumNameBytes=1024
        init(_ document:ProjectDocument) {
            let project=document.activeProject
            if let first=project.assets.first,first.filename.utf8.count<=Self.maximumNameBytes {
                let name=URL(fileURLWithPath:first.filename).deletingPathExtension().lastPathComponent
                fallback=name.utf8.count<=Self.maximumNameBytes ? name:nil
            } else {fallback=nil}
            // Match WorkspaceProjects: all sequence clips, active-sequence
            // duration/cover, complete shared asset catalog (not duplicated).
            clips=document.sequences.reduce(0) { $0 + $1.clips.count }
            // Match the host's whole-project asset inventory (including unused
            // and audio assets), but keep cache retention predictable. Do not
            // substitute a prefix or the cover for a complete inventory.
            // Over-budget projects still have their ordinary summary.
            var references:[MediaAsset]?=nil
            if project.assets.count<=32 {
                var remainingNameBytes=4096
                var complete:[MediaAsset]=[]
                complete.reserveCapacity(project.assets.count)
                for var asset in project.assets {
                    let bytes=asset.filename.utf8.count
                    guard bytes<=Self.maximumNameBytes,bytes<=remainingNameBytes else{break}
                    remainingNameBytes-=bytes
                    asset.captionCues=nil
                    complete.append(asset)
                }
                if complete.count==project.assets.count {references=complete}
            }
            footprintReferences=references
            var assets:[UUID:MediaAsset]=[:]
            assets.reserveCapacity(project.assets.count)
            for asset in project.assets { assets[asset.id]=asset }
            // Only validated Projects reach this initializer. Compute duration
            // and the same earliest/topmost picture in one traversal without
            // allocating arrays of clip ends or asset tuples.
            var maximumEnd:Int64=0
            var first:Clip?
            for clip in project.clips {
                maximumEnd=max(maximumEnd,clip.timelineStartTicks+clip.timelineDurationTicks)
                guard assets[clip.assetID]?.kind != .audio else{continue}
                if let current=first {
                    if clip.timelineStartTicks<current.timelineStartTicks ||
                        (clip.timelineStartTicks==current.timelineStartTicks && clip.track>current.track) {first=clip}
                } else{first=clip}
            }
            duration=maximumEnd
            if let first,var asset=assets[first.assetID],asset.filename.utf8.count<=Self.maximumNameBytes {
                asset.captionCues=nil;cover=asset;tick=first.reversed ? first.sourceStartTicks+first.sourceDurationTicks-1 : first.sourceStartTicks
            } else {cover=nil;tick=nil}
        }
    }
    private struct Document:Sendable {let stamp:Stamp;let summary:Summary?}
    private struct Title:Sendable {let stamp:Stamp;let text:String?}
    private var documents:[String:Document]=[:]
    private var titles:[String:Title]=[:]
    private let capacity=512
    private let maxDocumentBytes=64*1024*1024
    public init(){}

    private static func stamp(_ url:URL)->Stamp? {
        var info=stat()
        let result=url.withUnsafeFileSystemRepresentation{path -> Int32 in guard let path else{return -1};return lstat(path,&info)}
        return result==0 ? Stamp(info):nil
    }
    private static func handleStamp(_ fd:Int32)->Stamp? {var info=stat();return fstat(fd,&info)==0 ? Stamp(info):nil}
    private static func read(_ url:URL,expected:Stamp,limit:Int)throws->Data {
        guard expected.size<=Int64(limit) else{throw MediaIOIssue.limit}
        let fd=url.withUnsafeFileSystemRepresentation{path -> Int32 in guard let path else{return -1};return open(path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)}
        guard fd>=0 else{throw MediaIOIssue.badPath}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer{try? handle.close()}
        guard handleStamp(fd)==expected else{throw MediaIOIssue.failedVerification}
        var bytes=Data();bytes.reserveCapacity(Int(expected.size))
        while true {
            try Task.checkCancellation()
            guard let chunk=try handle.read(upToCount:64*1024),!chunk.isEmpty else{break}
            guard chunk.count<=limit-bytes.count else{throw MediaIOIssue.limit};bytes.append(chunk)
        }
        guard Int64(bytes.count)==expected.size,handleStamp(fd)==expected,stamp(url)==expected else{throw MediaIOIssue.failedVerification}
        return bytes
    }
    private static func validTitle(_ data:Data)->String? {
        guard let value=String(data:data,encoding:.utf8) else{return nil}
        let text=value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty,text.count<=80,text.utf8.count<=512,text.rangeOfCharacter(from:.controlCharacters)==nil,text.rangeOfCharacter(from:.newlines)==nil else{return nil}
        return text
    }
    /// Complete refresh remains the canonical index query. A recent page must
    /// never be used to decide a full-library search has no matches.
    public func refresh(root:URL,generation:UUID)throws->MediaIOProjectSnapshot {
        try collect(root:root,generation:generation,recentLimit:nil).snapshot
    }
    /// Enumerate/stamp the bounded directory, but only decode the most recent
    /// admitted rows. The caller can display these while a full refresh is
    /// pending; both results carry the caller's generation.
    public func recent(root:URL,generation:UUID,limit:Int=24)throws->MediaIORecentProjectPage {
        guard (1...128).contains(limit) else{throw MediaIOIssue.limit}
        return try collect(root:root,generation:generation,recentLimit:limit)
    }
    private struct Candidate {
        let url:URL
        let id:String
        let stamp:Stamp
    }
    /// The enumerator's error callback may occur while Foundation is walking
    /// its own state. Capture a failure without ever publishing a partial page.
    private final class DirectoryFailure: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func report() { lock.lock(); value = true; lock.unlock() }
        var occurred: Bool {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    private func collect(root:URL,generation:UUID,recentLimit:Int?)throws->MediaIORecentProjectPage {
        try Task.checkCancellation()
        guard root.isFileURL,try root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]).isDirectory==true,
              try root.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else{throw MediaIOIssue.badPath}
        // Do not request and sort an unbounded array before applying the cap.
        // Count every direct entry (including ignored/hidden entries), but
        // retain only admitted regular draft files. Never descend into folders.
        let failure = DirectoryFailure()
        guard let entries = FileManager.default.enumerator(at:root,includingPropertiesForKeys:nil,
            options:[.skipsSubdirectoryDescendants],errorHandler:{ _,_ in failure.report(); return false })
        else {throw MediaIOIssue.badPath}
        var admitted:[Candidate]=[]
        var visited=0
        while let entry=entries.nextObject() {
            try Task.checkCancellation()
            guard visited<8192 else{throw MediaIOIssue.limit}
            visited+=1
            guard let url=entry as? URL else{throw MediaIOIssue.badPath}
            let name=url.lastPathComponent,id:String
            if name=="project.json"{id="legacy"}
            else if name.hasPrefix("draft-"),url.pathExtension=="json",UUID(uuidString:String(url.deletingPathExtension().lastPathComponent.dropFirst(6))) != nil{id=String(url.deletingPathExtension().lastPathComponent.dropFirst(6))}
            else{continue}
            guard let key=Self.stamp(url)else{continue}
            admitted.append(.init(url:url,id:id,stamp:key))
        }
        guard !failure.occurred else{throw MediaIOIssue.badPath}
        let count=admitted.count
        if let recentLimit {
            admitted.sort{lhs,rhs in
                lhs.stamp.date==rhs.stamp.date ? lhs.id<rhs.id : lhs.stamp.date>rhs.stamp.date
            }
            admitted=Array(admitted.prefix(recentLimit))
        } else {
            // Preserve the established cache-retention ordering on full refresh.
            admitted.sort{$0.url.lastPathComponent<$1.url.lastPathComponent}
        }
        var nextDocs:[String:Document]=[:],nextTitles:[String:Title]=[:],rows:[MediaIOProjectRow]=[]
        var decodes=0,reads=0
        for candidate in admitted {
            try Task.checkCancellation()
            let url=candidate.url,id=candidate.id,key=candidate.stamp
            // Do not decode a row which already changed since discovery.
            if recentLimit != nil,Self.stamp(url) != key{continue}
            let path=url.standardizedFileURL.path,document:Document?
            if let cached=documents[path],cached.stamp==key{document=cached}
            else {
                do {
                    let data=try Self.read(url,expected:key,limit:maxDocumentBytes);decodes+=1
                    document = .init(stamp:key,summary:(try? JSONDecoder().decode(ProjectDocument.self,from:data)).map(Summary.init))
                } catch is CancellationError {throw CancellationError()}
                catch{
                    // A bounded/read-refused document has no summary, but a
                    // separately validated title sibling can still identify it.
                    // Do not cache a transient read failure as a decoded document.
                    document=nil
                }
            }
            let titleURL=url.deletingPathExtension().appendingPathExtension("title"),titlePath=titleURL.standardizedFileURL.path
            var title:String?=nil
            if let titleKey=Self.stamp(titleURL),titleKey.size<=512 {
                if let cached=titles[titlePath],cached.stamp==titleKey{title=cached.text;if nextTitles.count<capacity{nextTitles[titlePath]=cached}}
                else {
                    do {let data=try Self.read(titleURL,expected:titleKey,limit:512);reads+=1;title=Self.validTitle(data);if nextTitles.count<capacity{nextTitles[titlePath] = .init(stamp:titleKey,text:title)}}
                    catch is CancellationError{throw CancellationError()}catch{title=nil}
                }
            }
            guard Self.stamp(url)==key else{continue}
            if let document,nextDocs.count<capacity{nextDocs[path]=document}
            let s=document?.summary
            let footprint:MediaIOProjectFootprintInputs?
            if let references=s?.footprintReferences {
                footprint = .init(documentBytes:key.size,mediaReferences:references)
            } else {footprint=nil}
            rows.append(.init(id:id,title:title,fallbackTitle:s?.fallback,clipCount:s?.clips,modified:key.date,durationTicks:s?.duration ?? 0,coverAsset:s?.cover,coverTick:s?.tick,footprintInputs:footprint))
        }
        try Task.checkCancellation()
        if recentLimit != nil {
            // A first-page request must not reset an otherwise useful full
            // cache. Keep selected fresh entries first, then bounded old
            // entries. Every later use still requires an exact stamp match.
            for path in documents.keys.sorted() where nextDocs.count<capacity && nextDocs[path]==nil {
                nextDocs[path]=documents[path]
            }
            for path in titles.keys.sorted() where nextTitles.count<capacity && nextTitles[path]==nil {
                nextTitles[path]=titles[path]
            }
        }
        try Task.checkCancellation()
        documents=nextDocs;titles=nextTitles
        let snapshot=MediaIOProjectSnapshot(generation:generation,rows:rows.sorted{$0.modified==$1.modified ? $0.id<$1.id : $0.modified>$1.modified},documentDecodes:decodes,titleReads:reads)
        return .init(snapshot:snapshot,admittedCount:count)
    }
}
