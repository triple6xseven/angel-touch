// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class TransitionInspectorPerformanceTests: XCTestCase {
    // Exact previous contract. Compare full results including first-match
    // resolution in malformed standalone projects, not just valid projects.
    private func predecessor(_ project: Project, _ id: UUID) -> Clip? {
        guard let clip = project.clips.first(where: { $0.id == id }), clip.track == 0,
              !clip.reversed, project.assets.first(where: { $0.id == clip.assetID })?.kind != .audio
        else { return nil }
        return project.clips.first { a in
            guard a.id != id, a.track == 0, !a.reversed,
                  let asset = project.assets.first(where: { $0.id == a.assetID }), asset.kind != .audio
            else { return false }
            let (end, overflow) = a.timelineStartTicks.addingReportingOverflow(a.timelineDurationTicks)
            return !overflow && end == clip.timelineStartTicks
        }
    }

    private func maximum(_ project: Project, _ id: UUID) -> Int64? {
        guard let next = project.clips.first(where: { $0.id == id }),
              let previous = predecessor(project, id) else { return nil }
        let cut = next.timelineStartTicks
        var half = min(600, min(previous.timelineDurationTicks, next.timelineDurationTicks))
        for transition in project.transitions where transition.toClipID != id {
            guard let window = project.dipWindow(transition) else { return nil }
            if window.end <= cut { half = min(half, cut - window.end) }
            else if window.start >= cut { half = min(half, window.start - cut) }
            else { return nil }
        }
        return half >= 40 ? half * 2 : nil
    }

    func testInspectorMatchesReferenceAcrossBoundaries() {
        let asset = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 600)
        let clips = (0..<130).map {
            Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: Int64($0)*600)
        }
        let cuts = zip(clips, clips.dropFirst()).map {
            ClipTransition(fromClipID: $0.0.id, toClipID: $0.1.id, durationTicks: 360)
        }
        for windows in [[], Array(cuts.prefix(1)), Array(cuts.prefix(128)), cuts] {
            let p = Project(assets: [asset], clips: Array(clips.reversed()), transitions: windows)
            for c in clips {
                XCTAssertEqual(p.previousPicture(before: c.id), predecessor(p, c.id))
                XCTAssertEqual(p.maximumTransitionDuration(into: c.id), maximum(p, c.id))
            }
        }
    }

    func testInspectorPreservesMalformedAndSkippedIncomingWindows() {
        let asset = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 600)
        var audio = asset; audio.kind = .audio
        let a = Clip(assetID: asset.id, sourceDurationTicks: 600)
        let b = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 600)
        let c = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 1200)
        var duplicate = a; duplicate.track = 1
        var overflow = a; overflow.id = UUID(); overflow.timelineStartTicks = Int64.max
        let invalid = ClipTransition(fromClipID: a.id, toClipID: b.id, durationTicks: 1)
        let valid = ClipTransition(fromClipID: b.id, toClipID: c.id, durationTicks: 360)
        for assets in [[asset], [audio, asset], [asset, audio], []] {
            for clips in [[duplicate, overflow, a, b, c], [overflow, a, b, c, duplicate]] {
                let p = Project(assets: assets, clips: clips, transitions: [invalid, valid])
                for clip in [a, b, c] {
                    XCTAssertEqual(p.previousPicture(before: clip.id), predecessor(p, clip.id))
                    XCTAssertEqual(p.maximumTransitionDuration(into: clip.id), maximum(p, clip.id))
                }
            }
        }
    }
}
