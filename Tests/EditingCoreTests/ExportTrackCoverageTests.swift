// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class ExportTrackCoverageTests: XCTestCase {
    private let second = Int64(ExportTrackCoverage.timescale)

    private func proof(_ intervals: [Range<Int64>] = []) throws -> ExportTrackCoverage {
        var result = try ExportTrackCoverage(expectedTicks: 600 * 10)
        for span in intervals {
            try result.record(start: span.lowerBound, end: span.upperBound)
        }
        return result
    }

    func testDelayedShortAudioAndOverlappingMutedLanes() throws {
        // Coverage follows edit mappings even for a lane with gain zero. Sound
        // is only required over 2...5 and 7...8 of the ten-second movie.
        let required = try proof([2 * second..<4 * second, 3 * second..<5 * second, 7 * second..<8 * second])
        XCTAssertEqual(required.spans, [2 * second..<5 * second, 7 * second..<8 * second])
        let sparse = try proof([7 * second..<8 * second, 2 * second..<5 * second])
        let padded = try proof([0..<10 * second])
        XCTAssertNil(try sparse.firstMissing(in: required, tolerance: 0))
        XCTAssertNil(try padded.firstMissing(in: required, tolerance: 0))
        XCTAssertNil(try proof().firstMissing(in: proof(), tolerance: 0))
        XCTAssertEqual(try proof().firstMissing(in: required, tolerance: 0), 2 * second..<5 * second)
    }

    func testFullDurationMovieWithTruncatedAudioIsIncomplete() throws {
        let required = try proof([0..<10 * second])
        let sound = try proof([0..<4 * second])
        let packet = try ExportTrackCoverage.packetTolerance(sampleRate: 48_000, framesPerPacket: 1024)
        XCTAssertEqual(try sound.firstMissing(in: required, tolerance: packet), 4 * second..<10 * second)
        let hole = try proof([0..<4 * second, 6 * second..<10 * second])
        XCTAssertEqual(try hole.firstMissing(in: required, tolerance: packet), 4 * second..<6 * second)
        let delayed = try proof([second..<10 * second])
        XCTAssertEqual(try delayed.firstMissing(in: required, tolerance: packet), 0..<second)
    }

    func testPacketBudgetIsIndependentOfBufferSizeAndSharedAcrossGaps() throws {
        let required = try proof([0..<second])
        let packet = try ExportTrackCoverage.packetTolerance(sampleRate: 44_100, framesPerPacket: 8192)
        XCTAssertEqual(packet, second / 44_100 * 1024)
        XCTAssertEqual(try ExportTrackCoverage.packetTolerance(sampleRate: 48_000, framesPerPacket: 0),
                       second / 48_000 * 1024)
        XCTAssertEqual(try ExportTrackCoverage.packetTolerance(sampleRate: 48_000, framesPerPacket: 960),
                       second / 48_000 * 960)
        let exact = try proof([0..<(second - packet)])
        let over = try proof([0..<(second - packet - 1)])
        XCTAssertNil(try exact.firstMissing(in: required, tolerance: packet))
        XCTAssertNotNil(try over.firstMissing(in: required, tolerance: packet))
        let twoEdges = try proof([1..<(second - packet)])
        XCTAssertNotNil(try twoEdges.firstMissing(in: required, tolerance: packet))
        let tiny = try proof([0..<second, 2 * second..<(2 * second + 1)])
        let missingRun = try proof([0..<second])
        XCTAssertNotNil(try missingRun.firstMissing(in: tiny, tolerance: packet))
    }

    func testDecodeOrderIsIrrelevantAndOneFrameIsTheVideoLimit() throws {
        let frame = ExportTrackCoverage.frameTolerance
        let required = try proof([0..<second])
        var reordered = try proof([3 * frame..<second, 0..<frame, 2 * frame..<3 * frame])
        XCTAssertNil(try reordered.firstMissing(in: required, tolerance: frame))
        XCTAssertEqual(try reordered.firstMissing(in: required, tolerance: 0), frame..<2 * frame)
        try reordered.record(start: frame, end: 2 * frame)
        XCTAssertEqual(reordered.spans, [0..<second])
        let short = try proof([0..<(second - frame - 1)])
        XCTAssertNotNil(try short.firstMissing(in: required, tolerance: frame))
    }

    func testPrimingPaddingAndLongContiguousStreams() throws {
        var stream = try proof()
        let stride = second / 48_000
        for index in 0..<100_000 {
            let start = Int64(index) * stride
            try stream.record(start: start, end: start + stride)
        }
        XCTAssertEqual(stream.spans, [0..<(100_000 * stride)])
        try stream.record(start: .min, end: 0)
        try stream.record(start: stream.end, end: .max)
        XCTAssertEqual(stream.spans.count, 1)
        try stream.record(start: .min, end: .max)
        XCTAssertEqual(stream.spans, [0..<10 * second])
    }

    func testLeadingZeroTimeVideoPreambleCannotContributeCoverage() throws {
        var admission = ExportTrackCoverage.PacketAdmission()
        XCTAssertEqual(admission.classify(samples: 0, bytes: 0, ready: true, atZero: true,
                                          zeroDuration: true, video: true), .leadingZeroTimePreamble)
        XCTAssertEqual(admission.classify(samples: 0, bytes: 0, ready: true, atZero: true,
                                          zeroDuration: true, video: true), .invalid)
        var valid = ExportTrackCoverage.PacketAdmission()
        XCTAssertEqual(valid.classify(samples: 1, bytes: 16, ready: true, atZero: true,
                                      zeroDuration: false, video: true), .media)
        XCTAssertEqual(valid.classify(samples: 0, bytes: 0, ready: true, atZero: true,
                                      zeroDuration: true, video: true), .invalid)
        for (samples, bytes, ready, zero, duration, video) in
            [(1,0,true,true,true,true),(0,1,true,true,true,true),
             (0,0,false,true,true,true),(0,0,true,false,true,true),
             (0,0,true,true,false,true),(0,0,true,true,true,false)] {
            var counterexample = ExportTrackCoverage.PacketAdmission()
            XCTAssertEqual(counterexample.classify(samples: samples, bytes: bytes, ready: ready,
                                                   atZero: zero, zeroDuration: duration, video: video), .invalid)
        }
        let required = try proof([0..<second])
        let empty = try proof()
        XCTAssertEqual(try empty.firstMissing(in: required, tolerance: ExportTrackCoverage.frameTolerance), 0..<second)
    }

    func testInvalidTimelineAndClockInputs() throws {
        XCTAssertThrowsError(try ExportTrackCoverage(expectedTicks: 0))
        XCTAssertThrowsError(try ExportTrackCoverage(expectedTicks: .max))
        XCTAssertThrowsError(try ExportTrackCoverage.packetTolerance(sampleRate: .nan, framesPerPacket: 0))
        XCTAssertThrowsError(try ExportTrackCoverage.packetTolerance(sampleRate: 0, framesPerPacket: 1024))
        var stream = try proof()
        XCTAssertThrowsError(try stream.record(start: 4, end: 4))
        XCTAssertThrowsError(try stream.record(start: 8, end: 5))
        XCTAssertThrowsError(try stream.firstMissing(in: proof(), tolerance: -1))
        let other = try ExportTrackCoverage(expectedTicks: 600)
        XCTAssertThrowsError(try stream.firstMissing(in: other, tolerance: 0))
    }
}
