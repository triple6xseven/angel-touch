import XCTest
import Foundation
import CryptoKit
import EditingCore
@testable import AudioSyncFixture

final class AudioSyncNativeTests:XCTestCase {
    private func levels(seed:UInt32) -> [Int16] {
        var x=seed
        return (0..<1600).map { _ in
            x=1664525 &* x &+ 1013904223
            return Int16(2*(2048+Int((x>>16)&8191)))
        }
    }

    // Diagnostic bipolar PCM, not music. 960 samples per bin at 48kHz,
    // exactly 20 cycles of ±level in each 20ms interval.
    private func wave(_ levels:[Int16]) -> Data {
        var d=Data()
        func ascii(_ s:String) { d.append(contentsOf:s.utf8) }
        func little<T:FixedWidthInteger>(_ x:T) {
            var value=x.littleEndian;withUnsafeBytes(of:&value){d.append(contentsOf:$0)}
        }
        let payload=UInt32(levels.count*960*2)
        ascii("RIFF");little(payload+36);ascii("WAVEfmt ");little(UInt32(16))
        little(UInt16(1));little(UInt16(1));little(UInt32(48000));little(UInt32(96000))
        little(UInt16(2));little(UInt16(16));ascii("data");little(payload)
        for level in levels {
            for i in 0..<960 { little(i%48<24 ? level : -level) }
        }
        return d
    }
    private func digest(_ d:Data) -> String { SHA256.hash(data:d).map{String(format:"%02x",$0)}.joined() }

    @MainActor
    func testNativePairTrimmedPlacementCancellationAndOrdinaryReplacement() async throws {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.appendingPathComponent("audio-sync-fixture-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:root) }
        let a=levels(seed:0x41544721),pad=levels(seed:0x00C0FFEE)
        let b=a.indices.map { j in (j>=37 ? a[j-37] : pad[j])/2+1024 }
        let x=wave(a),y=wave(b)
        XCTAssertEqual(digest(x),"9a40fb7175f7eb4205b2362fa0438853b4f13f630600bc83155f6538280522ba")
        XCTAssertEqual(digest(y),"2d27ec62d50c1f0e7f42358d630c34da2a2322b783f9e36b9fd9870d23780265")
        let u=root.appendingPathComponent("reference.wav"),v=root.appendingPathComponent("candidate.wav")
        try x.write(to:u);try y.write(to:v)
        let r=try await MediaPipeline.importFile(u)
        defer { try? MediaPipeline.discardUncommittedImport(r) }
        let c=try await MediaPipeline.importFile(v)
        defer { try? MediaPipeline.discardUncommittedImport(c) }
        XCTAssertEqual(r.durationTicks,19200);XCTAssertEqual(c.durationTicks,19200)
        let rc=Clip(assetID:r.id,sourceDurationTicks:19200,timelineStartTicks:1200)
        let cc=Clip(assetID:c.id,sourceDurationTicks:19200,timelineStartTicks:2400,track:1)
        let p=Project(assets:[r,c],clips:[rc,cc])
        let ctx=AudioSyncReview.Context(projectKey:"fixture",sequenceID:UUID(),workspaceEpoch:UUID(),revision:UUID(),requestID:UUID())
        let review=try AudioSyncReview(project:p,context:ctx,referenceID:rc.id,referenceRange:1200..<15600,
            candidateID:cc.id,candidateRange:1440..<15840)
        let result=try await AudioSyncNativeScan.analyze(review)
        guard case let .proposal(proposal)=result.suggestion else { return XCTFail("No native suggestion") }
        XCTAssertEqual(proposal.lagBins,17)
        XCTAssertEqual(result.referenceObservedBins,1200);XCTAssertEqual(result.candidateObservedBins,1200)
        XCTAssertEqual(try AudioSyncNativeScan.placement(result,project:p,context:ctx).proposedTimelineStart,756)
        XCTAssertTrue(AudioSyncNativeScan.isCurrent(result,project:p,context:ctx))
        let stagedA=try MediaPipeline.mediaURL(for:r),stagedB=try MediaPipeline.mediaURL(for:c)
        XCTAssertEqual(digest(try Data(contentsOf:stagedA)),digest(x))
        XCTAssertEqual(digest(try Data(contentsOf:stagedB)),digest(y))
        let rawA=try await AudioEvidence.beatSamples(url:stagedA,start:2.0,duration:0.06)
        let rawB=try await AudioEvidence.beatSamples(url:stagedB,start:2.4,duration:0.06)
        XCTAssertEqual(rawA.count,3);XCTAssertEqual(rawB.count,3)
        guard rawA.count==3,rawB.count==3 else { return XCTFail("Missing PCM bins") }
        for i in 0..<3 {
            XCTAssertEqual(try XCTUnwrap(rawA[i].audioRMS),Double(a[100+i])/32768,accuracy:1.0/32768)
            XCTAssertEqual(try XCTUnwrap(rawB[i].audioRMS),Double(b[120+i])/32768,accuracy:1.0/32768)
        }
        let cancelled=Task { @MainActor in
            withUnsafeCurrentTask{$0?.cancel()}
            return try await AudioSyncNativeScan.analyze(review)
        }
        do { _=try await cancelled.value;XCTFail("Cancelled work returned suggestion") }
        catch is CancellationError {}
        // Replacing A precisely before B reads invalidates the previously
        // captured pair even when A's bytes, path and length are identical.
        do {
            _=try await AudioSyncNativeScan.analyze(review,progress:{ event in
                if event.title=="Reading candidate audio" { try? x.write(to:stagedA,options:.atomic) }
            })
            XCTFail("Reference replacement during second scan was admitted")
        } catch AudioSyncNativeScan.Issue.sourceChanged {}
        XCTAssertFalse(AudioSyncNativeScan.isCurrent(result,project:p,context:ctx))
        XCTAssertThrowsError(try AudioSyncNativeScan.placement(result,project:p,context:ctx))
        XCTAssertEqual(digest(try Data(contentsOf:stagedA)),digest(x))
        XCTAssertEqual(digest(try Data(contentsOf:stagedB)),digest(y))
        let refreshed=try await AudioSyncNativeScan.analyze(review)
        XCTAssertTrue(AudioSyncNativeScan.isCurrent(refreshed,project:p,context:ctx))
        do {
            _=try await AudioSyncNativeScan.analyze(review,progress:{ event in
                if event.title=="Reading reference audio" { try? y.write(to:stagedB,options:.atomic) }
            })
            XCTFail("Candidate replacement during first scan was admitted")
        } catch AudioSyncNativeScan.Issue.sourceChanged {}
        XCTAssertFalse(AudioSyncNativeScan.isCurrent(refreshed,project:p,context:ctx))
        XCTAssertEqual(digest(try Data(contentsOf:stagedB)),digest(y))
        print("AUDIO_SYNC_NATIVE_V1 1200+1200 complete PCM bins, selected lag +17, placement 756, cancellation and both source replacements refused")
    }
}
