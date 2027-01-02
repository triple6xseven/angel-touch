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

    func testObservedTwoSecondVideoTailRequiresBoundedAlternateEncoder() throws {
        var required = try ExportTrackCoverage(expectedTicks: 1_200)
        try required.record(start: 0, end: required.end)
        var candidate = try ExportTrackCoverage(expectedTicks: 1_200)
        let observedEnd = 41 * ExportTrackCoverage.frameTolerance
        try candidate.record(start: 0, end: observedEnd)
        XCTAssertEqual(try candidate.firstMissing(in: required, tolerance: ExportTrackCoverage.frameTolerance),
                       observedEnd..<required.end)
        XCTAssertTrue(ExportTrackCoverage.permitsVideoRetry(durationTicks: 1_200, withinUHD: true,
                                                            nativeCandidate: true, videoGap: true))
        XCTAssertFalse(ExportTrackCoverage.permitsVideoRetry(durationTicks: 1_200, withinUHD: true,
                                                             nativeCandidate: false, videoGap: true))
        XCTAssertFalse(ExportTrackCoverage.permitsVideoRetry(durationTicks: 1_200, withinUHD: true,
                                                             nativeCandidate: true, videoGap: false))
        XCTAssertFalse(ExportTrackCoverage.permitsVideoRetry(durationTicks: 36_001, withinUHD: true,
                                                             nativeCandidate: true, videoGap: true))
        XCTAssertFalse(ExportTrackCoverage.permitsVideoRetry(durationTicks: 1_200, withinUHD: false,
                                                             nativeCandidate: true, videoGap: true))
        XCTAssertFalse(ExportTrackCoverage.permitsVideoRetry(durationTicks: 0, withinUHD: true,
                                                             nativeCandidate: true, videoGap: true))
    }

    func testQueuedDecodeRetryAdmissionIsExactAndBounded() {
        func allowed(_ domain:String="AVFoundationErrorDomain",_ code:Int = -11821,
                     _ ticks:Int64=1200,_ withinUHD:Bool=true,_ queued:Bool=true)->Bool {
            ExportTrackCoverage.permitsQueuedDecodeRetry(domain:domain,code:code,durationTicks:ticks,withinUHD:withinUHD,queued:queued)
        }
        XCTAssertTrue(allowed());XCTAssertTrue(allowed("AVFoundationErrorDomain",-11821,36_000))
        XCTAssertFalse(allowed("AVFoundationErrorDomain",-11800));XCTAssertFalse(allowed("Other",-11821))
        XCTAssertFalse(allowed("AVFoundationErrorDomain",-11821,0));XCTAssertFalse(allowed("AVFoundationErrorDomain",-11821,36_001))
        XCTAssertFalse(allowed("AVFoundationErrorDomain",-11821,1200,false));XCTAssertFalse(allowed("AVFoundationErrorDomain",-11821,1200,true,false))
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

    func testZeroSampleControlEventsRequireIndependentDecodedProof() throws {
        var admission = ExportTrackCoverage.PacketAdmission()
        XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:.zero,
                                          zeroDuration:true,video:true,payload:false,droppedFrame:false), .videoControlCandidate)
        XCTAssertTrue(admission.requiresDecodedProof)
        XCTAssertEqual(admission.classify(samples:1,bytes:16,ready:true,clock:.zero,
                                          zeroDuration:false,video:true,payload:true,droppedFrame:false), .media)
        // Build 272 reported pts=0/0. It may occur after media, not simply as a preamble.
        XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:.invalidZeroStorage,
                                          zeroDuration:true,video:true,payload:false,droppedFrame:false), .videoControlCandidate)
        for _ in 0..<2 {
            XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:.zero,
                                              zeroDuration:true,video:true,payload:false,droppedFrame:false), .videoControlCandidate)
        }
        XCTAssertEqual(admission.controlCount,4)
        XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:.zero,
                                          zeroDuration:true,video:true,payload:false,droppedFrame:false), .invalid)
        for (samples,bytes,ready,clock,duration,video,payload,dropped) in
            [(1,0,true,ExportTrackCoverage.PacketAdmission.Clock.zero,true,true,false,false),
             (0,1,true,.zero,true,true,true,false),(0,0,false,.zero,true,true,false,false),
             (0,0,true,.other,true,true,false,false),(0,0,true,.zero,false,true,false,false),
             (0,0,true,.other,true,false,false,false),(0,0,true,.zero,true,true,true,false),
             (0,0,true,.zero,true,true,false,true)] {
            var counterexample = ExportTrackCoverage.PacketAdmission()
            XCTAssertEqual(counterexample.classify(samples:samples,bytes:bytes,ready:ready,clock:clock,
                                                    zeroDuration:duration,video:video,payload:payload,droppedFrame:dropped), .invalid)
            XCTAssertFalse(counterexample.requiresDecodedProof)
        }
        let required = try proof([0..<second])
        let empty = try proof()
        XCTAssertEqual(try empty.firstMissing(in:required,tolerance:ExportTrackCoverage.frameTolerance),0..<second)
        let shortDecoded = try proof([0..<second/2])
        XCTAssertNotNil(try shortDecoded.firstMissing(in:required,tolerance:ExportTrackCoverage.frameTolerance))
    }

    func testTimedVideoControlEventsDoNotContributeCoverage() throws {
        typealias Admission = ExportTrackCoverage.PacketAdmission
        func clock(_ value: Int64, _ scale: Int32 = 600, epoch: Int64 = 0,
                   valid: Bool = true, numeric: Bool = true) -> Admission.Clock {
            Admission.clock(value: value, scale: scale, epoch: epoch,
                            valid: valid, numeric: numeric, expectedTicks: 1_800)
        }
        // Build 274 emitted a zero-payload, zero-duration video event at 3s.
        for stamp in [clock(1_800), clock(900), clock(3, 1)] {
            var admission = Admission()
            XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:stamp,
                                              zeroDuration:true,video:true,payload:false,droppedFrame:false), .videoControlCandidate)
            XCTAssertTrue(admission.requiresDecodedProof)
        }
        for stamp in [clock(-1), clock(1_801), clock(3_000_001, 1_000_000),
                      clock(.max, 1), clock(900, epoch:1), clock(900, numeric:false),
                      clock(900, 0), clock(900, valid:false)] {
            var admission = Admission()
            XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:stamp,
                                              zeroDuration:true,video:true,payload:false,droppedFrame:false), .invalid)
        }
        let required = try proof([0..<3 * second])
        let missing = try proof([0..<2 * second])
        XCTAssertEqual(try missing.firstMissing(in:required,tolerance:ExportTrackCoverage.frameTolerance),
                       2 * second..<3 * second)
    }

    func testUntimedAudioControlRequiresRealDecodedPCM() throws {
        var admission = ExportTrackCoverage.PacketAdmission()
        for _ in 0..<4 {
            XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:.invalidZeroStorage,
                                              zeroDuration:true,video:false,payload:false,droppedFrame:false),.audioControlCandidate)
        }
        XCTAssertTrue(admission.requiresDecodedProof)
        XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:.invalidZeroStorage,
                                          zeroDuration:true,video:false,payload:false,droppedFrame:false),.invalid)
        for (samples,bytes,ready,clock,duration,payload,dropped) in
            [(0,0,true,ExportTrackCoverage.PacketAdmission.Clock.other,true,false,false),
             (0,0,true,.presentationBoundary,false,false,false),(0,0,true,.invalidZeroStorage,false,false,false),
             (0,1,true,.invalidZeroStorage,true,true,false),(1,0,true,.invalidZeroStorage,true,false,false),
             (0,0,false,.invalidZeroStorage,true,false,false),(0,0,true,.invalidZeroStorage,true,true,false),
             (0,0,true,.invalidZeroStorage,true,false,true)] {
            var control = ExportTrackCoverage.PacketAdmission()
            XCTAssertEqual(control.classify(samples:samples,bytes:bytes,ready:ready,clock:clock,
                                            zeroDuration:duration,video:false,payload:payload,droppedFrame:dropped),.invalid)
            XCTAssertFalse(control.requiresDecodedProof)
        }
        XCTAssertEqual(try ExportTrackCoverage.pcmFrameCount(frames:1024,channels:2,bytesPerFrame:4,sampleBytes:4096,blockBytes:4096),1024)
        XCTAssertThrowsError(try ExportTrackCoverage.pcmFrameCount(frames:1024,channels:2,bytesPerFrame:4,sampleBytes:4096,blockBytes:4092))
        XCTAssertThrowsError(try ExportTrackCoverage.pcmFrameCount(frames:1024,channels:2,bytesPerFrame:4,sampleBytes:4092,blockBytes:4096))
        XCTAssertThrowsError(try ExportTrackCoverage.pcmFrameCount(frames:.max,channels:2,bytesPerFrame:4,sampleBytes:0,blockBytes:0))
        XCTAssertThrowsError(try ExportTrackCoverage.pcmFrameCount(frames:0,channels:2,bytesPerFrame:4,sampleBytes:0,blockBytes:0))
        let required = try proof([0..<second])
        let decoded = try proof([0..<second/2])
        let budget = try ExportTrackCoverage.packetTolerance(sampleRate:48_000,framesPerPacket:1024)
        XCTAssertNotNil(try decoded.firstMissing(in:required,tolerance:budget))
        XCTAssertNotNil(try proof().firstMissing(in:required,tolerance:budget))
    }

    func testTimedAudioControlRequiresCompleteIndependentCoverage() throws {
        typealias Admission = ExportTrackCoverage.PacketAdmission
        func clock(_ value: Int64, _ scale: Int32 = 600, epoch: Int64 = 0,
                   valid: Bool = true, numeric: Bool = true) -> Admission.Clock {
            Admission.clock(value: value, scale: scale, epoch: epoch,
                            valid: valid, numeric: numeric, expectedTicks: 1_200)
        }
        // Build 278: no payload or samples, ready, PTS 1200/600,
        // zero duration. It cannot itself extend the last audible interval.
        for stamp in [clock(1_200), clock(2, 1), clock(0), clock(600)] {
            var admission = Admission()
            XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:stamp,
                                              zeroDuration:true,video:false,payload:false,droppedFrame:false), .audioControlCandidate)
            XCTAssertTrue(admission.requiresDecodedProof)
        }
        for stamp in [clock(-1), clock(1_201), clock(2_000_001, 1_000_000),
                      clock(.max,1), clock(600,epoch:1), clock(600,numeric:false),
                      clock(600,0), clock(600,valid:false)] {
            var admission = Admission()
            XCTAssertEqual(admission.classify(samples:0,bytes:0,ready:true,clock:stamp,
                                              zeroDuration:true,video:false,payload:false,droppedFrame:false), .invalid)
            XCTAssertFalse(admission.requiresDecodedProof)
        }
        let required = try proof([0..<2 * second])
        let packetBudget = try ExportTrackCoverage.packetTolerance(sampleRate:48_000,framesPerPacket:1024)
        let compressed = try proof([0..<2 * second])
        XCTAssertNil(try compressed.firstMissing(in:required,tolerance:packetBudget))
        let missingPCM = try proof([0..<second])
        XCTAssertEqual(try missingPCM.firstMissing(in:required,tolerance:packetBudget),
                       second..<2 * second)
        XCTAssertNotNil(try proof().firstMissing(in:required,tolerance:packetBudget))
    }

    func testDecodedPictureWitnessUsesUniquePacketNotAdjacentFrame() throws {
        let frame = ExportTrackCoverage.frameTolerance
        var packets = ExportTrackCoverage.DecodedFrameWitness()
        try packets.register(start: 0, end: frame)
        try packets.register(start: frame, end: 2 * frame)
        try packets.register(start: 2 * frame, end: 3 * frame)
        try packets.register(start: 3 * frame, end: 4 * frame)
        XCTAssertThrowsError(try packets.register(start: frame, end: 5 * frame))
        XCTAssertThrowsError(try packets.claim(start: frame + 1, decodedEnd: nil))
        XCTAssertThrowsError(try packets.claim(start: frame, decodedEnd: frame))
        var decoded = try proof()
        for span in [try packets.claim(start: 3 * frame, decodedEnd: 8 * frame),
                     try packets.claim(start: 0, decodedEnd: nil)] {
            try decoded.record(start: span.lowerBound, end: span.upperBound)
        }
        XCTAssertThrowsError(try packets.claim(start: 0, decodedEnd: nil))
        XCTAssertEqual(try decoded.firstMissing(in: proof([0..<4 * frame]), tolerance: frame),
                       frame..<3 * frame)
        let short = try packets.claim(start: frame, decodedEnd: frame + 1)
        XCTAssertEqual(short, frame..<(frame + 1))
        try decoded.record(start: short.lowerBound, end: short.upperBound)
        let remaining = try packets.claim(start: 2 * frame, decodedEnd: nil)
        try decoded.record(start: remaining.lowerBound, end: remaining.upperBound)
        XCTAssertNotNil(try decoded.firstMissing(in: proof([0..<4 * frame]), tolerance: 0))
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
