import XCTest
@testable import EditingCore

final class RetimedExportCoverageTests: XCTestCase {
    func testNativeBuild284DecodeFailureAdmitsOnlyBoundedRetimedGraph() {
        func admits(_ domain: String = "AVFoundationErrorDomain", _ code: Int = -11821,
                    duration: Int64 = 8100, scaled: Bool = true, audio: Bool = true,
                    uhd: Bool = true) -> Bool {
            RetimedExportCoverage.permitsDecodeRecovery(domain: domain, code: code,
                durationTicks: duration, hasScaledPicture: scaled, hasAudio: audio, withinUHD: uhd)
        }
        XCTAssertTrue(admits())
        XCTAssertTrue(admits(duration: 36_000))
        XCTAssertFalse(admits("NSOSStatusErrorDomain", -11821))
        XCTAssertFalse(admits("AVFoundationErrorDomain", -11800))
        XCTAssertFalse(admits("NSCocoaErrorDomain", 640))
        XCTAssertFalse(admits(duration: 36_001))
        XCTAssertFalse(admits(duration: 0))
        XCTAssertFalse(admits(scaled: false))
        XCTAssertFalse(admits(audio: false))
        XCTAssertFalse(admits(uhd: false))
    }

    func testNativeBuild269TerminalPCMOverrunCopiesOnlyAuthoredSamples() {
        // Observed 48 kHz, 13.5 s timeline: 4895 samples begin at 647168.
        // Exactly 832 original samples belong inside [0, 648000).
        XCTAssertEqual(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:647168,packetFrames:4895,previousEndFrame:647168,endFrame:648000),832)
        XCTAssertNil(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:647168,packetFrames:4895,previousEndFrame:647167,endFrame:648000))
        XCTAssertNil(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:647168,packetFrames:4895,previousEndFrame:647169,endFrame:648000))
        XCTAssertNil(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:647168,packetFrames:832,previousEndFrame:647168,endFrame:648000))
        XCTAssertNil(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:648000,packetFrames:4895,previousEndFrame:648000,endFrame:648000))
        XCTAssertNil(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:647168,packetFrames:831,previousEndFrame:647168,endFrame:648000))
        XCTAssertNil(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:647168,packetFrames:4895,previousEndFrame:nil,endFrame:648000))
        XCTAssertEqual(RetimedExportCoverage.terminalPCMFrameCount(
            startFrame:0,packetFrames:1000,previousEndFrame:nil,endFrame:80),80)
    }

    func testNativeBuild263TruncatedPictureAndAudioCannotPublish() {
        // Actual native 13.5s graph: video 13.3666667 and audio 6.6633333s.
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8020,pictureEnd:8020,
                                                     expectedAudioEnd:8100,audioEnd:3998))
        // Correct movie duration alone cannot conceal an early audio or picture EOF.
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                     expectedAudioEnd:8100,audioEnd:3998))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8020,
                                                     expectedAudioEnd:8100,audioEnd:8100))
        XCTAssertTrue(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                    expectedAudioEnd:8100,audioEnd:8100))
    }

    func testAuthoredTrailingSilenceAndAACRoundingRemainValid() {
        XCTAssertTrue(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                    expectedAudioEnd:4000,audioEnd:3990))
        XCTAssertTrue(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8090,
                                                    expectedAudioEnd:8100,audioEnd:8074))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8090,
                                                     expectedAudioEnd:8100,audioEnd:8073))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                     expectedAudioEnd:4000,audioEnd:nil))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                     expectedAudioEnd:nil,audioEnd:1))
    }
}
