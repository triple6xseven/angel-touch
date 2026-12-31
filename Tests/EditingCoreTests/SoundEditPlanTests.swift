// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundEditPlanTests: XCTestCase {
    private func plan(frames: Int64 = 10, channels: Int = 1) throws -> SoundConversionPlan {
        try .init(sampleRate: 16_000, channels: channels, frames: frames, sourceBytes: 44 + frames * 2,
                  supported: [.wavFloat32, .wav16])
    }

    private func render(_ input: [Float], edit: SoundEditPlan, block: Int = 16_384) throws -> [Float] {
        let processor = try SoundEditProcessor(plan: edit)
        var values: [Float] = []
        func emit(_ piece: UnsafeBufferPointer<Float>) { values.append(contentsOf: piece) }
        let count = block * edit.input.channels
        try input.withUnsafeBufferPointer { pcm in
            for offset in stride(from: 0, to: input.count, by: count) {
                try processor.append(UnsafeBufferPointer(rebasing: pcm[offset..<min(offset + count, input.count)]),
                                     emit: emit)
            }
        }
        let levels = try processor.finish(emit: emit)
        XCTAssertEqual(levels.input.samples, Int64(input.count))
        XCTAssertEqual(levels.beforeTone.samples, Int64(values.count))
        XCTAssertEqual(levels.output.samples, Int64(values.count))
        XCTAssertEqual(values.count, Int(edit.output.frames) * edit.output.channels)
        XCTAssertThrowsError(try processor.finish(emit: emit))
        return values
    }

    func testRealSelectedSamplesSeamAndMapping() throws {
        let source = try plan()
        var settings = SoundEditSettings(frames: source.frames)
        settings.selection = 2..<6
        let retain = try SoundEditPlan(input: source, settings: settings)
        let pcm = (0..<10).map { Float($0) / 8 }
        XCTAssertEqual(try render(pcm, edit: retain), Array(pcm[2..<6]))
        XCTAssertEqual(retain.sourceFrame(for: 0), 2)
        XCTAssertEqual(retain.sourceFrame(for: 4), 6)
        XCTAssertEqual(retain.outputFrame(for: 1), 0)
        XCTAssertEqual(retain.outputFrame(for: 8), 4)
        settings.mode = .cut
        let cut = try SoundEditPlan(input: source, settings: settings)
        XCTAssertEqual(try render(pcm, edit: cut, block: 1), Array(pcm[..<2]) + Array(pcm[6...]))
        XCTAssertEqual(cut.sourceFrame(for: 2), 6)
        XCTAssertEqual(cut.outputFrame(for: 3), 2)
        XCTAssertEqual(cut.outputFrame(for: 6), 2)
        XCTAssertEqual(cut.outputFrame(for: 10), 6)
        XCTAssertEqual(cut.outputFrame(for: .max), 6)
        XCTAssertEqual(cut.sourceFrame(for: .min), 0)
        XCTAssertEqual(cut.output.duration, 6.0 / 16_000)
        XCTAssertFalse(cut.runsLimiter)
    }

    func testMuteBeforeAndAfterFilterPreventsLeakageAndRinging() throws {
        let input = try plan(frames: 400, channels: 2)
        var settings = SoundEditSettings(frames: 400)
        settings.mode = .mute
        settings.selection = 100..<250
        settings.gainPercent = 300
        settings.levels = [12, 0, 6, 0, 0]
        let edit = try SoundEditPlan(input: input, settings: settings)
        XCTAssertTrue(edit.runsLimiter)
        var pcm = [Float](repeating: 0, count: 800)
        pcm[198] = 0.8
        pcm[199] = -0.5
        let ref = try render(pcm, edit: edit)
        XCTAssertGreaterThan(abs(ref[198]), 0.5)
        XCTAssertTrue(ref[200..<500].allSatisfy { $0 == 0 })
        for i in 200..<500 { pcm[i] = i.isMultiple(of: 7) ? 0.75 : -0.25 }
        XCTAssertEqual(try render(pcm, edit: edit, block: 17), ref)
        XCTAssertEqual(try render(pcm, edit: edit, block: 1), ref)
        XCTAssertLessThanOrEqual(ref.map(abs).max() ?? 1, 0.891251)
        XCTAssertEqual(edit.outputFrame(for: 300), 300)
    }

    func testSelectedOutputFadesEndAtZeroEvenWithFilter() throws {
        let source = try plan(frames: 800)
        var settings = SoundEditSettings(frames: source.frames)
        settings.selection = 30..<730
        settings.fadeIn = 50
        settings.fadeOut = 50
        settings.levels = [6, -2, 0, 0, 0]
        let edit = try SoundEditPlan(input: source, settings: settings)
        let values = try render([Float](repeating: 0.22, count: 800), edit: edit, block: 113)
        XCTAssertEqual(values.first, 0)
        XCTAssertEqual(values.last, 0)
        XCTAssertGreaterThan(values[50], 0.1)
    }

    func testNoPartialExportOnInvalidSettingsOrInput() throws {
        let source = try plan()
        var settings = SoundEditSettings(frames: 10)
        settings.levels[4] = 1
        XCTAssertThrowsError(try SoundEditPlan(input: source, settings: settings))
        settings.levels[4] = 0
        settings.mode = .cut
        XCTAssertThrowsError(try SoundEditPlan(input: source, settings: settings))
        settings.selection = 2..<10
        settings.fadeIn = 3
        XCTAssertThrowsError(try SoundEditPlan(input: source, settings: settings))
        settings.fadeIn = 0
        let valid = try SoundEditPlan(input: source, settings: settings)
        XCTAssertThrowsError(try render([0, 1, .nan, 1, 1, 1, 1, 1, 1, 1], edit: valid))
        XCTAssertThrowsError(try render([0.25], edit: valid))
        XCTAssertThrowsError(try render([Float](repeating: 0, count: 11), edit: valid))
        let failed = try SoundEditProcessor(plan: valid)
        XCTAssertThrowsError(try [Float](repeating: 0, count: 10).withUnsafeBufferPointer { samples in
            try failed.append(samples) { _ in throw CancellationError() }
        })
        XCTAssertThrowsError(try failed.finish { _ in })
    }

    func testUndoRedoOnlyCommitActualChanges() {
        let initial = SoundEditSettings(frames: 100)
        var history = SoundEditHistory(initial)
        var edited = initial
        history.commit(edited)
        XCTAssertFalse(history.canUndo)
        edited.selection = 4..<95
        history.commit(edited)
        for i in 0..<90 {
            edited.gainPercent = i
            history.commit(edited)
        }
        XCTAssertEqual(history.current.gainPercent, 89)
        history.undo()
        XCTAssertEqual(history.current.gainPercent, 88)
        XCTAssertTrue(history.canRedo)
        history.redo()
        XCTAssertEqual(history.current, edited)
        history.undo()
        history.commit(initial)
        XCTAssertFalse(history.canRedo)
        for _ in 0..<50 { history.undo() }
        XCTAssertFalse(history.canUndo)
        XCTAssertGreaterThan(history.current.gainPercent, 30)
    }

    func testOverviewUsesEveryFrameAndBothChannelsWithNoFakePeaks() throws {
        let input = try plan(frames: 14, channels: 2)
        var builder = try SoundEditOverview(input: input, columns: 4)
        var pcm = [Float](repeating: 0, count: 28)
        pcm[1] = -0.7
        pcm[16] = 0.1
        pcm[26] = 1.25
        try Array(pcm.prefix(10)).withUnsafeBufferPointer { try builder.add($0) }
        XCTAssertThrowsError(try builder.complete())
        try Array(pcm.dropFirst(10)).withUnsafeBufferPointer { try builder.add($0) }
        XCTAssertEqual(try builder.complete(), [0.7, 0, 0.1, 1.25])
        XCTAssertThrowsError(try [Float(0)].withUnsafeBufferPointer { try builder.add($0) })
        XCTAssertThrowsError(try SoundEditOverview(input: input, columns: 8_193))
        var single = try SoundEditOverview(input: plan(frames: 1))
        try [Float(0.5)].withUnsafeBufferPointer { try single.add($0) }
        XCTAssertEqual(try single.complete(), [0.5])
    }
}
