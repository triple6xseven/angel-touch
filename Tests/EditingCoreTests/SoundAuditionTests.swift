// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundAuditionTests: XCTestCase {
    func testInvalidSourcesAndSubsecondSounds() throws {
        for value in [Double.nan, .infinity, -.infinity, -1, 0] {
            XCTAssertNil(SoundAudition(duration: value))
        }
        var sound = try XCTUnwrap(SoundAudition(duration: 0.05))
        XCTAssertFalse(sound.markA(at: 0))
        sound.toggleRepeat()
        XCTAssertTrue(sound.repeatsWholeSound)
        XCTAssertEqual(sound.startPosition(from: 0.05), 0)
    }

    func testPartialMarksAreNotAnActiveLoop() throws {
        var sound = try XCTUnwrap(SoundAudition(duration: 2))
        XCTAssertFalse(sound.markB(at: 0.4))
        XCTAssertTrue(sound.markA(at: 0.35))
        XCTAssertNil(sound.region)
        XCTAssertFalse(sound.isRepeating)
        XCTAssertEqual(sound.seek(to: 1.4), 1.4)
        XCTAssertFalse(sound.markB(at: 0.34))
        XCTAssertFalse(sound.markB(at: 0.43))
        XCTAssertTrue(sound.markB(at: 0.45))
        XCTAssertEqual(sound.repeatedRegion, 0.35..<0.45)
        XCTAssertFalse(sound.repeatsWholeSound)
    }

    func testExplicitOutsideSeekDisablesRepeatButRetainsBothMarks() throws {
        var sound = try XCTUnwrap(SoundAudition(duration: 10))
        XCTAssertTrue(sound.markA(at: 1))
        XCTAssertTrue(sound.markB(at: 8))
        XCTAssertEqual(sound.seek(to: 1), 1)
        XCTAssertEqual(sound.seek(to: 7.999), 7.999)
        XCTAssertTrue(sound.isRepeating)
        XCTAssertEqual(sound.seek(to: 8), 8)
        XCTAssertEqual(sound.region, 1..<8)
        XCTAssertFalse(sound.isRepeating)
        XCTAssertEqual(sound.startPosition(from: 8), 8)
        sound.toggleRepeat()
        XCTAssertEqual(sound.startPosition(from: 8), 1)
        XCTAssertEqual(sound.startPosition(from: 0.9), 1)
        XCTAssertEqual(sound.startPosition(from: 6.25), 6.25)
        XCTAssertEqual(sound.seek(to: -50), 0)
        XCTAssertFalse(sound.isRepeating)
    }

    func testRejectedMarksAndNonfiniteSeeksDoNotDamageALiveLoop() throws {
        var sound = try XCTUnwrap(SoundAudition(duration: 1))
        XCTAssertTrue(sound.markA(at: 0.9))
        XCTAssertTrue(sound.markB(at: 1))
        let original = sound
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertNil(sound.seek(to: value))
            XCTAssertFalse(sound.markA(at: value))
            XCTAssertFalse(sound.markB(at: value))
        }
        XCTAssertFalse(sound.markA(at: 0.901))
        XCTAssertFalse(sound.markA(at: -1))
        XCTAssertFalse(sound.markB(at: 1.1))
        XCTAssertEqual(sound, original)
    }

    func testReplaceAndClearMarksDoNotLeaveWholeFileLoopRunning() throws {
        var sound = try XCTUnwrap(SoundAudition(duration: 80))
        sound.toggleRepeat()
        XCTAssertTrue(sound.repeatsWholeSound)
        XCTAssertTrue(sound.markA(at: 45.125))
        XCTAssertFalse(sound.isRepeating)
        XCTAssertTrue(sound.markB(at: 62))
        XCTAssertTrue(sound.markA(at: 1))
        XCTAssertFalse(sound.isRepeating)
        XCTAssertNil(sound.region)
        XCTAssertTrue(sound.markB(at: 45))
        sound.clear()
        XCTAssertNil(sound.pointA)
        XCTAssertNil(sound.region)
        XCTAssertFalse(sound.isRepeating)
    }

    func testSeekAndRestartUseTheRealSoundBoundary() throws {
        var sound = try XCTUnwrap(SoundAudition(duration: 3.125))
        XCTAssertEqual(sound.seek(to: 7), 3.125)
        XCTAssertEqual(sound.startPosition(from: 3.125), 0)
        XCTAssertEqual(sound.startPosition(from: 3.124), 3.124)
        XCTAssertEqual(sound.startPosition(from: .nan), 0)
        XCTAssertTrue(sound.markA(at: 1))
        XCTAssertTrue(sound.markB(at: 3.125))
        XCTAssertEqual(sound.startPosition(from: 3.125), 1)
        XCTAssertEqual(sound.startPosition(from: .infinity), 1)
    }
}
