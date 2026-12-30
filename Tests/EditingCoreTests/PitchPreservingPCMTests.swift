// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PitchPreservingPCMTests: XCTestCase {
    let sourceID = UUID()

    private func signal(_ range: Range<Int64>, frequency: Double = 440,
                        asymmetric: Bool = false) -> [Float] {
        range.flatMap { frame -> [Float] in
            let t = Double(frame)/48_000
            let envelope = asymmetric ? (frame < 47_889 ? 0.2 + 0.1*sin(t*9.1) : 0.08) : 0.35
            let l = Float(envelope * sin(2 * .pi * frequency * t + (asymmetric ? 0.025*sin(t*75) : 0)))
            // Different right channel and a distinct final marker; no symmetric
            // signal or pure sine alone can conceal a shifted join.
            let r: Float
            if asymmetric && frame >= 47_889 { r = 0.65 }
            else if asymmetric && (18_720..<18_880).contains(frame) { r = 0.75 }
            else if asymmetric && (19_680..<19_840).contains(frame) { r = -0.75 }
            else { r = Float(envelope * cos(2 * .pi * frequency * t)) }
            return [l,r]
        }
    }
    private func render(_ region: PitchPCMIsland, size: Int, maximumInputMagnitude: Float = 1,
                        read: (Range<Int64>) throws -> [Float]) throws -> [Float] {
        var stream = try PitchPreservingPCMStream(island: region, maximumInputMagnitude: maximumInputMagnitude)
        var samples: [Float] = []
        while !stream.isComplete {
            let block = try stream.renderNext(maxFrames:size,read:read)
            XCTAssertFalse(block.isEmpty)
            samples += block
        }
        XCTAssertEqual(samples.count,region.timeline.count*2)
        XCTAssertEqual(try stream.renderNext(maxFrames:size,read:read),[])
        return samples
    }
    private func power(_ stereo: [Float], frequency: Double, range: Range<Int>) -> Double {
        var real = 0.0, imag = 0.0
        for i in range {
            let angle = Double(i)*frequency*2 * .pi/48_000
            let sample = Double(stereo[i*2])
            real += sample*cos(angle); imag += sample*sin(angle)
        }
        return real*real+imag*imag
    }
    func testPitchRemains440AtHalfAndDoubleSpeed() throws {
        for frames in [12_000,24_000,96_000,192_000] {
            let region = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<48_000,
                timeline:0..<Int64(frames)))
            let output = try render(region,size:1024){ self.signal($0) }
            let interval = 2_500..<min(23_000,frames-1920)
            let wanted = power(output,frequency:440,range:interval)
            XCTAssertGreaterThan(wanted,100*max(1,power(output,frequency:220,range:interval)))
            XCTAssertGreaterThan(wanted,100*max(1,power(output,frequency:880,range:interval)))
            let values = output[(interval.lowerBound*2)..<(interval.upperBound*2)]
            let rms = sqrt(values.reduce(0.0){$0+Double($1)*Double($1)}/Double(values.count))
            XCTAssertEqual(rms,0.35/sqrt(2),accuracy:0.03)
        }
    }
    func testNoOpSplitAndTechnicalBlockSizesDoNotResetPhase() throws {
        let region = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<48_000,timeline:100..<96_100))
        let left = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<19_200,timeline:100..<38_500))
        let right = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:19_200..<48_000,timeline:38_500..<96_100))
        let islands = PitchPCMIsland.coalesce([left,right])
        XCTAssertEqual(islands,[region])
        let read: (Range<Int64>) -> [Float] = { self.signal($0,asymmetric:true) }
        let unsplit = try render(region,size:512,read:read)
        let split = try render(try XCTUnwrap(islands.first),size:1024,read:read)
        XCTAssertEqual(unsplit,split)
        // The two asymmetric markers survive in the intended seam region.
        // Their equality across technical blocks is exact; their individual
        // timestamps may move within the window and are not sample-exact edits.
        let seam = stride(from: 35_500*2+1, to: 41_300*2, by: 2).map { unsplit[$0] }
        XCTAssertGreaterThan(seam.max() ?? 0,0.35)
        XCTAssertLessThan(seam.min() ?? 0,-0.35)
        XCTAssertEqual(Array(unsplit.suffix(222)),read(47_889..<48_000))
    }
    func testOddAuthoredLengthAndBoundedSourceReads() throws {
        let region = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:13..<48_013,timeline:15..<74_236))
        var maximum=0
        let output = try render(region,size:1739){ r in
            XCTAssertGreaterThanOrEqual(r.lowerBound,13); XCTAssertLessThanOrEqual(r.upperBound,48_013)
            maximum=max(maximum,r.count); return self.signal(r,asymmetric:true)
        }
        XCTAssertEqual(output.count,74_221*2)
        XCTAssertLessThanOrEqual(maximum,PitchPreservingPCMStream.maximumReadFrames)
        XCTAssertTrue(output.allSatisfy(\.isFinite))
        XCTAssertEqual(Array(output.suffix(2)),signal(48_012..<48_013,asymmetric:true))
    }
    func testCoalescingRefusesChangedRateGainAndGaps() throws {
        let a = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<24_000,timeline:0..<48_000))
        for b in [
            PitchPCMIsland(assetID:sourceID,source:24_000..<48_000,timeline:48_000..<72_000),
            PitchPCMIsland(assetID:sourceID,source:24_000..<48_000,timeline:48_000..<96_000,gain:0.5),
            PitchPCMIsland(assetID:sourceID,source:24_000..<48_000,timeline:48_001..<96_001),
            PitchPCMIsland(assetID:UUID(),source:24_000..<48_000,timeline:48_000..<96_000)
        ] {
            XCTAssertEqual(PitchPCMIsland.coalesce([a,try XCTUnwrap(b)]).count,2)
        }
    }
    func testUnityShortIslandAndFailureCannotResume() throws {
        let tiny = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:10..<15,timeline:20..<25,gain:0.5))
        XCTAssertEqual(try render(tiny,size:2){self.signal($0)},signal(10..<15).map{$0*0.5})
        let short = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<1000,timeline:0..<2000))
        XCTAssertThrowsError(try PitchPreservingPCMStream(island:short))
        let region = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<48_000,timeline:0..<96_000))
        var stream = try PitchPreservingPCMStream(island:region)
        _ = try stream.renderNext(maxFrames:512){self.signal($0)}
        XCTAssertThrowsError(try stream.renderNext(maxFrames:1024){ _ in [] })
        XCTAssertThrowsError(try stream.renderNext(maxFrames:512){self.signal($0) }) {
            XCTAssertEqual($0 as? PitchPreservingPCMStream.Failure,.invalidState)
        }
    }
    func testNative16kSourceThroughCanonicalClockAndPitchIsland() throws {
        let span = try XCTUnwrap(DeterministicPCMSpan(source:0..<32_000,sourceSupport:0..<32_000,
            timeline:0..<96_000,sampleRate:16_000,channels:1))
        let canonical = DeterministicPCMRenderer(span:span)
        let region = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<96_000,timeline:0..<192_000))
        var maximumNativeRead = 0
        let actual = try render(region,size:1024) { requested in
            try canonical.render(requested) { r in
                maximumNativeRead = max(maximumNativeRead,r.count)
                return r.map { i in
                    let hz = i >= 29_600 ? 990.0 : 440.0
                    return Float(0.35*sin(2 * .pi * hz * Double(i)/16_000))
                }
            }
        }
        XCTAssertEqual(actual.count,384_000)
        XCTAssertLessThanOrEqual(maximumNativeRead,1100)
        XCTAssertGreaterThan(power(actual,frequency:440,range:30_000..<52_000),
            100*max(1,power(actual,frequency:220,range:30_000..<52_000)))
        XCTAssertGreaterThan(power(actual,frequency:990,range:181_000..<190_000),
            100*max(1,power(actual,frequency:495,range:181_000..<190_000)))
        let expected = try canonical.render(95_900..<96_000) { r in
            r.map { Float(0.35*sin(2 * .pi * 990 * Double($0)/16_000)) }
        }
        XCTAssertEqual(Array(actual.suffix(200)),expected)
    }

    func testNativeWitnessExactGappedFixtureAndTerminalMarker() throws {
        // Match the exact quantized DebugAudioMixSmoke source, including the
        // internal quiet interval and independent 660/990 Hz tail marker.
        let source: (Range<Int64>) -> [Float] = { range in
            range.map { i in
                let t = Double(i)/16_000
                let gain = (1.45..<1.60).contains(t) ? 0.0 : (i < 16_000 ? 0.1 : 0.32)
                let hz = t >= 1.88 ? 990.0 : (t >= 1.65 ? 660.0 : 440.0)
                return Float(Int16((sin(t*2*Double.pi*hz)*gain*Double(Int16.max)).rounded()))/32768
            }
        }
        let a = try XCTUnwrap(DeterministicPCMSpan(source:0..<32_000,sourceSupport:0..<32_000,
            timeline:0..<96_000,sampleRate:16_000,channels:1))
        let b = try XCTUnwrap(DeterministicPCMSpan(source:0..<16_000,sourceSupport:0..<16_000,
            timeline:0..<48_000,sampleRate:16_000,channels:1))
        let ia = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<96_000,timeline:19_200..<67_200))
        let ib = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<48_000,timeline:96_000..<192_000))
        let canonical = [DeterministicPCMRenderer(span:a),DeterministicPCMRenderer(span:b)]
        let islands = [ia,ib]
        var streams = try islands.map { try PitchPreservingPCMStream(island:$0) }
        var mixed = [Float](repeating:0,count:480_000), maxRead = 0
        for cursor in stride(from:0,to:240_000,by:4096) {
            for index in islands.indices {
                let lo = max(Int64(cursor),islands[index].timeline.lowerBound)
                let hi = min(Int64(cursor+4096),islands[index].timeline.upperBound)
                guard hi > lo else { continue }
                XCTAssertEqual(streams[index].emittedFrames,lo-islands[index].timeline.lowerBound)
                let out = try streams[index].renderNext(maxFrames:Int(hi-lo)) { r in
                    try canonical[index].render(r) { native in
                        maxRead = max(maxRead,native.count)
                        return source(native)
                    }
                }
                mixed.replaceSubrange(Int(lo)*2..<Int(hi)*2,with:out)
            }
        }
        XCTAssertTrue(streams.allSatisfy(\.isComplete))
        XCTAssertLessThanOrEqual(maxRead,1100)
        for span in [28_800..<48_000,115_200..<134_400,187_200..<191_760] {
            XCTAssertGreaterThan(power(mixed,frequency:440,range:span),
                100*max(1,power(mixed,frequency:220,range:span),power(mixed,frequency:880,range:span)))
        }
        XCTAssertGreaterThan(power(mixed,frequency:990,range:65_280..<66_960),
            10*max(1,power(mixed,frequency:660,range:65_280..<66_960)))
        for span in [0..<19_200,67_200..<96_000,192_000..<240_000] {
            XCTAssertTrue(mixed[span.lowerBound*2..<span.upperBound*2].allSatisfy { $0 == 0 })
        }
    }

    func testCanonicalResamplerHeadroomDoesNotRejectValidNativePCM() throws {
        // A legal full-scale bipolar step has Gibbs overshoot after finite
        // bandlimited reconstruction. It is not corrupt source PCM.
        let span = try XCTUnwrap(DeterministicPCMSpan(source:0..<16_000,
            sourceSupport:0..<16_000,timeline:0..<48_000,sampleRate:16_000,channels:1))
        let canonical = DeterministicPCMRenderer(span:span)
        let native: (Range<Int64>) -> [Float] = { range in
            range.map { $0 < 8_000 ? -0.98 : 0.98 }
        }
        let edge = try canonical.render(23_900..<24_100,read:native)
        XCTAssertGreaterThan(edge.map { abs($0) }.max() ?? 0,1.05)
        let region = try XCTUnwrap(PitchPCMIsland(assetID:sourceID,source:0..<48_000,timeline:0..<96_000))
        XCTAssertGreaterThan(canonical.maximumOutputMagnitude, 1)
        XCTAssertLessThanOrEqual(edge.map { abs($0) }.max() ?? 0, canonical.maximumOutputMagnitude)
        let output = try render(region,size:1024,maximumInputMagnitude:canonical.maximumOutputMagnitude) { range in
            try canonical.render(range,read:native)
        }
        XCTAssertEqual(output.count,192_000)
        XCTAssertTrue(output.allSatisfy(\.isFinite))
        let peak = output.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak,1.05)
        XCTAssertLessThanOrEqual(peak,canonical.maximumOutputMagnitude)
        print("Canonical step peak: \(edge.map { abs($0) }.max() ?? 0), stretched peak: \(peak), derived limit: \(canonical.maximumOutputMagnitude)")
        // The intermediate is not a lossy limiter; saturate once only when
        // combining all active lanes into a final encoder-bound sample.
        var stream = try PitchPreservingPCMStream(island:region,maximumInputMagnitude:canonical.maximumOutputMagnitude)
        XCTAssertThrowsError(try stream.renderNext(maxFrames:1024) { range in
            [Float](repeating:.infinity,count:range.count*2)
        }) { XCTAssertEqual($0 as? PitchPreservingPCMStream.Failure,.invalidSample) }
        var over = try PitchPreservingPCMStream(island:region,maximumInputMagnitude:canonical.maximumOutputMagnitude)
        XCTAssertThrowsError(try over.renderNext(maxFrames:1024) { range in
            [Float](repeating:canonical.maximumOutputMagnitude.nextUp,count:range.count*2)
        }) { XCTAssertEqual($0 as? PitchPreservingPCMStream.Failure,.invalidSample) }
        XCTAssertThrowsError(try PitchPreservingPCMStream(island:region,maximumInputMagnitude:9))
        XCTAssertThrowsError(try canonical.render(0..<8) { range in
            [Float](repeating:1.01,count:range.count)
        }) { XCTAssertEqual($0 as? DeterministicPCMRenderer.Failure,.invalidSample) }
    }

}
