// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class AudioSyncSuggestionTests: XCTestCase {
    private func signal(_ n: Int = 2500, seed: UInt32 = 123456) -> [Double] {
        var state = seed
        return (0..<n).map { _ in
            state = 1664525 &* state &+ 1013904223
            return 0.1 + 0.65 * Double(state)/4294967296
        }
    }

    private func scan(_ values: [Double?], start: Int64 = 0, id: UUID = UUID(),
                      trailing: Int64 = 0) throws -> AudioSyncScan {
        var rows: [HighlightSample] = values.enumerated().compactMap { i,v in
            v.map { HighlightSample(time: (Double(i)*12+6)/600, audioRMS: $0) }
        }
        if trailing > 0 {
            rows.append(.init(time: (Double(values.count*12)+Double(trailing)/2)/600, audioRMS: 0.8))
        }
        return try AudioSyncScan(assetID:id, sourceStartTicks:start,
            durationTicks:Int64(values.count)*12+trailing, observations:rows)
    }

    private func shifted(_ a: [Double], lag: Int) -> [Double?] {
        a.indices.map { j in
            a.indices.contains(j-lag) ? 0.135+0.62*a[j-lag] : nil
        }
    }

    func testKnownShiftGainAndOriginContract() throws {
        let a = signal()
        let r = try scan(a.map(Optional.some),start: 1200)
        let padding = signal(seed:5)
        let c = try scan(shifted(a,lag:37).enumerated().map { $0.element ?? padding[$0.offset] },start: 8400)
        let result = try AudioSyncSuggestion.analyze(reference:r,candidate:c)
        guard case let .proposal(p) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(p.lagBins,37)
        XCTAssertEqual(p.candidateRangeStartOffsetTicks,-444)
        XCTAssertEqual(p.referenceStartTicks,1200)
        XCTAssertEqual(p.candidateStartTicks,8400)
        XCTAssertEqual(p.referenceAssetID,r.assetID)
        XCTAssertEqual(p.candidateAssetID,c.assetID)
        XCTAssertEqual(p.windows.count,3)
        XCTAssertTrue(p.windows.allSatisfy { $0.pairedBins == 100 && $0.correlation > 0.99999 && $0.runnerUpCorrelation < 0.9 })
        XCTAssertEqual(p.inspectedPairSlots,150300)
        // Both synthetic scans are fully observed; independently check sign.
        let swapped = try AudioSyncSuggestion.analyze(reference:c,candidate:r)
        guard case let .proposal(q)=swapped else { return XCTFail("\(swapped)") }
        XCTAssertEqual(q.lagBins,-37)
        XCTAssertEqual(q.candidateRangeStartOffsetTicks,444)
    }

    func testSilenceClippingPeriodicAndIndependentSignalRefuse() throws {
        let a=signal()
        for value in [0.0,1.0,0.2] {
            let flat = try scan(Array(repeating: Optional(value), count: a.count))
            XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:flat,candidate:scan(a.map(Optional.some))),.refused(.insufficientVariation))
        }
        let repeated = a.indices.map { a[$0%29] }
        let cyclicShift = a.indices.map { Optional(repeated[($0+29-8)%29]) }
        let periodic = try AudioSyncSuggestion.analyze(reference:scan(repeated.map(Optional.some)),candidate:scan(cyclicShift))
        XCTAssertEqual(periodic,.refused(.ambiguous))
        XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:scan(a.map(Optional.some)),
            candidate:scan(signal(seed:78).map(Optional.some))),.refused(.weakEvidence))
    }

    func testClockDriftAndSearchBoundary() throws {
        let a=signal()
        let ref=try scan(a.map(Optional.some))
        let different = a.indices.map { i -> Double? in
            let lag=i<800 ? 15 : i<1650 ? 21 : 29
            return Optional(a[max(0,i-lag)])
        }
        XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:ref,candidate:scan(different)),.refused(.inconsistentLag))
        let padding=signal(seed:99)
        for lag in [250,-250,249,-249] {
            let candidate=try scan(shifted(a,lag:lag).enumerated().map { $0.element ?? padding[$0.offset] })
            let answer=try AudioSyncSuggestion.analyze(reference:ref,candidate:candidate)
            if abs(lag)==250 { XCTAssertEqual(answer,.refused(.searchBoundary)) }
            else {
                guard case let .proposal(p)=answer else { return XCTFail("\(answer)") }
                XCTAssertEqual(p.lagBins,lag)
            }
        }
    }

    func testUnknownIsNotSilentAndWeakSingleClickCannotPass() throws {
        let a=signal()
        let r=try scan(a.map(Optional.some))
        let missing=shifted(a,lag:0).enumerated().map { $0.offset%5 == 0 ? nil : $0.element }
        guard case let .proposal(p) = try AudioSyncSuggestion.analyze(reference:r,candidate:scan(missing))
        else { return XCTFail("80% observed should be sufficient") }
        XCTAssertEqual(p.windows.map(\.pairedBins),[80,80,80])
        let mostlyMissing=a.enumerated().map { $0.offset%5 == 0 ? Optional($0.element) : nil }
        XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:r,candidate:scan(mostlyMissing)),.refused(.incompleteCoverage))
        var clicks=[Double?](repeating:0.1,count:a.count)
        for i in [285,1235,2185] { clicks[i]=1 }
        XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:scan(clicks),candidate:scan(clicks)),.refused(.insufficientVariation))
    }

    func testSharedClicksCannotOutvoteLocallyUncorrelatedBackground() throws {
        // Independent, low-variance background is genuinely shifted. One loud
        // simultaneous click in each search window used to make lag zero win.
        let cases: [(UInt32, Int, Int)] = [(123456, 37, 35), (9114, -29, 66), (77113, 122, 41)]
        for (seed, lag, offset) in cases {
            var state = seed
            let clean: [Double] = (0..<2500).map { _ in
                state = 1664525 &* state &+ 1013904223
                return 0.1 + 0.09 * Double(state) / 4294967296
            }
            var reference = clean
            var candidate = clean.indices.map { clean[($0 - lag + clean.count) % clean.count] }
            let good = try AudioSyncSuggestion.analyze(reference: scan(reference.map(Optional.some)),
                                                       candidate: scan(candidate.map(Optional.some)))
            guard case let .proposal(proposal) = good else { return XCTFail("Clean control: \(good)") }
            XCTAssertEqual(proposal.lagBins, lag)
            for start in [250, 1200, 2150] { reference[start + offset] = 1; candidate[start + offset] = 1 }
            XCTAssertEqual(try AudioSyncSuggestion.analyze(reference: scan(reference.map(Optional.some)),
                candidate: scan(candidate.map(Optional.some))), .refused(.weakEvidence))
        }
    }

    func testDroppedPeriodicAliasCannotAppearUnique() throws {
        let pattern = signal(19)
        let a: [Double?] = (0..<2500).map { $0%20<4 ? nil : pattern[$0%19] }
        // Lag 0 has 80 paired bins and r=1, while ±19 has 75 paired
        // bins and r=1. Dropping the latter from ranking invents uniqueness.
        XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:scan(a),candidate:scan(a)),.refused(.incompleteCoverage))
    }

    func testSparseAdmissionShortTailAndInvalidInputs() throws {
        let sparse=try scan([0,nil,0.5],start:42,trailing:5)
        XCTAssertEqual(sparse.bins,[0,nil,0.5])
        XCTAssertEqual(sparse.durationTicks,41)
        let id=UUID()
        func make(_ values: [HighlightSample],start: Int64=0,duration: Int64=36) throws -> AudioSyncScan {
            try AudioSyncScan(assetID:id,sourceStartTicks:start,durationTicks:duration,observations:values)
        }
        let invalidRows: [[HighlightSample]] = [
            [.init(time:0.01,audioRMS:0),.init(time:0.01,audioRMS:1)],
            [.init(time:0.019,audioRMS:0.4)],
            [.init(time:0.01,audioRMS:.nan)],
            [.init(time:0.01,audioRMS:1.1)],
            [.init(time:0.01,sceneActivity:0.5)],
            [.init(time:.infinity,audioRMS:0.5)],
            [.init(time:0.01,audioRMS:0.5,textEvidence:0.5)]
        ]
        for rows in invalidRows { XCTAssertThrowsError(try make(rows)) }
        XCTAssertThrowsError(try make([],start:.max))
        XCTAssertThrowsError(try make([],duration:180001))
        XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:sparse,candidate:sparse),.refused(.sameSource))
        XCTAssertEqual(try AudioSyncSuggestion.analyze(reference:sparse,candidate:make([])),.refused(.insufficientRange))
    }

    func testCancellationNeverReturnsSuggestion() async throws {
        let a = signal()
        let r = try scan(a.map(Optional.some)), c = try scan(a.map(Optional.some))
        let worker = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try AudioSyncSuggestion.analyze(reference:r,candidate:c)
        }
        do {
            _ = try await worker.value
            XCTFail("Cancelled work returned a result")
        } catch is CancellationError {}
    }

    func testSameRMSDoesNotProvePCMIdentity() {
        let a=signal(100)
        let x=a.flatMap { v in [v,-v,v,-v] }
        let y=a.flatMap { v in [v,v,-v,-v] }
        XCTAssertEqual(zip(x,y).reduce(0.0) { $0+$1.0*$1.1 },0,accuracy:1e-12)
        for i in a.indices {
            let u=x[(i*4)..<(i*4+4)],v=y[(i*4)..<(i*4+4)]
            XCTAssertEqual(u.reduce(0) { $0+$1*$1 },v.reduce(0) { $0+$1*$1 },accuracy:1e-12)
        }
    }
}
