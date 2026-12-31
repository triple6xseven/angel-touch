// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class AudioFilePlanTests: XCTestCase {
    private let source = UUID()
    private typealias Plan = AudioFilePlan

    private func probe(_ codec: Plan.Codec = .aac, id: Int32 = 7, ordinal: Int = 2,
                       channels: UInt32 = 2, sampleRate: Double = 48_000, seconds: Double = 2) -> Plan? {
        Plan(sourceID: source, trackID: id, ordinal: ordinal, codec: codec, channels: channels,
             sampleRate: sampleRate, seconds: seconds)
    }

    func testTopologyDoesNotConfuseAnOrdinalWithATrackID() throws {
        let track = try XCTUnwrap(probe())
        XCTAssertEqual(track.sourceID, source)
        XCTAssertEqual(track.trackID, 7)
        XCTAssertEqual(track.ordinal, 2)
        XCTAssertEqual(track.formats, [.packets, .wave])
        XCTAssertEqual(track.filename(for: .packets), "Angel-Track-2.m4a")
        XCTAssertEqual(track.filename(for: .wave), "Angel-Track-2.wav")
        XCTAssertNotEqual(track, probe(id: 8))
        XCTAssertNil(probe(id: 0))
        XCTAssertNil(probe(ordinal: 0))
        XCTAssertNil(probe(ordinal: .max))
    }

    func testNoSilentFallbackOrReductionToStereo() throws {
        XCTAssertEqual(probe(.alac)?.formats, [.packets, .wave])
        XCTAssertEqual(probe(.other)?.formats, [.wave])
        XCTAssertEqual(probe(.aac, channels: 6)?.formats, [.packets])
        XCTAssertEqual(probe(.other, channels: 6)?.formats, [])
        let wide = try XCTUnwrap(Plan(sourceID: source, trackID: 2, ordinal: 1, codec: .alac,
                                       channels: 2, sampleRate: 44_100, seconds: 3, floatCompatible: false))
        XCTAssertEqual(wide.formats, [.packets])
        XCTAssertNil(probe(channels: 0))
        XCTAssertNil(probe(channels: UInt32.max))
        for bad in [Double.nan, .infinity, -.infinity, 0, -1, 44_100.1, 1_000_000] {
            XCTAssertNil(probe(sampleRate: bad))
        }
        for bad in [Double.nan, .infinity, -.infinity, 0, -1, .greatestFiniteMagnitude] {
            XCTAssertNil(probe(seconds: bad))
        }
    }

    func testFloatWaveBudgetKeepsRateAndAccountsForEveryChannel() throws {
        let item = try XCTUnwrap(probe())
        XCTAssertEqual(item.estimatedWaveBytes, 768_000 + 58)
        let mono = try XCTUnwrap(probe(channels: 1, sampleRate: 16_000, seconds: 5))
        XCTAssertEqual(mono.estimatedWaveBytes, 320_058)
        let high = try XCTUnwrap(probe(channels: 2, sampleRate: 192_000, seconds: 1_400))
        XCTAssertGreaterThan(high.estimatedWaveBytes, Plan.maximumFileBytes)
        XCTAssertEqual(high.formats, [.packets])
        XCTAssertFalse(high.permits(.wave, payload: 100, fileBytes: 158))
    }

    func testCannotPublishEmptyInconsistentOrOversizePayload() throws {
        let item = try XCTUnwrap(probe())
        XCTAssertFalse(item.permits(.wave, payload: 0, fileBytes: 58))
        XCTAssertFalse(item.permits(.packets, payload: 101, fileBytes: 100))
        XCTAssertFalse(item.permits(.packets, payload: 1, fileBytes: .max))
        XCTAssertFalse(item.permits(.wave, payload: .max, fileBytes: .max))
        XCTAssertFalse(item.permits(.wave, payload: 33, fileBytes: 91))
        XCTAssertFalse(item.permits(.wave, payload: 32, fileBytes: 91))
        XCTAssertFalse(item.permits(.wave, payload: -10, fileBytes: 48))
        XCTAssertTrue(item.permits(.wave, payload: 768_000, fileBytes: 768_058))
        XCTAssertTrue(item.permits(.packets, payload: 256, fileBytes: 511))
        XCTAssertFalse(try XCTUnwrap(probe(.other)).permits(.packets, payload: 256, fileBytes: 511))
    }

    func testOneMonotonicProgressStreamPerRequest() throws {
        let id = UUID()
        var copy = Plan.Progress(id: id)
        XCTAssertFalse(copy.accept(0.5, for: UUID()))
        XCTAssertFalse(copy.accept(.nan, for: id))
        XCTAssertFalse(copy.accept(-0.2, for: id))
        XCTAssertFalse(copy.accept(.infinity, for: id))
        XCTAssertFalse(copy.accept(1.3, for: id))
        XCTAssertTrue(copy.accept(0.4, for: id))
        XCTAssertFalse(copy.accept(0.2, for: id))
        XCTAssertFalse(copy.accept(0.4, for: id))
        XCTAssertEqual(copy.fraction, 0.4)
        XCTAssertTrue(copy.accept(1, for: id))
    }

    func testExtractShortcutCanBeClearedAndReassignedInAnOlderLayout() throws {
        var keyboard = TimelineKeyboard()
        let key = try TimelineShortcut("e", .shift)
        XCTAssertEqual(keyboard[.extractAudio], key)
        try keyboard.set(nil, for: .extractAudio)
        try keyboard.set(key, for: .addMarker)
        XCTAssertNil(keyboard[.extractAudio])
        XCTAssertThrowsError(try keyboard.set(key, for: .extractAudio))
    }
}
