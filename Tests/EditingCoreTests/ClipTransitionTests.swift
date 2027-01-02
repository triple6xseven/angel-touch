import XCTest
@testable import EditingCore

final class ClipTransitionTests: XCTestCase {
    func testDipPreservesTimelineDurationsAndRoundTrips() throws {
        let asset = MediaAsset(filename: "test.mov", kind: .video, durationTicks: 3600)
        let a = Clip(assetID: asset.id, sourceDurationTicks: 1800)
        let b = Clip(assetID: asset.id, sourceStartTicks: 1800, sourceDurationTicks: 1800,
                     timelineStartTicks: 1800)
        var p = Project(assets: [asset], clips: [b, a])
        let oldData = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: oldData), p)
        XCTAssertEqual(try p.transitionWindows(), [])
        let original = p
        try p.setDip(into: b.id, durationTicks: 600)
        XCTAssertEqual(p.clips, original.clips)
        XCTAssertEqual(p.assets, original.assets)
        let window = try XCTUnwrap(p.transitionWindows().first)
        XCTAssertEqual(window.start, 1500)
        XCTAssertEqual(window.cut, 1800)
        XCTAssertEqual(window.end, 2100)
        XCTAssertEqual(window.opacity(at: 1500), 0)
        XCTAssertEqual(window.opacity(at: 1650), 0.5)
        XCTAssertEqual(window.opacity(at: 1800), 1)
        XCTAssertEqual(window.opacity(at: 1950), 0.5)
        XCTAssertEqual(window.opacity(at: 2101), 0)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        var history = try ProjectHistory(original)
        try history.edit { $0 = p }
        history.undo(); XCTAssertEqual(history.current, original)
        history.redo(); XCTAssertEqual(history.current, p)
        _ = try p.split(clipID: a.id, atTimelineTick: 900)
        XCTAssertEqual(try p.transitionWindows(), [window])
        try p.delete(clipID: b.id)
        XCTAssertTrue(p.transitions.isEmpty)
        try p.validate()
    }

    func testRejectGapOverlapWrongTrackAndTooShort() throws {
        let asset = MediaAsset(filename: "image.png", kind: .image, durationTicks: 1800)
        let a = Clip(assetID: asset.id, sourceDurationTicks: 600)
        let b = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 600)
        let c = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 1200)
        var p = Project(assets: [asset], clips: [a, b, c])
        try p.setDip(into: b.id, durationTicks: 1000)
        let before = p
        XCTAssertThrowsError(try p.setDip(into: c.id, durationTicks: 1000))
        XCTAssertEqual(p, before)
        XCTAssertThrowsError(try p.setDip(into: a.id, durationTicks: 100))
        XCTAssertThrowsError(try p.setDip(into: b.id, durationTicks: 1202))
        XCTAssertThrowsError(try p.setDip(into: b.id, durationTicks: 81))
        try p.trim(clipID: a.id, sourceStartTicks: 0, sourceDurationTicks: 500)
        XCTAssertTrue(p.transitions.isEmpty)
        XCTAssertThrowsError(try p.setDip(into: b.id, durationTicks: 80))
        try p.validate()
    }
}

extension ClipTransitionTests {
    /// Preserve the reference pair order, including invalid/duplicate
    /// candidates, rather than trading validation for speed.
    func testLargeTimelineTransitionPruneMatchesReference() throws {
        let asset = MediaAsset(filename: "stress.mov", kind: .video, durationTicks: 1200)
        let clips = (0..<1600).map { i in
            Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: Int64(i * 600))
        }
        let styles = ClipTransition.Style.allCases
        let transitions = (1472..<1600).map { i in
            ClipTransition(fromClipID: clips[i-1].id,toClipID: clips[i].id,
                           durationTicks: 480,style: styles[i % styles.count])
        }.reversed()
        let clean = Project(assets:[asset],clips:clips,transitions:Array(transitions))
        let expected = try clean.transitionWindows()
        XCTAssertEqual(expected.count,128)
        var dirty = clean
        dirty.transitions.insert(ClipTransition(fromClipID:UUID(),toClipID:clips.last!.id),at:0)
        dirty.transitions.append(dirty.transitions[1])
        dirty.transitions.append(ClipTransition(fromClipID:clips[0].id,toClipID:clips[2].id))
        let original = dirty
        let start = ContinuousClock.now
        dirty.pruneTransitions()
        let elapsed = start.duration(to:.now)
        print("TRANSITION_STRESS_PRUNE_1600_128",elapsed)
        XCTAssertEqual(dirty.transitions,clean.transitions)
        XCTAssertEqual(try dirty.transitionWindows(),expected)
        XCTAssertEqual(dirty.clips,original.clips)
        XCTAssertEqual(dirty.assets,original.assets)
        try dirty.validate()
        let encoded = try JSONEncoder().encode(dirty)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:encoded),dirty)

        // Preserve first-valid precedence on conflicting adjacent windows,
        // even when input order is not chronological.
        let overlap = [ClipTransition(fromClipID:clips[11].id,toClipID:clips[12].id,durationTicks:1000),
                       ClipTransition(fromClipID:clips[10].id,toClipID:clips[11].id,durationTicks:1000)]
        var conflicts = Project(assets:[asset],clips:clips,transitions:overlap)
        XCTAssertThrowsError(try conflicts.transitionWindows())
        conflicts.pruneTransitions()
        XCTAssertEqual(conflicts.transitions,[overlap[0]])
        try conflicts.validate()

        // Avoid introducing a dictionary duplicate-key trap on invalid
        // in-memory candidates before a caller runs full project validation.
        var duplicate = clean
        duplicate.clips.append(clips.last!)
        XCTAssertEqual(try duplicate.transitionWindows(),expected)
        XCTAssertThrowsError(try duplicate.validate())
        duplicate.pruneTransitions()
        XCTAssertEqual(duplicate.transitions,clean.transitions)
    }
}

extension ClipTransitionTests {
    func testIndexedPrunePreservesOriginalAdmissionOrderAcrossMixedCandidates() throws {
        let asset = MediaAsset(filename: "reference.mov", kind: .video, durationTicks: 1200)
        let clips = (0..<32).map { i in
            Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: Int64(i * 600))
        }
        for seed in 0..<24 {
            let transitions = (0..<45).map { n -> ClipTransition in
                let i = (n * 17 + seed * 11) % 31
                let durations: [Int64] = [80, 480, 1000, 81, 1400]
                let next = n % 7 == 0 ? (i + 2) % clips.count : i + 1
                return ClipTransition(fromClipID: clips[i].id,toClipID: clips[next].id,
                                      durationTicks: durations[(n + seed) % durations.count],
                                      style: ClipTransition.Style.allCases[(n + seed) % 4])
            }
            var p = Project(assets:[asset],clips:clips,transitions:transitions)
            var reference: [ClipTransition] = []
            for t in transitions {
                guard let w = p.dipWindow(t), reference.allSatisfy({ candidate in
                    guard let prior = p.dipWindow(candidate) else { return false }
                    return candidate.toClipID != t.toClipID && (prior.end <= w.start || w.end <= prior.start)
                }) else { continue }
                reference.append(t)
            }
            p.pruneTransitions()
            XCTAssertEqual(p.transitions,reference,"seed \(seed)")
            let windows = reference.compactMap { p.dipWindow($0) }.sorted { $0.start < $1.start }
            XCTAssertEqual(try p.transitionWindows(),windows,"seed \(seed)")
            try p.validate()
        }
    }
}
