// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class EvidenceTapeTests: XCTestCase {
    private func roundTrip(_ tape: EvidenceTape) throws -> EvidenceTape {
        try JSONDecoder().decode(EvidenceTape.self, from: JSONEncoder().encode(tape))
    }

    func testProfilesAreDistinctStableCodableSelections() throws {
        for profile in [EditingProfile.highlights, .motionPicks, .removeSilence] {
            let data = try JSONEncoder().encode(profile)
            XCTAssertEqual(try JSONDecoder().decode(EditingProfile.self, from: data), profile)
        }
        XCTAssertEqual(EditingProfile.highlights.rawValue, "highlights")
        XCTAssertEqual(EditingProfile.removeSilence.rawValue, "removeSilence")
        XCTAssertThrowsError(try JSONDecoder().decode(EditingProfile.self, from: Data(#""unknown""#.utf8)))
    }

    func testRankerIsIdenticalAfterSerializationAndPreservesOriginalOrder() throws {
        let floor = (0..<80).map {
            HighlightSample(time: Double($0) * 0.5, audioRMS: 0.10, sceneActivity: 0.12)
        }
        // Deliberately unsorted with duplicate timestamps and unavailable channels.
        let samples = [
            HighlightSample(time: 30, audioRMS: 1, sceneActivity: 1),
            HighlightSample(time: 11, audioRMS: 1, sceneActivity: 1, textEvidence: 1),
            HighlightSample(time: 10.5, sceneActivity: 0.9),
            HighlightSample(time: 10, audioRMS: 0.9),
            HighlightSample(time: 10)
        ] + Array(floor.reversed())
        let tape = try XCTUnwrap(EvidenceTape(duration: 40, samples: samples))
        let copy = try roundTrip(tape)
        XCTAssertEqual(copy, tape)
        XCTAssertEqual(copy.samples, samples)

        let original = HighlightRanker.suggestions(from: samples, duration: 40)
        XCTAssertEqual(original.count, 2)
        XCTAssertEqual(HighlightRanker.suggestions(from: copy.samples, duration: copy.duration), original)
    }

    func testRoundTripUsesDoublePrecisionAndDistinctUnknownVsZero() throws {
        let duration = 20.25.nextUp
        let samples = [
            HighlightSample(time: 13.123456789012345, audioRMS: 0, sceneActivity: nil, textEvidence: 1.0.nextDown),
            HighlightSample(time: 0.01.nextUp, audioRMS: 0.1.nextUp, sceneActivity: 0.7.nextDown, textEvidence: nil),
            HighlightSample(time: Double.leastNonzeroMagnitude, audioRMS: Double.leastNonzeroMagnitude),
            HighlightSample(time: 0, audioRMS: nil, sceneActivity: 0, textEvidence: 0),
            HighlightSample(time: 0)
        ]
        let restored = try roundTrip(XCTUnwrap(EvidenceTape(duration: duration, samples: samples)))
        XCTAssertEqual(restored.duration.bitPattern, duration.bitPattern)
        XCTAssertEqual(restored.samples, samples)
        for (lhs, rhs) in zip(restored.samples, samples) {
            XCTAssertEqual(lhs.time.bitPattern, rhs.time.bitPattern)
            XCTAssertEqual(lhs.audioRMS?.bitPattern, rhs.audioRMS?.bitPattern)
            XCTAssertEqual(lhs.sceneActivity?.bitPattern, rhs.sceneActivity?.bitPattern)
            XCTAssertEqual(lhs.textEvidence?.bitPattern, rhs.textEvidence?.bitPattern)
        }
        XCTAssertNil(restored.samples[0].sceneActivity)
        XCTAssertEqual(restored.samples[0].audioRMS, 0)
        XCTAssertNil(restored.samples[3].audioRMS)
        XCTAssertEqual(restored.samples[3].sceneActivity, 0)
        XCTAssertNil(restored.samples[4].textEvidence)
    }

    func testRejectsInvalidDurationsAndEveryInvalidChannelWithoutDroppingRows() {
        for duration in [Double.nan, .infinity, -.infinity, -1, 0, 900.0.nextUp] {
            XCTAssertNil(EvidenceTape(duration: duration, samples: []))
        }
        let valid = HighlightSample(time: 0.5, audioRMS: 0.4)
        for time in [Double.nan, .infinity, -.infinity, -1, 20, 20.0.nextUp] {
            XCTAssertNil(EvidenceTape(duration: 20, samples: [valid, .init(time: time)]))
        }
        for value in [Double.nan, .infinity, -.infinity, -0.01, 1.0.nextUp] {
            for invalid in [HighlightSample(time: 1, audioRMS: value),
                            HighlightSample(time: 1, sceneActivity: value),
                            HighlightSample(time: 1, textEvidence: value)] {
                XCTAssertNil(EvidenceTape(duration: 20, samples: [valid, invalid]))
            }
        }
        XCTAssertNotNil(EvidenceTape(duration: 20, samples: [.init(time: 0)]))
        XCTAssertNotNil(EvidenceTape(duration: 20, samples: [.init(time: 20.0.nextDown)]))
    }

    func testEmptyAndExactSampleLimitRemainValidButOversizeRejected() throws {
        let empty = try XCTUnwrap(EvidenceTape(duration: 1, samples: []))
        XCTAssertEqual(try roundTrip(empty), empty)
        let samples = (0..<EvidenceTape.maximumSamples).map {
            HighlightSample(time: Double($0) * 0.125, audioRMS: nil, sceneActivity: 0)
        }
        let tape = try XCTUnwrap(EvidenceTape(duration: EvidenceTape.maximumDuration, samples: samples))
        XCTAssertEqual(try roundTrip(tape), tape)
        XCTAssertNil(EvidenceTape(duration: 900, samples: samples + [.init(time: 0)]))

        // Construct oversize through raw JSON: the typed initializer cannot make it.
        let encoded = try JSONEncoder().encode(tape)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var rows = try XCTUnwrap(raw["samples"] as? [[String: Any]])
        rows.append(["time": 0])
        raw["samples"] = rows
        let corrupt = try JSONSerialization.data(withJSONObject: raw)
        XCTAssertThrowsError(try JSONDecoder().decode(EvidenceTape.self, from: corrupt))
    }

    func testDecoderRefusesInvalidVersionDurationAndRowsRatherThanRepairing() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Inf", negativeInfinity: "-Inf", nan: "NaN")
        for version in [0, 2, Int.max] {
            let json = #"{"version":\#(version),"duration":5,"samples":[]}"#
            XCTAssertThrowsError(try decoder.decode(EvidenceTape.self, from: Data(json.utf8)))
        }
        for duration in ["0", "-1", "900.001", #""+Inf""#, #""NaN""#] {
            let json = #"{"version":1,"duration":\#(duration),"samples":[]}"#
            XCTAssertThrowsError(try decoder.decode(EvidenceTape.self, from: Data(json.utf8)))
        }
        let rows = [
            #"{"time":-1}"#, #"{"time":5}"#, #"{"time":"NaN"}"#,
            #"{"time":0,"audioRMS":2}"#, #"{"time":0,"sceneActivity":-0.1}"#,
            #"{"time":0,"textEvidence":"+Inf"}"#,
            #"{"time":0,"audioRMS":"NaN"}"#, #"{"audioRMS":0.2}"#,
            #"{"time":0,"audioRMS":true}"#
        ]
        for row in rows {
            let json = #"{"version":1,"duration":5,"samples":[{"time":1},\#(row)]}"#
            XCTAssertThrowsError(try decoder.decode(EvidenceTape.self, from: Data(json.utf8)), row)
        }
        let null = #"{"version":1,"duration":5,"samples":[{"time":0,"audioRMS":null,"sceneActivity":0}]}"#
        let tape = try decoder.decode(EvidenceTape.self, from: Data(null.utf8))
        XCTAssertNil(tape.samples[0].audioRMS)
        XCTAssertEqual(tape.samples[0].sceneActivity, 0)
        XCTAssertNil(tape.samples[0].textEvidence)
    }
}
