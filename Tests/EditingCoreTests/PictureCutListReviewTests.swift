// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class PictureCutListReviewTests: XCTestCase {
    private typealias Context = PictureCutListReview.Context
    private func fixture() -> Project {
        let a = MediaAsset(filename: "private-a.mov", kind: .video, durationTicks: 1_200)
        let b = MediaAsset(filename: "private-a.mov", kind: .video, durationTicks: 1_200)
        return Project(assets: [b, a], clips: [
            Clip(assetID: a.id, sourceStartTicks: 24, sourceDurationTicks: 72, timelineStartTicks: 48),
            Clip(assetID: b.id, sourceStartTicks: 96, sourceDurationTicks: 48, timelineStartTicks: 144)
        ])
    }
    private func context() -> Context {
        .init(projectKey: "local-only", sequenceID: UUID(), workspaceEpoch: UUID(),
              revision: UUID(), requestID: UUID())
    }
    private func assertStale(_ review: PictureCutListReview, _ project: Project, _ context: Context,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(review.matches(project: project, context: context), file: file, line: line)
        XCTAssertThrowsError(try review.shareData(project: project, context: context), file: file, line: line) {
            XCTAssertEqual($0 as? PictureCutListReview.Issue, .staleReview, file: file, line: line)
        }
        XCTAssertThrowsError(try review.localBindings(project: project, context: context), file: file, line: line) {
            XCTAssertEqual($0 as? PictureCutListReview.Issue, .staleReview, file: file, line: line)
        }
    }

    func testFreshReviewSharesOnlyOfflineBytesAndSeparateRelinkMap() throws {
        let p = fixture(), c = context()
        let review = try PictureCutListReview(project: p, context: c, rate: .fps25)
        let bytes = try review.shareData(project: p, context: c)
        let expected = try PictureCutListOTIO.export(p, scope: .pictureTimingOnlyWithOfflineSources, rate: .fps25)
        XCTAssertEqual(bytes, expected.data)
        XCTAssertEqual(review.summary.timelineDurationTicks, 192)
        XCTAssertEqual(review.summary.pictureCuts, 2)
        XCTAssertEqual(review.summary.gaps, 2)
        XCTAssertEqual(review.summary.sources, 2)
        XCTAssertEqual(review.summary.byteCount, bytes.count)
        XCTAssertEqual(review.summary.editRate, .fps25)
        let bindings = try review.localBindings(project: p, context: c)
        XCTAssertEqual(bindings.map(\.assetID), p.clips.map(\.assetID))
        let string = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        XCTAssertFalse(string.contains(c.projectKey))
        for binding in bindings {
            XCTAssertFalse(string.localizedCaseInsensitiveContains(binding.assetID.uuidString))
        }
        XCTAssertFalse(string.contains("private-a.mov"))
    }

    func testSelectedReviewRequiresExactLiveWindowEvenWhenGraphAndContextMatch() throws {
        let p=fixture(), c=context()
        let range: Range<Int64> = 72..<144
        let review=try PictureCutListReview(project:p,context:c,rate:.fps25,selection:range)
        XCTAssertEqual(review.summary.selection,range)
        XCTAssertEqual(review.summary.timelineDurationTicks,72)
        XCTAssertEqual(review.summary.pictureCuts,1)
        XCTAssertEqual(review.summary.gaps,1)
        XCTAssertEqual(review.summary.eligibleEditRates,[.projectClock,.fps25,.fps50])
        XCTAssertTrue(review.matches(project:p,context:c,selection:range))
        XCTAssertFalse(review.matches(project:p,context:c))
        let exact=try review.shareData(project:p,context:c,selection:range)
        XCTAssertEqual(exact,try PictureCutListOTIO.export(p,scope:.pictureTimingOnlyWithOfflineSources,
            rate:.fps25,selection:range).data)
        XCTAssertEqual(try review.localBindings(project:p,context:c,selection:range).map(\.assetID),[p.clips[0].assetID])
        for changed in [nil, 48..<120, 72..<145] as [Range<Int64>?] {
            XCTAssertThrowsError(try review.shareData(project:p,context:c,selection:changed)) {
                XCTAssertEqual($0 as? PictureCutListReview.Issue,.staleReview)
            }
            XCTAssertThrowsError(try review.localBindings(project:p,context:c,selection:changed)) {
                XCTAssertEqual($0 as? PictureCutListReview.Issue,.staleReview)
            }
        }
    }

    func testIdenticalGraphCannotReuseReviewAfterReopenUndoOrNewRequest() throws {
        let p = fixture(), c = context()
        let review = try PictureCutListReview(project: p, context: c)
        let variants: [Context] = [
            .init(projectKey: "other-project", sequenceID: c.sequenceID, workspaceEpoch: c.workspaceEpoch, revision: c.revision, requestID: c.requestID),
            .init(projectKey: c.projectKey, sequenceID: UUID(), workspaceEpoch: c.workspaceEpoch, revision: c.revision, requestID: c.requestID),
            .init(projectKey: c.projectKey, sequenceID: c.sequenceID, workspaceEpoch: UUID(), revision: c.revision, requestID: c.requestID),
            .init(projectKey: c.projectKey, sequenceID: c.sequenceID, workspaceEpoch: c.workspaceEpoch, revision: UUID(), requestID: c.requestID),
            .init(projectKey: c.projectKey, sequenceID: c.sequenceID, workspaceEpoch: c.workspaceEpoch, revision: c.revision, requestID: UUID())
        ]
        for changed in variants { assertStale(review, p, changed) }
        XCTAssertTrue(review.matches(project: p, context: c))
    }

    func testSameCanonicalBytesDoNotProveSameSourceOrGraph() throws {
        let p = fixture(), c = context()
        let review = try PictureCutListReview(project: p, context: c)
        let original = try review.shareData(project: p, context: c)
        var changed = p
        let old = changed.assets[0].id, replacement = UUID()
        changed.assets[0].id = replacement
        for i in changed.clips.indices where changed.clips[i].assetID == old {
            changed.clips[i].assetID = replacement
        }
        changed.assets[0].filename = "other-private.mov"
        XCTAssertEqual(try PictureCutListOTIO.export(changed, scope: .pictureTimingOnlyWithOfflineSources).data, original)
        assertStale(review, changed, c)
        changed = p
        changed.clips[0].timelineStartTicks += 1
        assertStale(review, changed, c)
        changed = p
        changed.assets.append(MediaAsset(filename: "unused.wav", kind: .audio, durationTicks: 24))
        XCTAssertEqual(try PictureCutListOTIO.export(changed, scope: .pictureTimingOnlyWithOfflineSources).data, original)
        assertStale(review, changed, c)
    }

    func testAdmissionFailureAndCancellationCannotReturnShareBytes() async throws {
        let p = fixture(), c = context()
        let invalid = Context(projectKey: "", sequenceID: nil, workspaceEpoch: c.workspaceEpoch, revision: c.revision, requestID: c.requestID)
        XCTAssertThrowsError(try PictureCutListReview(project: p, context: invalid)) {
            XCTAssertEqual($0 as? PictureCutListReview.Issue, .invalidContext)
        }
        var unsupported = p
        unsupported.clips[0].reversed = true
        XCTAssertThrowsError(try PictureCutListReview(project: unsupported, context: c)) {
            XCTAssertEqual($0 as? PictureCutListOTIO.Issue, .unsupportedClip)
        }
        let review = try PictureCutListReview(project: p, context: c)
        let prepare = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PictureCutListReview(project: p, context: c)
        }
        do { _ = try await prepare.value; XCTFail("cancelled preparation returned a review") }
        catch is CancellationError {}
        let consume = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try review.shareData(project: p, context: c)
        }
        do { _ = try await consume.value; XCTFail("cancelled consumption returned bytes") }
        catch is CancellationError {}
    }
}
