// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class MediaIOContractTests: XCTestCase {
    func testOrientationAndCheckedDecodeBudget() throws {
        XCTAssertEqual(try MediaIOPhotoDimensions(width:4000,height:3000,orientation:6),try MediaIOPhotoDimensions(width:3000,height:4000))
        XCTAssertEqual(try MediaIOPhotoDimensions(width:4000,height:3000,orientation:2),try MediaIOPhotoDimensions(width:4000,height:3000))
        XCTAssertThrowsError(try MediaIOPhotoDimensions(width:8000,height:4000)) { XCTAssertEqual($0 as? MediaIOIssue,.limit) }
        XCTAssertThrowsError(try MediaIOPhotoDimensions(width:Int.max,height:2))
        XCTAssertThrowsError(try MediaIOPhotoDimensions(width:0,height:1))
        XCTAssertThrowsError(try MediaIOPhotoDimensions(width:1,height:1,orientation:9))
        XCTAssertFalse(MediaIOImageFormat.jpeg.admitsAlpha); XCTAssertTrue(MediaIOImageFormat.png.admitsAlpha)
    }

    func testChannelShapeRefusesDownmixAndUnknownLayout() {
        XCTAssertEqual(MediaIOAudioShape.admittedChannels([]),0)
        XCTAssertEqual(MediaIOAudioShape.admittedChannels([1]),1)
        XCTAssertEqual(MediaIOAudioShape.admittedChannels([2,2]),2)
        for counts in [[0],[1,2],[6],[2,0]] { XCTAssertNil(MediaIOAudioShape.admittedChannels(counts)) }
        XCTAssertTrue(MediaIOAudioShape.preserves(source:2,output:2))
        XCTAssertFalse(MediaIOAudioShape.preserves(source:2,output:1))
        XCTAssertFalse(MediaIOAudioShape.preserves(source:0,output:1))
        XCTAssertFalse(MediaIOAudioShape.preserves(source:6,output:6))
    }

    func testOneRetainedResultBlocksRepeatedConversionsUntilDiscard() throws {
        let fm=FileManager.default, folder=try root(); defer { try? fm.removeItem(at:folder) }
        let borrowed=folder.appendingPathComponent("original.bin")
        let original=Data([1,2,3]);try original.write(to:borrowed)
        var owner=MediaIOResultOwnership()
        for iteration in 0..<4 {
            XCTAssertTrue(owner.beginWork());XCTAssertFalse(owner.beginWork())
            let stage=try MediaIOOwnedStage.create(in:folder,filename:"output.bin")
            try Data(repeating:UInt8(iteration),count:4096).write(to:stage.file)
            let output=folder.appendingPathComponent("result-\(iteration).bin")
            _=try stage.publish(to:output);stage.discard()
            XCTAssertTrue(owner.finishWork(published:true));XCTAssertFalse(owner.beginWork())
            XCTAssertTrue(owner.canDiscard)
            // A failed deletion must not acknowledge discard or admit another output.
            XCTAssertThrowsError(try fm.removeItem(at:folder.appendingPathComponent("missing-\(iteration)")))
            XCTAssertTrue(fm.fileExists(atPath:output.path));XCTAssertFalse(owner.beginWork())
            try fm.removeItem(at:output);XCTAssertTrue(owner.acknowledgeDiscard())
            XCTAssertEqual(try fm.contentsOfDirectory(atPath:folder.path),["original.bin"])
            XCTAssertEqual(try Data(contentsOf:borrowed),original)
        }
        XCTAssertTrue(owner.beginWork());XCTAssertTrue(owner.finishWork(published:false))
        XCTAssertTrue(owner.canStart)
    }

    func testSharingRejectsStaleCallbacksAndDefersCloseCleanup() {
        var owner=MediaIOResultOwnership();let first=UUID(),second=UUID()
        XCTAssertTrue(owner.beginWork());XCTAssertTrue(owner.finishWork(published:true))
        XCTAssertTrue(owner.beginShare(token:first));XCTAssertFalse(owner.beginShare(token:second))
        XCTAssertFalse(owner.acknowledgeDiscard());XCTAssertFalse(owner.beginWork())
        XCTAssertFalse(owner.finishShare(token:second));XCTAssertTrue(owner.sharing)
        XCTAssertTrue(owner.finishShare(token:first));XCTAssertTrue(owner.beginShare(token:second))
        owner.close();XCTAssertFalse(owner.mayCleanup)
        XCTAssertFalse(owner.finishShare(token:first));XCTAssertFalse(owner.mayCleanup)
        XCTAssertTrue(owner.finishShare(token:second));XCTAssertTrue(owner.mayCleanup)
        XCTAssertFalse(owner.beginWork());XCTAssertFalse(owner.acknowledgeDiscard())
        XCTAssertFalse(owner.finishShare(token:second))
    }

    func testClosingWhileWorkIsInFlightWaitsForTerminalResult() {
        for published in [false,true] {
            var owner=MediaIOResultOwnership();XCTAssertTrue(owner.beginWork())
            owner.close();XCTAssertFalse(owner.mayCleanup);XCTAssertFalse(owner.beginWork())
            XCTAssertFalse(owner.beginShare(token:UUID()));XCTAssertTrue(owner.finishWork(published:published))
            XCTAssertTrue(owner.mayCleanup);XCTAssertFalse(owner.finishWork(published:false))
            XCTAssertFalse(owner.beginWork())
        }
    }

    func testOwnedOutputDistinguishesAbsenceReplacementAndWorkspaceChange() throws {
        let fm=FileManager.default, folder=try root();defer{try? fm.removeItem(at:folder)}
        let workspace=folder.appendingPathComponent("workspace",isDirectory:true)
        try fm.createDirectory(at:workspace,withIntermediateDirectories:false)
        let original=folder.appendingPathComponent("original.bin");try Data([21]).write(to:original)
        let stage=try MediaIOOwnedStage.create(in:workspace,filename:"out.bin");defer{stage.discard()}
        try Data([42]).write(to:stage.file)
        let dest=workspace.appendingPathComponent("published.bin")
        let owner=try MediaIOOwnedOutput(staged:stage.file,destination:dest)
        _=try stage.publish(to:dest);XCTAssertTrue(try owner.isPresent())
        try fm.moveItem(at:dest,to:workspace.appendingPathComponent("parked.bin"))
        try Data([99]).write(to:dest)
        XCTAssertThrowsError(try owner.isPresent());XCTAssertThrowsError(try owner.release())
        XCTAssertEqual(try Data(contentsOf:dest),Data([99]))
        try fm.removeItem(at:dest);XCTAssertFalse(try owner.isPresent())
        XCTAssertEqual(try owner.release(),.alreadyAbsent)
        let moved=folder.appendingPathComponent("moved",isDirectory:true)
        try fm.moveItem(at:workspace,to:moved);try fm.createDirectory(at:workspace,withIntermediateDirectories:false)
        XCTAssertThrowsError(try owner.release()) // parent generation changed; not absent
        XCTAssertEqual(try Data(contentsOf:original),Data([21]))
    }

    func testOwnedOutputRemovesOnlyRegisteredFile() throws {
        let fm=FileManager.default,folder=try root();defer{try? fm.removeItem(at:folder)}
        let stage=try MediaIOOwnedStage.create(in:folder,filename:"out.bin");defer{stage.discard()}
        try Data([42]).write(to:stage.file)
        let dest=folder.appendingPathComponent("published.bin")
        let owner=try MediaIOOwnedOutput(staged:stage.file,destination:dest)
        _=try stage.publish(to:dest)
        XCTAssertEqual(try owner.release(),.removed);XCTAssertEqual(try owner.release(),.alreadyAbsent)
        XCTAssertEqual(try Data(contentsOf:stage.file),Data([42]))
    }

    private func root() throws -> URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent("angel-media-io-test-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false); return url
    }

    func testExclusivePublicationSharesInodeAndPreservesBorrowedSource() throws {
        let fm=FileManager.default, folder=try root(); defer { try? fm.removeItem(at:folder) }
        let borrowed=folder.appendingPathComponent("input.mov"), destination=folder.appendingPathComponent("output.mov")
        let original=Data((0..<65536).map{UInt8($0%251)}); try original.write(to:borrowed)
        let stage=try MediaIOOwnedStage.create(in:folder,filename:"movie.mov"); defer { stage.discard() }
        try fm.copyItem(at:borrowed,to:stage.file)
        let before=try fm.attributesOfItem(atPath:stage.file.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(before)
        XCTAssertEqual(try stage.publish(to:destination),Int64(original.count))
        let after=try fm.attributesOfItem(atPath:destination.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(before,after)
        XCTAssertThrowsError(try stage.publish(to:destination)) { XCTAssertEqual($0 as? MediaIOIssue,.conflict) }
        stage.discard()
        XCTAssertFalse(fm.fileExists(atPath:stage.directory.path))
        XCTAssertEqual(try Data(contentsOf:destination),original)
        XCTAssertEqual(try Data(contentsOf:borrowed),original)
    }

    func testRefusesEmptyLinkTraversalAndOccupiedDestination() throws {
        let fm=FileManager.default, folder=try root(); defer { try? fm.removeItem(at:folder) }
        for name in ["../escape","a/b","a\\b",".",".."] { XCTAssertThrowsError(try MediaIOOwnedStage.create(in:folder,filename:name)) }
        let stage=try MediaIOOwnedStage.create(in:folder,filename:"x.png"); defer { stage.discard() }
        let out=folder.appendingPathComponent("out.png"), original=folder.appendingPathComponent("original.png")
        try Data([99]).write(to:out); try Data([42]).write(to:original)
        XCTAssertThrowsError(try stage.publish(to:out))
        try Data().write(to:stage.file); XCTAssertThrowsError(try stage.publish(to:out))
        try fm.removeItem(at:stage.file); try fm.createSymbolicLink(at:stage.file,withDestinationURL:original)
        XCTAssertThrowsError(try stage.publish(to:out))
        try fm.removeItem(at:stage.file); try Data([77]).write(to:stage.file)
        XCTAssertThrowsError(try stage.publish(to:out)) { XCTAssertEqual($0 as? MediaIOIssue,.conflict) }
        XCTAssertEqual(try Data(contentsOf:out),Data([99]))
        XCTAssertEqual(try Data(contentsOf:original),Data([42]))
    }

    func testReplacedStageAndParentAreNotOwnedByStaleLease() throws {
        let folder = try root(); defer { try? FileManager.default.removeItem(at: folder) }
        let fm = FileManager.default
        let workspace = folder.appendingPathComponent("workspace", isDirectory: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false)
        let stage = try MediaIOOwnedStage.create(in: workspace, filename: "media.bin")
        try Data([1, 2, 3]).write(to: stage.file)
        let original = workspace.appendingPathComponent("saved-original", isDirectory: true)
        try fm.moveItem(at: stage.directory, to: original)
        try fm.createDirectory(at: stage.directory, withIntermediateDirectories: false)
        try Data([99]).write(to: stage.file)
        let destination = workspace.appendingPathComponent("published.bin")
        XCTAssertThrowsError(try stage.verifiedBytes()) { XCTAssertEqual($0 as? MediaIOIssue, .failedVerification) }
        XCTAssertThrowsError(try stage.publish(to: destination))
        XCTAssertFalse(fm.fileExists(atPath: destination.path))
        XCTAssertThrowsError(try stage.discardChecked()) { XCTAssertEqual($0 as? MediaIOIssue, .failedVerification) }
        XCTAssertTrue(fm.fileExists(atPath: stage.file.path))
        if fm.fileExists(atPath: stage.file.path) { XCTAssertEqual(try Data(contentsOf: stage.file), Data([99])) }
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("media.bin")), Data([1, 2, 3]))

        let legitimate = try MediaIOOwnedStage.create(in: workspace, filename: "other.bin")
        try Data([7]).write(to: legitimate.file)
        let moved = folder.appendingPathComponent("old-workspace", isDirectory: true)
        try fm.moveItem(at: workspace, to: moved)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false)
        XCTAssertThrowsError(try legitimate.discardChecked()) { XCTAssertEqual($0 as? MediaIOIssue, .badPath) }
        let retained = moved.appendingPathComponent(legitimate.directory.lastPathComponent).appendingPathComponent("other.bin")
        XCTAssertEqual(try Data(contentsOf: retained), Data([7]))
        let fresh = try MediaIOOwnedStage.create(in: workspace, filename: "fresh.bin")
        try Data([5]).write(to: fresh.file)
        try fresh.discardChecked(); try fresh.discardChecked()
        XCTAssertFalse(fm.fileExists(atPath: fresh.directory.path))
    }

    func testCancellationNeverPublishes() async throws {
        let fm=FileManager.default, folder=try root(); defer { try? fm.removeItem(at:folder) }
        let stage=try MediaIOOwnedStage.create(in:folder,filename:"x.mp4"); defer { stage.discard() }
        try Data([1]).write(to:stage.file)
        let out=folder.appendingPathComponent("x.mp4")
        let task=Task { try? await Task.sleep(nanoseconds:1_000_000_000); return try stage.publish(to:out) }
        task.cancel()
        do { _ = try await task.value; XCTFail("canceled publication succeeded") } catch is CancellationError {}
        XCTAssertFalse(fm.fileExists(atPath:out.path))
        stage.discard(); XCTAssertFalse(fm.fileExists(atPath:stage.directory.path))
    }
}
