// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class GameEventEvidenceTests: XCTestCase {
    private func hit(_ kind: GameEventKind = .elimination, _ confidence: Double = 0.9) -> GameEventHit {
        GameEventHit(kind: kind, confidence: confidence)
    }

    private func absent(_ time: Double) -> GameEventFrame {
        GameEventFrame(time: time, hits: [])
    }

    private func unknown(_ time: Double) -> GameEventFrame {
        GameEventFrame(time: time, hits: nil)
    }

    private func event(_ time: Double, _ kind: GameEventKind = .elimination,
                       _ confidence: Double = 0.9) -> GameEventFrame {
        GameEventFrame(time: time, hits: [hit(kind, confidence)])
    }

    private func samples(_ frames: [GameEventFrame], duration: Double = 30) -> [HighlightSample] {
        GameEventEvidence.samples(from: frames, duration: duration)
    }

    private func peaks(_ rows: [HighlightSample]) -> [HighlightSample] {
        rows.filter { ($0.textEvidence ?? 0) > 0 }
    }

    func testExactNormalizedPositivePhrasesAcrossSupportedLanguages() {
        let cases: [(String, GameEventKind)] = [
            (" DOUBLE\n KILL!! ", .multiKill), ("triple kill", .multiKill),
            ("ＥＬＩＭＩＮＡＴＩＯＮ！", .elimination), ("enemy eliminated", .elimination),
            ("HeadShot !", .headshot), ("victory", .victory),
            (" you won the round ", .roundWon), ("team wipe", .teamWipe),
            ("ДВОЙНОЕ УБИЙСТВО!", .multiKill), ("Враг устранён", .elimination),
            ("ВЫСТРЕЛ В ГОЛОВУ", .headshot), ("РАУНД ВЫИГРАН", .roundWon),
            ("ВИ ПЕРЕМОГЛИ", .victory), ("ворожу команду ліквідовано", .teamWipe),
            ("Podwójne zabójstwo", .multiKill), ("WRÓG WYELIMINOWANY", .elimination),
            ("Zwycie\u{0328}stwo", .victory), ("Runda wygrana!", .roundWon),
            ("Strzał w głowę", .headshot)
        ]
        for (text, kind) in cases {
            XCTAssertEqual(GameEventEvidence.match(text: text, confidence: 0.9),
                           hit(kind, 0.9), text)
        }
    }

    func testNegativeAndAmbiguousPhrasesNeverBecomeSubstringEvents() {
        let negative = [
            "", " ", "not a victory", "victory conditions", "victory?",
            "victory: 5", "victories", "no victory", "last round won",
            "elimination count: 10", "eliminations", "eliminated by player",
            "eliminated", "you were eliminated", "kill", "kills 24",
            "headshot challenge", "headshot damage", "headshots", "possible headshot",
            "double kill reward", "triple kill tutorial", "kill feed",
            "round lost", "defeat", "team eliminated", "your team eliminated",
            "НЕ ПОБЕДА", "победа?", "вы были устранены", "счёт убийств",
            "не перемога", "вас ліквідовано", "постріли у голову",
            "porażka", "liczba eliminacji", "zostałeś wyeliminowany",
            "runda przegrana", "podwójne zabójstwo 2", String(repeating: "x", count: 257)
        ]
        for text in negative {
            XCTAssertNil(GameEventEvidence.match(text: text, confidence: 1), text)
        }
        for confidence in [Double.nan, .infinity, -.infinity, -1, 0.749, 1.0001] {
            XCTAssertNil(GameEventEvidence.match(text: "victory", confidence: confidence))
        }
        XCTAssertEqual(GameEventEvidence.match(text: "victory", confidence: 0.75),
                       hit(.victory, 0.75))
    }

    func testStaticFirstFrameAndPersistentBannerCannotGeneratePeak() {
        let rows = samples([event(0), event(0.5), event(1), unknown(1.5),
                            event(2), event(2.5), event(3, .victory)])
        XCTAssertTrue(peaks(rows).isEmpty)
        XCTAssertEqual(rows.map(\.textEvidence), [0, 0, 0, nil, 0, 0, 0])
        XCTAssertTrue(rows.allSatisfy { $0.audioRMS == nil && $0.sceneActivity == nil })
    }

    func testConfirmedPeakAtOnsetNotSecondFrameAndRearmOnlyAfterEmpty() {
        let rows = samples([
            absent(0), event(0.5, .headshot, 0.96), event(1, .headshot, 0.85),
            event(1.5, .headshot), event(2, .elimination), event(2.5, .elimination),
            unknown(3), event(3.5, .headshot), event(4, .headshot),
            absent(4.5), event(5, .victory, 0.91), event(5.5, .victory, 0.97)
        ])
        XCTAssertEqual(peaks(rows), [
            HighlightSample(time: 0.5, textEvidence: 0.85),
            HighlightSample(time: 5, textEvidence: 0.91)
        ])
        XCTAssertEqual(rows.map(\.textEvidence), [0, 0.85, 0, 0, 0, 0, nil, 0, 0, 0, 0.91, 0])
    }

    func testOneHertzConfirmsButGapsAndSingleFlashesDoNot() {
        XCTAssertEqual(peaks(samples([absent(10), event(11), event(12)])),
                       [HighlightSample(time: 11, textEvidence: 0.9)])
        for frames in [
            [absent(0), event(1.5), event(2)],
            [absent(0), event(0.5), event(2)],
            [absent(0), event(0.5)],
            [absent(0), event(0.5), absent(1)],
            [absent(0), event(0.5, .headshot), event(1, .elimination), event(1.5, .elimination)]
        ] {
            XCTAssertTrue(peaks(samples(frames)).isEmpty)
        }
    }

    func testUnknownBreaksBothArmingAndConfirmationRatherThanBecomingAbsence() {
        let frames = [
            unknown(0), event(0.5), event(1),
            absent(1.5), unknown(2), event(2.5), event(3),
            absent(3.5), event(4), unknown(4.5), event(5), event(5.5),
            absent(6), event(6.5), event(7)
        ]
        let rows = samples(frames)
        XCTAssertEqual(peaks(rows), [HighlightSample(time: 6.5, textEvidence: 0.9)])
        XCTAssertEqual(rows.count, frames.count)
        XCTAssertEqual(rows.filter { $0.textEvidence == nil }.map(\.time), [0, 2, 4.5])
    }

    func testDuplicatesCannotConfirmAndConflictsAreUnknownOrderIndependently() {
        let repeated = [absent(0), event(0.5), event(0.5), event(0.5)]
        let onlyOne = samples(repeated)
        XCTAssertEqual(onlyOne.count, 2)
        XCTAssertTrue(peaks(onlyOne).isEmpty)
        let conflicting = [
            absent(0), event(0.5), absent(0.5), event(1), event(1.5),
            absent(2), event(2.5), unknown(2.5), event(3), event(3.5),
            absent(4), event(4.5, .headshot, 0.99), event(4.5, .headshot, 0.8),
            event(5, .headshot, 0.9)
        ]
        let rows = samples(conflicting)
        XCTAssertEqual(rows.filter { $0.textEvidence == nil }.map(\.time), [0.5, 2.5])
        XCTAssertEqual(peaks(rows), [HighlightSample(time: 4.5, textEvidence: 0.8)])
        XCTAssertEqual(samples(Array(conflicting.reversed())), rows)
        XCTAssertEqual(samples(conflicting.sorted { $0.time > $1.time }), rows)
    }

    func testSharedCanonicalKindsRequireCorroborationAndYieldOnePeak() {
        let frames = [
            absent(0),
            GameEventFrame(time: 0.5, hits: [hit(.elimination, 0.95), hit(.headshot, 0.8),
                                             hit(.elimination, 0.9)]),
            GameEventFrame(time: 1, hits: [hit(.headshot, 0.92), hit(.elimination, 0.89),
                                           hit(.victory, 1)]),
            event(1.5, .victory), event(2, .victory)
        ]
        XCTAssertEqual(peaks(samples(frames)), [HighlightSample(time: 0.5, textEvidence: 0.89)])
    }

    func testInvalidDirectHitsBecomeUnknownAndInvalidTimesAreIgnored() {
        let frames = [
            absent(.nan), absent(.infinity), absent(-1), absent(30),
            event(0, .victory, .nan), event(0.5), event(1),
            event(1.5, .elimination, 0.7), event(2), event(2.5),
            absent(3), GameEventFrame(time: 3.5, hits: [hit(.headshot, 0.9), hit(.elimination, 1.1)]),
            event(4), event(4.5), absent(5), event(5.5), event(6)
        ]
        let rows = samples(frames)
        XCTAssertEqual(rows.count, 13)
        XCTAssertEqual(rows.filter { $0.textEvidence == nil }.map(\.time), [0, 1.5, 3.5])
        XCTAssertEqual(peaks(rows), [HighlightSample(time: 5.5, textEvidence: 0.9)])
        for duration in [Double.nan, .infinity, -1, 0, 900.001] {
            XCTAssertTrue(samples(frames, duration: duration).isEmpty)
        }
        XCTAssertTrue(samples(Array(repeating: absent(0), count: EvidenceTape.maximumSamples + 1)).isEmpty)
    }

    func testTextPeakStillRequiresIndependentCorroboratingChannel() {
        var frames: [GameEventFrame] = []
        for i in 0..<40 {
            let time = Double(i) * 0.5
            if i == 20 || i == 21 {
                frames.append(event(time, .elimination, 0.95))
            } else {
                frames.append(absent(time))
            }
        }
        let text = samples(frames, duration: 20)
        XCTAssertEqual(peaks(text), [HighlightSample(time: 10, textEvidence: 0.95)])
        XCTAssertTrue(HighlightRanker.suggestions(from: text, duration: 20).isEmpty)
        let audio = (0..<40).map { i in
            HighlightSample(time: Double(i) * 0.5, audioRMS: i == 20 ? 0.95 : 0.1)
        }
        let combined: [HighlightSample] = audio + text
        let found: [HighlightSuggestion] = HighlightRanker.suggestions(from: combined, duration: 20)
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found.first?.evidence.contains(HighlightEvidence.eventText) == true)
        XCTAssertTrue(found.first?.evidence.contains(HighlightEvidence.audio) == true)
    }
}
