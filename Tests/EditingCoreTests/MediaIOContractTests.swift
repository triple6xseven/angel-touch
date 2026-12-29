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
