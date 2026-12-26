// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class ClipColorGradeTests: XCTestCase {
    private let legacyJSON = """
    {
      "version": 1,
      "timescale": 600,
      "canvasWidth": 1080,
      "canvasHeight": 1920,
      "assets": [{
        "id": "00000000-0000-0000-0000-000000000001",
        "filename": "capture.mov",
        "kind": "video",
        "durationTicks": 1800
      }],
      "clips": [{
        "id": "00000000-0000-0000-0000-000000000002",
        "assetID": "00000000-0000-0000-0000-000000000001",
        "sourceStartTicks": 120,
        "sourceDurationTicks": 600,
        "timelineStartTicks": 30,
        "track": 0,
        "reversed": false
      }]
    }
    """

    private func fixture() throws -> Project {
        try JSONDecoder().decode(Project.self, from: Data(legacyJSON.utf8))
    }

    private func grade(exposure: Int = 0, contrast: Int = 100,
                       saturation: Int = 100, warmth: Int = 0) throws -> ClipColorGrade {
        try XCTUnwrap(ClipColorGrade(exposureQuarterStops: exposure, contrastPercent: contrast,
                                    saturationPercent: saturation, warmthPercent: warmth))
    }

    private func assertRGB(_ actual: (r: Double, g: Double, b: Double),
                           _ expected: (Double, Double, Double),
                           file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.r, expected.0, accuracy: 1e-12, file: file, line: line)
        XCTAssertEqual(actual.g, expected.1, accuracy: 1e-12, file: file, line: line)
        XCTAssertEqual(actual.b, expected.2, accuracy: 1e-12, file: file, line: line)
    }

    func testLegacyProjectStillOpensWithoutColorGradeAndEncodesOmittingNil() throws {
        let project = try fixture()
        XCTAssertNil(project.clips[0].colorGrade)
        let encoded = try JSONEncoder().encode(project)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let clips = try XCTUnwrap(raw["clips"] as? [[String: Any]])
        XCTAssertNil(clips[0]["colorGrade"])
        XCTAssertEqual(raw["version"] as? Int, 1)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: encoded), project)
    }

    func testNeutralIsExactIdentityWithoutRoundoff() throws {
        let neutral = ClipColorGrade.neutral
        XCTAssertTrue(neutral.isNeutral)
        XCTAssertEqual(neutral, try grade())
        let m = neutral.matrix
        XCTAssertEqual([m.red.r, m.red.g, m.red.b, m.red.bias], [1, 0, 0, 0])
        XCTAssertEqual([m.green.r, m.green.g, m.green.b, m.green.bias], [0, 1, 0, 0])
        XCTAssertEqual([m.blue.r, m.blue.g, m.blue.b, m.blue.bias], [0, 0, 1, 0])
        for r in [Double(0), -0.0, .leastNonzeroMagnitude, 0.18, 0.9999999999999999, 1] {
            for g in [Double(0), 0.37, 1] {
                for b in [Double(0), 0.091, 1] {
                    let rgb = neutral.outputRGB(r: r, g: g, b: b)
                    XCTAssertEqual(rgb.r.bitPattern, r.bitPattern)
                    XCTAssertEqual(rgb.g.bitPattern, g.bitPattern)
                    XCTAssertEqual(rgb.b.bitPattern, b.bitPattern)
                }
            }
        }
        assertRGB(neutral.outputRGB(r: -0.1, g: 2, b: 0.35), (0, 1, 0.35))
    }

    func testBoundariesAndDecoderRejectMalformedControlValues() throws {
        for e in [-8, 8] {
            for c in [50, 150] {
                for s in [0, 200] {
                    for w in [-50, 50] {
                        let valid = try grade(exposure: e, contrast: c, saturation: s, warmth: w)
                        XCTAssertFalse(valid.isNeutral)
                        XCTAssertEqual(try JSONDecoder().decode(ClipColorGrade.self,
                            from: JSONEncoder().encode(valid)), valid)
                    }
                }
            }
        }
        let invalid: [(Int, Int, Int, Int)] = [(-9, 100, 100, 0), (9, 100, 100, 0),
            (0, 49, 100, 0), (0, 151, 100, 0), (0, 100, -1, 0), (0, 100, 201, 0),
            (0, 100, 100, -51), (0, 100, 100, 51), (Int.min, Int.max, Int.min, Int.max)]
        for (e, c, s, w) in invalid {
            XCTAssertNil(ClipColorGrade(exposureQuarterStops: e, contrastPercent: c,
                                       saturationPercent: s, warmthPercent: w))
            let json = """
            {"exposureQuarterStops":\(e),"contrastPercent":\(c),"saturationPercent":\(s),"warmthPercent":\(w)}
            """
            XCTAssertThrowsError(try JSONDecoder().decode(ClipColorGrade.self, from: Data(json.utf8)), json)
        }
        for json in [
            #"{"exposureQuarterStops":0,"contrastPercent":100.5,"saturationPercent":100,"warmthPercent":0}"#,
            #"{"exposureQuarterStops":0,"contrastPercent":100,"saturationPercent":100}"#,
            #"{"exposureQuarterStops":"0","contrastPercent":100,"saturationPercent":100,"warmthPercent":0}"#
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(ClipColorGrade.self, from: Data(json.utf8)))
        }
        for value in [Double.nan, .infinity, -.infinity] {
            assertRGB(ClipColorGrade.neutral.outputRGB(r: value, g: 0.5, b: 0.7), (0, 0, 0))
        }
    }

    func testKnownCombinedMatrixAndSingleFinalClamp() throws {
        // Independent coefficients for exposure x2, per-channel white balance
        // 1.2/1/0.8, saturation .5 and contrast 1.25 around .18.
        let combined = try grade(exposure: 4, contrast: 125, saturation: 50, warmth: 40)
        let m = combined.matrix
        assertRGB((m.red.r, m.red.g, m.red.b), (1.8189, 0.894, 0.0722))
        assertRGB((m.green.r, m.green.g, m.green.b), (0.3189, 2.144, 0.0722))
        assertRGB((m.blue.r, m.blue.g, m.blue.b), (0.3189, 0.894, 1.0722))
        XCTAssertEqual(m.red.bias, -0.045, accuracy: 1e-12)
        XCTAssertEqual(m.green.bias, -0.045, accuracy: 1e-12)
        XCTAssertEqual(m.blue.bias, -0.045, accuracy: 1e-12)
        // No intermediate clipping: red x2 reaches 1.6 before converting to
        // luma; pre-clamping it at 1 would incorrectly darken the gray.
        let monochrome = try grade(exposure: 4, saturation: 0)
        let luma = 1.6 * 0.2126
        assertRGB(monochrome.outputRGB(r: 0.8, g: 0, b: 0), (luma, luma, luma))
        let strong = try grade(exposure: 8, contrast: 150)
        assertRGB(strong.outputRGB(r: 1, g: 0, b: 0.05), (1, 0, 0.21))
    }

    func testExposureQuarterStopsAndWarmthAdjustLinearChannels() throws {
        for quarter in [-8, -4, -1, 0, 1, 4, 8] {
            let exposure = try grade(exposure: quarter)
            let multiplier = pow(2.0, Double(quarter) / 4)
            assertRGB(exposure.outputRGB(r: 0.1, g: 0.2, b: 0.25),
                      (0.1 * multiplier, 0.2 * multiplier, 0.25 * multiplier))
        }
        assertRGB(try grade(warmth: 50).outputRGB(r: 0.4, g: 0.4, b: 0.4), (0.5, 0.4, 0.3))
        assertRGB(try grade(warmth: -50).outputRGB(r: 0.4, g: 0.4, b: 0.4), (0.3, 0.4, 0.5))
    }

    func testSaturationUsesLinearRec709LumaAndContrastUses18PercentPivot() throws {
        let mono = try grade(saturation: 0)
        assertRGB(mono.outputRGB(r: 1, g: 0, b: 0), (0.2126, 0.2126, 0.2126))
        assertRGB(mono.outputRGB(r: 0, g: 1, b: 0), (0.7152, 0.7152, 0.7152))
        assertRGB(mono.outputRGB(r: 0, g: 0, b: 1), (0.0722, 0.0722, 0.0722))
        for s in [0, 50, 100, 150, 200] {
            let current = try grade(saturation: s)
            let originalLuma = 0.4 * 0.2126 + 0.5 * 0.7152 + 0.6 * 0.0722
            let adjusted = current.outputRGB(r: 0.4, g: 0.5, b: 0.6)
            let adjustedLuma = adjusted.r * 0.2126 + adjusted.g * 0.7152 + adjusted.b * 0.0722
            XCTAssertEqual(adjustedLuma, originalLuma, accuracy: 1e-12)
            assertRGB(current.outputRGB(r: 0.5, g: 0.5, b: 0.5), (0.5, 0.5, 0.5))
        }
        for c in [50, 100, 150] {
            let current = try grade(contrast: c)
            assertRGB(current.outputRGB(r: 0.18, g: 0.18, b: 0.18), (0.18, 0.18, 0.18))
            let scale = Double(c) / 100
            assertRGB(current.outputRGB(r: 0.1, g: 0.18, b: 0.4),
                      (0.18 + (0.1 - 0.18) * scale, 0.18, 0.18 + (0.4 - 0.18) * scale))
        }
    }

    func testMatrixMatchesIndependentSequentialStages() throws {
        // Small broad grid includes extreme control combinations, dark and
        // clipped colors; the oracle never uses the matrix coefficients.
        for e in [-8, -1, 0, 3, 8] {
            for c in [50, 100, 150] {
                for s in [0, 75, 100, 200] {
                    for w in [-50, 0, 25, 50] {
                        let g = try grade(exposure: e, contrast: c, saturation: s, warmth: w)
                        let exposure = pow(2.0, Double(e) / 4)
                        let warmth = Double(w) / 200
                        let saturation = Double(s) / 100
                        let contrast = Double(c) / 100
                        for red in [0.0, 0.01, 0.18, 0.6, 1] {
                            for green in [0.0, 0.15, 0.9] {
                                for blue in [0.0, 0.27, 1] {
                                    let r = red * (1 + warmth) * exposure
                                    let g2 = green * exposure
                                    let b = blue * (1 - warmth) * exposure
                                    let luma = r * 0.2126 + g2 * 0.7152 + b * 0.0722
                                    let stage: (Double) -> Double = { channel in
                                        let sat = luma + (channel - luma) * saturation
                                        return min(1, max(0, 0.18 + (sat - 0.18) * contrast))
                                    }
                                    assertRGB(g.outputRGB(r: red, g: green, b: blue),
                                              (stage(r), stage(g2), stage(b)))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testGradeSetResetUndoAndRoundTrip() throws {
        let initial = try fixture()
        let id = initial.clips[0].id
        var history = try ProjectHistory(initial)
        let adjustment = try grade(exposure: 2, contrast: 120, saturation: 80, warmth: -15)
        try history.edit { try $0.setColorGrade(clipID: id, grade: adjustment) }
        XCTAssertEqual(history.current.clips[0].colorGrade, adjustment)
        XCTAssertEqual(history.current.assets, initial.assets) // source references unchanged
        XCTAssertEqual(try JSONDecoder().decode(Project.self,
            from: JSONEncoder().encode(history.current)), history.current)
        history.undo()
        XCTAssertEqual(history.current, initial)
        history.redo()
        XCTAssertEqual(history.current.clips[0].colorGrade, adjustment)
        try history.edit { try $0.setColorGrade(clipID: id, grade: .neutral) }
        XCTAssertEqual(history.current, initial)
        history.undo()
        XCTAssertEqual(history.current.clips[0].colorGrade, adjustment)
        try history.edit { try $0.setColorGrade(clipID: id, grade: nil) }
        XCTAssertEqual(history.current, initial)
    }

    func testGradePreservedAcrossTrimSplitAndDuplicateAlongsideOtherClipMetadata() throws {
        var p = try fixture()
        let id = p.clips[0].id
        let g = try grade(warmth: 25)
        p.clips[0].visualLayout = try XCTUnwrap(ClipVisualLayout(primary: .full, webcam: .full))
        try p.setAudioEnvelope(clipID: id, gainPercent: 60, fadeInTicks: 120, fadeOutTicks: 90)
        try p.setColorGrade(clipID: id, grade: g)
        let template = p.clips[0]
        let right = try p.split(clipID: id, atTimelineTick: 130)
        try p.trim(clipID: right, sourceStartTicks: 230, sourceDurationTicks: 180)
        _ = try p.duplicate(clipID: right)
        XCTAssertEqual(p.clips.count, 3)
        for clip in p.clips {
            XCTAssertEqual(clip.colorGrade, g)
            XCTAssertEqual(clip.visualLayout, template.visualLayout)
            XCTAssertEqual(clip.audioEnvelope, template.audioEnvelope)
        }
        try p.validate()
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testOnlyForwardPicturesCanReceiveNonNeutralGradeAndFailureIsTransactional() throws {
        var p = try fixture()
        let id = p.clips[0].id
        let adjustment = try grade(saturation: 0)
        p.assets[0].kind = .image
        try p.setColorGrade(clipID: id, grade: adjustment)
        try p.validate()
        XCTAssertEqual(p.clips[0].colorGrade, adjustment)
        let before = p
        XCTAssertThrowsError(try p.reverse(clipID: id)) { XCTAssertEqual($0 as? TimelineError, .colorGradeOnReversedClip) }
        XCTAssertEqual(p, before)
        try p.setColorGrade(clipID: id, grade: nil)
        p.assets[0].kind = .video
        try p.reverse(clipID: id)
        let reversed = p
        XCTAssertThrowsError(try p.setColorGrade(clipID: id, grade: adjustment)) {
            XCTAssertEqual($0 as? TimelineError, .colorGradeOnReversedClip)
        }
        XCTAssertEqual(p, reversed)
        try p.setColorGrade(clipID: id, grade: .neutral)
        XCTAssertEqual(p, reversed)
        try p.reverse(clipID: id)
        p.assets[0].kind = .audio
        let audio = p
        XCTAssertThrowsError(try p.setColorGrade(clipID: id, grade: adjustment)) {
            XCTAssertEqual($0 as? TimelineError, .colorGradeOnAudio)
        }
        XCTAssertEqual(p, audio)
        XCTAssertThrowsError(try p.setColorGrade(clipID: UUID(), grade: adjustment)) {
            XCTAssertEqual($0 as? TimelineError, .missingClip)
        }
        XCTAssertEqual(p, audio)
        try p.setColorGrade(clipID: id, grade: .neutral)
        XCTAssertEqual(p, audio)
    }

    func testInvalidGradeInOtherwiseValidProjectFailsDecode() throws {
        var p = try fixture()
        try p.setColorGrade(clipID: p.clips[0].id, grade: try grade(exposure: 1))
        let encoded = try JSONEncoder().encode(p)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var raw = original
        var clips = try XCTUnwrap(raw["clips"] as? [[String: Any]])
        var malformed = try XCTUnwrap(clips[0]["colorGrade"] as? [String: Any])
        malformed["contrastPercent"] = 151
        clips[0]["colorGrade"] = malformed
        raw["clips"] = clips
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: raw)))
        raw = original
        clips = try XCTUnwrap(raw["clips"] as? [[String: Any]])
        clips[0]["reversed"] = true
        raw["clips"] = clips
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: raw))) {
            XCTAssertEqual($0 as? TimelineError, .colorGradeOnReversedClip)
        }
        raw = original
        var assets = try XCTUnwrap(raw["assets"] as? [[String: Any]])
        assets[0]["kind"] = "audio"
        raw["assets"] = assets
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: raw))) {
            XCTAssertEqual($0 as? TimelineError, .colorGradeOnAudio)
        }
        p.assets[0].kind = .audio
        XCTAssertThrowsError(try p.validate())
        XCTAssertThrowsError(try JSONEncoder().encode(p))
    }
}
