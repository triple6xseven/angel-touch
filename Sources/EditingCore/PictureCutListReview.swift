// SPDX-License-Identifier: MIT
import Foundation

/// A prepared, offline cut list is a review result, not a share authorization.
/// Keep its data and the local relink map inaccessible until the host checks
/// the exact active editing snapshot, including edit/undo and reopen epochs.
public struct PictureCutListReview: Sendable {
    public struct Context: Equatable, Sendable {
        public let projectKey: String
        public let sequenceID: UUID?
        public let workspaceEpoch: UUID
        public let revision: UUID
        public let requestID: UUID

        public init(projectKey: String, sequenceID: UUID?, workspaceEpoch: UUID,
                    revision: UUID, requestID: UUID) {
            self.projectKey = projectKey
            self.sequenceID = sequenceID
            self.workspaceEpoch = workspaceEpoch
            self.revision = revision
            self.requestID = requestID
        }
    }

    public enum Issue: Error, Equatable, Sendable {
        case invalidContext, staleReview
    }

    public struct Summary: Equatable, Sendable {
        public let editRate: PictureCutListOTIO.EditRate
        public let timelineDurationTicks: Int64
        public let pictureCuts: Int
        public let gaps: Int
        public let sources: Int
        public let byteCount: Int
        public let selection: Range<Int64>?
        public let eligibleEditRates: [PictureCutListOTIO.EditRate]
    }

    private let context: Context
    private let snapshot: Project
    private let result: PictureCutListOTIO.Export
    public let summary: Summary

    public init(project: Project, context: Context,
                rate: PictureCutListOTIO.EditRate = .projectClock,
                selection: Range<Int64>? = nil) throws {
        try Task.checkCancellation()
        guard !context.projectKey.isEmpty, context.projectKey.utf8.count <= 1024 else {
            throw Issue.invalidContext
        }
        let result = try PictureCutListOTIO.export(
            project, scope: .pictureTimingOnlyWithOfflineSources, rate: rate, selection: selection)
        try Task.checkCancellation()
        self.context = context
        self.snapshot = project
        self.result = result
        self.summary = .init(editRate: result.editRate,
                             timelineDurationTicks: result.timelineDurationTicks,
                             pictureCuts: result.pictureCuts, gaps: result.gaps,
                             sources: result.localBindings.count, byteCount: result.data.count,
                             selection: result.selection, eligibleEditRates: result.eligibleEditRates)
    }

    /// The caller must pass the CURRENT revision and request, not the
    /// context captured when the worker started. No filesystem reads occur.
    public func matches(project: Project, context: Context, selection: Range<Int64>? = nil) -> Bool {
        self.context == context && snapshot == project && selection == result.selection
    }

    private func requireCurrent(project: Project, context: Context, selection: Range<Int64>?) throws {
        try Task.checkCancellation()
        guard matches(project: project, context: context, selection: selection) else { throw Issue.staleReview }
        try Task.checkCancellation()
    }

    /// Only the offline JSON belongs in the share item. The local map is
    /// returned through a different, non-Codable entry point below.
    /// Recheck after asynchronous staging and before presenting a share lease.
    public func shareData(project: Project, context: Context, selection: Range<Int64>? = nil) throws -> Data {
        try requireCurrent(project: project, context: context, selection: selection)
        return result.data
    }

    /// Local inspection only: this is not part of an exported file and is
    /// not proof that the underlying media file still exists or is unchanged.
    public func localBindings(project: Project, context: Context,
                              selection: Range<Int64>? = nil) throws -> [PictureCutListOTIO.SourceBinding] {
        try requireCurrent(project: project, context: context, selection: selection)
        return result.localBindings
    }
}
