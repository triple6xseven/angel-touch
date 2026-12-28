import XCTest
@testable import EditingCore

final class QuickPocketTests: XCTestCase {
    func testCanonicalPreferencesAndEmptyChoice() {
        XCTAssertEqual(QuickPocket(stored: nil).tools, QuickPocket.defaults)
        XCTAssertEqual(QuickPocket(stored: "").tools, [])
        let pocket = QuickPocket(stored: "split,unknown,split,smartCrop,framing")
        XCTAssertEqual(pocket.tools, [.split, .smartCrop, .framing])
        XCTAssertEqual(QuickPocket(stored: pocket.stored), pocket)
    }

    func testDirectDropReordersWithoutLosingUnavailablePins() {
        var pocket = QuickPocket(stored: "split,audioMix,framing,smartCrop")
        pocket.move(.split, to: .smartCrop)
        XCTAssertEqual(pocket.tools, [.audioMix, .framing, .smartCrop, .split])
        pocket.move(.split, to: .framing)
        XCTAssertEqual(pocket.tools, [.audioMix, .split, .framing, .smartCrop])
        let saved = pocket
        pocket.move(.split, to: .split)
        pocket.move(.beats, to: .split)
        pocket.move(.split, to: .beats)
        XCTAssertEqual(pocket, saved)
        XCTAssertEqual(QuickPocket(stored: pocket.stored), saved)
    }

    func testBoundedAndDeterministicReordering() {
        var pocket = QuickPocket(stored: QuickTool.allCases.map(\.rawValue).joined(separator: ","))
        XCTAssertEqual(pocket.tools.count, QuickPocket.capacity)
        pocket.toggle(.privacyMask)
        XCTAssertEqual(pocket.tools.count, QuickPocket.capacity)
        pocket.move(.split, by: -1)
        XCTAssertEqual(pocket.tools.first, .split)
        pocket.move(.split, by: -1)
        XCTAssertEqual(pocket.tools.first, .split)
        pocket.toggle(.split)
        pocket.toggle(.privacyMask)
        XCTAssertEqual(pocket.tools.last, .privacyMask)
        XCTAssertEqual(QuickPocket(stored: pocket.stored), pocket)
    }
}

extension QuickPocketTests {
    func testGainChangePreservesInheritedSourceRampAndOtherClip() throws {
        let asset = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 6000)
        let ramp = try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks: 0, sourceDurationTicks: 6000,
                    gainPercent: 80, fadeInTicks: 1800, fadeOutTicks: 1200))
        let a = Clip(assetID: asset.id, sourceStartTicks: 600, sourceDurationTicks: 1800,
                     audioEnvelope: ramp)
        let b = Clip(assetID: asset.id, sourceStartTicks: 2400, sourceDurationTicks: 1800,
                     timelineStartTicks: 1800, audioEnvelope: ramp)
        var p = Project(assets: [asset], clips: [a, b])
        try p.setAudioGain(clipID: a.id, gainPercent: 40)
        let actual = try XCTUnwrap(p.clips[0].audioEnvelope)
        XCTAssertEqual(actual.breakpointTicks, ramp.breakpointTicks)
        XCTAssertEqual(actual.sourceDurationTicks, ramp.sourceDurationTicks)
        XCTAssertEqual(actual.gain(atExactSourceTick: 600), ramp.gain(atExactSourceTick: 600) / 2, accuracy: 1e-10)
        XCTAssertEqual(p.clips[1], b)
        let before = p
        XCTAssertThrowsError(try p.setAudioGain(clipID: a.id, gainPercent: 101))
        XCTAssertEqual(p, before)
    }
}
