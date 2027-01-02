// SPDX-License-Identifier: MIT
import Foundation

/// Canonical positive banner categories for recorded gameplay review.
/// These are not verified game-state changes or game-specific classifications.
public enum GameEventKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case multiKill, elimination, headshot, victory, roundWon, teamWipe
}

public struct GameEventHit: Equatable, Sendable {
    public let kind: GameEventKind
    public let confidence: Double

    public init(kind: GameEventKind, confidence: Double) {
        self.kind = kind
        self.confidence = confidence
    }
}

public struct GameEventFrame: Equatable, Sendable {
    /// Seconds from the same source start used by HighlightSample.
    public let time: Double
    /// nil means OCR unavailable/uncertain; [] means a reliable observed frame
    /// without a matched positive banner. They are intentionally different.
    public let hits: [GameEventHit]?

    public init(time: Double, hits: [GameEventHit]?) {
        self.time = time
        self.hits = hits
    }
}

/// Conservative, deterministic matching of transient OCR banners in local
/// gameplay recordings. No OCR text is kept in a hit, frame, or output sample.
public enum GameEventEvidence {
    public static let minimumConfidence: Double = 0.75
    public static let maximumGap: Double = 1.4

    /// A small exact lexicon (English, Russian, Ukrainian, Polish). No player
    /// names, kill-feed parsing, substring matching, or game-specific IDs.
    private static let phrases: [String: GameEventKind] = [
        "double kill": .multiKill, "triple kill": .multiKill, "quad kill": .multiKill,
        "quadruple kill": .multiKill, "penta kill": .multiKill, "pentakill": .multiKill,
        "multi kill": .multiKill, "multi-kill": .multiKill, "multikill": .multiKill,
        "elimination": .elimination, "enemy eliminated": .elimination,
        "opponent eliminated": .elimination,
        "headshot": .headshot, "head shot": .headshot, "head-shot": .headshot,
        "victory": .victory, "you win": .victory, "victory royale": .victory,
        "round won": .roundWon, "round victory": .roundWon, "you won the round": .roundWon,
        "team wipe": .teamWipe, "team wiped": .teamWipe, "squad wipe": .teamWipe,
        "squad wiped": .teamWipe, "enemy team wiped": .teamWipe, "enemy squad wiped": .teamWipe,

        "двойное убийство": .multiKill, "тройное убийство": .multiKill,
        "мультикилл": .multiKill,
        "ликвидация": .elimination, "противник ликвидирован": .elimination,
        "враг устранён": .elimination, "враг устранен": .elimination,
        "выстрел в голову": .headshot, "хедшот": .headshot,
        "победа": .victory, "вы победили": .victory,
        "раунд выигран": .roundWon, "победа в раунде": .roundWon,
        "команда противника уничтожена": .teamWipe, "вражеский отряд уничтожен": .teamWipe,

        "подвійне вбивство": .multiKill, "потрійне вбивство": .multiKill,
        "ліквідація": .elimination, "ворога ліквідовано": .elimination,
        "постріл у голову": .headshot, "гедшот": .headshot,
        "перемога": .victory, "ви перемогли": .victory,
        "раунд виграно": .roundWon, "перемога в раунді": .roundWon,
        "ворожу команду ліквідовано": .teamWipe,

        "podwójne zabójstwo": .multiKill, "potrójne zabójstwo": .multiKill,
        "wielokrotne zabójstwo": .multiKill,
        "eliminacja": .elimination, "wróg wyeliminowany": .elimination,
        "strzał w głowę": .headshot,
        "zwycięstwo": .victory, "wygrałeś": .victory,
        "runda wygrana": .roundWon, "wygrana runda": .roundWon,
        "wroga drużyna wyeliminowana": .teamWipe
    ]

    /// Match the entire normalized banner, never a substring. Canonical and
    /// width/case folding, whitespace collapse, and trailing "!" are allowed.
    /// Question marks, score counters, negative prefixes, menus and other added
    /// text are not silently removed. Weak OCR is not a confirmed hit.
    public static func match(text: String, confidence: Double) -> GameEventHit? {
        guard eligible(confidence), !text.isEmpty, text.utf8.count <= 256 else { return nil }
        let folded = text.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
        var normalized = folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        while normalized.last == "!" {
            normalized.removeLast()
            normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let kind = phrases[normalized] else { return nil }
        return GameEventHit(kind: kind, confidence: confidence)
    }

    private typealias Hits = [GameEventKind: Double]
    private struct Observation {
        let time: Double
        var hits: Hits?
    }
    private enum State {
        case unarmed
        case armed(time: Double)
        case pending(index: Int, time: Double, hits: Hits)
        case latched
    }

    /// Outputs one text-only sample per distinct valid timestamp, chronological.
    /// A hit-free observation arms the whole banner, then an onset and a distinct
    /// next observation must share a canonical kind within bounded gaps.
    /// Confirmed confidence is written once at the first positive observation,
    /// not the later confirmation. A continuous or changing positive banner
    /// remains latched until a reliably hit-free observation (intentional precision
    /// trade-off: may skip rapidly successive events without a visible gap).
    /// Unknowns/conflicting same-time data break confirmation and do not rearm.
    /// Invalid timestamps are ignored. No synthetic observations are inserted.
    public static func samples(from frames: [GameEventFrame], duration: Double) -> [HighlightSample] {
        guard duration.isFinite, duration > 0, duration <= EvidenceTape.maximumDuration,
              frames.count <= EvidenceTape.maximumSamples else { return [] }
        let valid = frames.filter { $0.time.isFinite && $0.time >= 0 && $0.time < duration }
            .sorted { $0.time < $1.time }
        var observations: [Observation] = []
        observations.reserveCapacity(valid.count)
        for frame in valid {
            let time = frame.time == 0 ? 0.0 : frame.time
            let hits = normalized(frame.hits)
            if let last = observations.indices.last, observations[last].time == time {
                observations[last].hits = merge(observations[last].hits, hits)
            } else {
                observations.append(Observation(time: time, hits: hits))
            }
        }

        var state = State.unarmed
        var evidence = [Double?](repeating: nil, count: observations.count)
        for (i, observation) in observations.enumerated() {
            guard let hits = observation.hits else {
                state = .unarmed
                continue
            }
            evidence[i] = 0
            let time = observation.time
            if hits.isEmpty {
                state = .armed(time: time)
                continue
            }
            switch state {
            case .unarmed, .latched:
                break
            case let .armed(previous):
                state = withinGap(time, after: previous)
                    ? .pending(index: i, time: time, hits: hits) : .unarmed
            case let .pending(index, onset, initial):
                let shared = initial.compactMap { kind, confidence in
                    hits[kind].map { min(confidence, $0) }
                }
                if withinGap(time, after: onset), let confidence = shared.max() {
                    evidence[index] = confidence
                    state = .latched
                } else {
                    // A missing/disagreeing confirmation cannot start another
                    // event without a new observed empty frame.
                    state = .unarmed
                }
            }
        }
        return observations.enumerated().map { i, frame in
            HighlightSample(time: frame.time, textEvidence: evidence[i])
        }
    }

    /// Independently represented 600 Hz samples on an exact 1.4 s gap can
    /// differ by one binary64 ulp after addition. Admit that rounding error,
    /// not a whole extra source tick (or any configurable timing slack).
    static func withinGap(_ time: Double, after previous: Double) -> Bool {
        time <= (previous + maximumGap).nextUp
    }

    private static func eligible(_ confidence: Double) -> Bool {
        confidence.isFinite && confidence >= minimumConfidence && confidence <= 1
    }

    private static func normalized(_ hits: [GameEventHit]?) -> Hits? {
        guard let hits else { return nil }
        var result: Hits = [:]
        for hit in hits {
            // Invalid or weak positive data is uncertain, not an observed absence.
            guard eligible(hit.confidence) else { return nil }
            result[hit.kind] = min(result[hit.kind] ?? hit.confidence, hit.confidence)
        }
        return result
    }

    /// Same-time captures cannot confirm each other. Conflicting sets, or any
    /// unavailable duplicate, make that timestamp unknown. Equal sets use the
    /// weaker confidence per kind, independent of input order.
    private static func merge(_ a: Hits?, _ b: Hits?) -> Hits? {
        guard let a, let b, a.count == b.count else { return nil }
        var result: Hits = [:]
        for (kind, confidence) in a {
            guard let other = b[kind] else { return nil }
            result[kind] = min(confidence, other)
        }
        return result
    }
}
