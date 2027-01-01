// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundRegionTests: XCTestCase {
    private func render(_ region: SoundRegion, samples: [Float], channels: Int = 1,
                        chunk: Int = 16_384, start: Int64 = 0) throws -> [Float] {
        var result: [Float] = []
        try samples.withUnsafeBufferPointer { pcm in
            for index in stride(from: 0, to: pcm.count, by: channels * chunk) {
                let end = min(index + channels * chunk, pcm.count)
                let piece = UnsafeBufferPointer(rebasing: pcm[index..<end])
                try region.process(piece, sourceStart: start + Int64(index / channels), channels: channels) { block in
                    XCTAssertFalse(block.isEmpty)
                    XCTAssertTrue(block.count.isMultiple(of: channels))
                    result.append(contentsOf: block)
                }
            }
        }
        return result
    }

    func testNativeSampleBoundariesAndDecimalTies() throws {
        for (text, frame) in [("0", 0), (" 01,25 ", 10_000), ("0.0000624", 0), ("0,0000625", 1),
                              ("0.0001875", 2), ("1.9999999", 16_000), ("604800.0000000", 4_838_400_000)] {
            XCTAssertEqual(try SoundRegion.frame(seconds: text, rate: 8_000), Int64(frame), text)
        }
        XCTAssertEqual(SoundRegion.seconds(1, rate: 192_000), "0.0000052")
        XCTAssertEqual(SoundRegion.seconds(8_000, rate: 8_000), "1")
        XCTAssertEqual(SoundRegion.seconds(24_000, rate: 48_000), "0.5")
        XCTAssertEqual(SoundRegion.seconds(0, rate: 44_100), "0")
        XCTAssertEqual(try SoundRegion.frame(seconds: "604800", rate: 192_000), 116_121_600_000)
    }

    func testFrameRoundTripIncludesLastSampleOfSevenDays() throws {
        for rate in [8_000, 11_025, 16_000, 22_050, 44_100, 48_000, 88_200, 96_000, 192_000] {
            let maxFrames = Int64(rate) * 7 * 86_400
            for offset in stride(from: Int64(0), through: Int64(rate), by: 337) {
                for frame in [offset, maxFrames - offset] {
                    let text = SoundRegion.seconds(frame, rate: rate)
                    XCTAssertEqual(try SoundRegion.frame(seconds: text, rate: rate), frame, "\(rate) Hz, \(text)")
                }
            }
        }
    }

    func testRejectsOversizeAmbiguousAndOutOfDomainSeconds() {
        for text in ["", " ", ",5", ".5", "1.", "0,,3", "+2", "−1", "-0", "1,2.3", "1 000",
                     "00:02", "1e9", "NaN", "inf", "１２", "1\n0", "0x8", "1.00000000",
                     "604800.0000001", "604801", "9223372036854775807", "9223372036854775808",
                     String(repeating: " ", count: 100_000) + "0"] {
            XCTAssertThrowsError(try SoundRegion.frame(seconds: text, rate: 44_100), text)
        }
        for rate in [Int.min, -1, 0, 7_999, 192_001, Int.max] {
            XCTAssertThrowsError(try SoundRegion.frame(seconds: "0", rate: rate))
            XCTAssertEqual(SoundRegion.seconds(0, rate: rate), "")
        }
        for frame: Int64 in [.min, -1, 4_838_400_001, .max] {
            XCTAssertEqual(SoundRegion.seconds(frame, rate: 8_000), "")
        }
    }

    func testRejectsInvalidSpansEmptyOutputAndOverlappingFades() throws {
        for frames: Int64 in [.min, -1, 0, 116_121_600_001, .max] {
            XCTAssertThrowsError(try SoundRegion(frames: frames, selection: 0..<1, mode: .keep))
        }
        let spans: [Range<Int64>] = [-1..<1, 0..<0, 4..<4, 1..<5, Int64.min..<Int64.max]
        for mode in SoundRegion.Mode.allCases {
            for span in spans {
                XCTAssertThrowsError(try SoundRegion(frames: 4, selection: span, mode: mode))
            }
            for bad: Int64 in [-1, 5, .max] {
                XCTAssertThrowsError(try SoundRegion(frames: 4, selection: 1..<3, mode: mode, fadeIn: bad))
                XCTAssertThrowsError(try SoundRegion(frames: 4, selection: 1..<3, mode: mode, fadeOut: bad))
            }
        }
        XCTAssertThrowsError(try SoundRegion(frames: 4, selection: 0..<4, mode: .cut))
        XCTAssertThrowsError(try SoundRegion(frames: 4, selection: 1..<3, mode: .cut, fadeIn: 1, fadeOut: 2))
        XCTAssertThrowsError(try SoundRegion(frames: 4, selection: 1..<3, mode: .keep, fadeIn: 2, fadeOut: 1))
        XCTAssertEqual(try SoundRegion(frames: 4, selection: 0..<4, mode: .mute, fadeIn: 2, fadeOut: 2).outputFrames, 4)
    }

    func testInterleavedStereoMatchesAcrossChunkBoundaries() throws {
        let input: [Float] = [1, -1, 2, -2, 3, -3, 4, -4, 5, -5, 6, -6]
        let expected: [(SoundRegion.Mode, [Float])] = [
            (.keep, [2, -2, 3, -3, 4, -4]),
            (.cut, [1, -1, 5, -5, 6, -6]),
            (.mute, [1, -1, 0, 0, 0, 0, 0, 0, 5, -5, 6, -6])
        ]
        for (mode, wanted) in expected {
            let edit = try SoundRegion(frames: 6, selection: 1..<4, mode: mode)
            XCTAssertEqual(edit.outputFrames, Int64(wanted.count / 2))
            for length in 1...6 {
                XCTAssertEqual(try render(edit, samples: input, channels: 2, chunk: length), wanted)
            }
        }
    }

    func testEverySmallHalfOpenSelectionAgainstIndependentReference() throws {
        let input: [Float] = [1, 2, 3, 4, 5, 6, 7]
        for start in input.indices {
            for end in (start + 1)...input.count {
                let selected = start..<end
                for mode in SoundRegion.Mode.allCases {
                    if mode == .cut && selected == input.indices { continue }
                    let region = try SoundRegion(frames: Int64(input.count),
                                                selection: Int64(start)..<Int64(end), mode: mode)
                    var expected: [Float] = []
                    for (index, value) in input.enumerated() {
                        switch mode {
                        case .keep: if selected.contains(index) { expected.append(value) }
                        case .cut: if !selected.contains(index) { expected.append(value) }
                        case .mute: expected.append(selected.contains(index) ? 0 : value)
                        }
                    }
                    XCTAssertEqual(region.outputFrames, Int64(expected.count))
                    for length in 1...input.count {
                        XCTAssertEqual(try render(region, samples: input, chunk: length), expected)
                    }
                }
            }
        }
    }

    func testLinearFadesStayOnOutputClockAcrossCutAndTrim() throws {
        let cut = try SoundRegion(frames: 10, selection: 2..<5, mode: .cut, fadeIn: 4, fadeOut: 3)
        let trim = try SoundRegion(frames: 10, selection: 1..<8, mode: .keep, fadeIn: 4, fadeOut: 3)
        let mute = try SoundRegion(frames: 10, selection: 2..<5, mode: .mute, fadeIn: 4, fadeOut: 3)
        let input = [Float](repeating: 3, count: 10)
        for length in 1...10 {
            for edit in [cut, trim] {
                XCTAssertEqual(try render(edit, samples: input, chunk: length), [0, 1, 2, 3, 3, 1.5, 0])
            }
            XCTAssertEqual(try render(mute, samples: input, chunk: length), [0, 1, 0, 0, 0, 3, 3, 3, 1.5, 0])
        }
        let pair = try SoundRegion(frames: 3, selection: 0..<3, mode: .keep, fadeIn: 1, fadeOut: 1)
        XCTAssertEqual(try render(pair, samples: [1, -1, 2, -2, 3, -3], channels: 2), [0, 0, 2, -2, 0, 0])
    }

    func testLastFrameOfMaximumLengthWithoutAllocatingTheTrack() throws {
        let n: Int64 = 116_121_600_000
        let single = try SoundRegion(frames: n, selection: (n - 1)..<n, mode: .keep)
        XCTAssertEqual(try render(single, samples: [0.1, 0.2], start: n - 2), [0.2])
        let nearEnd = try SoundRegion(frames: n, selection: 0..<(n - 3), mode: .cut, fadeOut: 3)
        XCTAssertEqual(try render(nearEnd, samples: [1, 1, 1, 1], start: n - 4), [1, 0.5, 0])
        let exact = try SoundRegion(frames: n, selection: 0..<n, mode: .keep)
        let maximum = [Float](repeating: 0.25, count: 16_384 * 2)
        XCTAssertEqual(try render(exact, samples: maximum, channels: 2, start: n - 16_384), maximum)
    }

    func testNonfiniteAndInvalidChunksCannotEmitPartialAudio() throws {
        let edit = try SoundRegion(frames: 16_385, selection: 1..<4, mode: .cut)
        let invalid: [([Float], Int64, Int)] = [
            ([], 0, 1), ([0], -1, 1), ([0], .max, 1), ([0], 16_385, 1),
            ([1, 2], 16_384, 1), ([1], 0, 0), ([1], 0, -1), ([1], 0, 3),
            ([1, 2, 3], 0, 2), ([0, .nan, 2, 3, 4], 0, 1), ([0, 1, 2, 3, -.infinity], 0, 1),
            ([Float](repeating: 0, count: 16_385), 0, 1)
        ]
        var calls = 0
        for (chunk, start, channels) in invalid {
            XCTAssertThrowsError(try chunk.withUnsafeBufferPointer { input in
                try edit.process(input, sourceStart: start, channels: channels) { _ in calls += 1 }
            })
        }
        XCTAssertEqual(calls, 0)
    }

    func testEmitErrorEscapesWithoutRetry() throws {
        enum SinkFailure: Error { case diskFull }
        let edit = try SoundRegion(frames: 4, selection: 1..<2, mode: .cut)
        let chunk: [Float] = [1, 2, 3, 4]
        var calls = 0
        XCTAssertThrowsError(try chunk.withUnsafeBufferPointer { input in
            try edit.process(input, sourceStart: 0, channels: 1) { _ in
                calls += 1
                throw SinkFailure.diskFull
            }
        }) { XCTAssertTrue($0 is SinkFailure) }
        XCTAssertEqual(calls, 1)
    }

    func testCancellationBeforeProcessingPublishesNothing() async throws {
        let edit = try SoundRegion(frames: 1, selection: 0..<1, mode: .keep)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            let samples: [Float] = [0]
            XCTAssertThrowsError(try samples.withUnsafeBufferPointer { pcm in
                try edit.process(pcm, sourceStart: 0, channels: 1) { _ in XCTFail("unexpected output") }
            }) { XCTAssertTrue($0 is CancellationError) }
        }
        try await task.value
    }
}
