// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundConversionPlanTests: XCTestCase {
    private typealias Plan = SoundConversionPlan
    private typealias Format = Plan.Format

    private func plan(rate: Int = 48_000, channels: Int = 2, frames: Int64 = 480_000,
                      bytes: Int64 = 1_920_044, supported: Set<Format> = Set(Format.allCases)) throws -> Plan {
        try Plan(sampleRate: rate, channels: channels, frames: frames, sourceBytes: bytes, supported: supported)
    }

    private func rejects<T>(_ issue: Plan.Issue, _ expression: @autoclosure () throws -> T,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual($0 as? Plan.Issue, issue, file: file, line: line)
        }
    }

    func testOptionsKeepCodecBitDepthAndNativeRateIndependent() throws {
        let selection = try plan(rate: 44_100, channels: 1, frames: 441_000,
                                 supported: [.wavFloat32, .alac24, .aac96, .aac160])
        XCTAssertEqual(selection.sampleRate, 44_100)
        XCTAssertEqual(selection.channels, 1)
        XCTAssertEqual(selection.duration, 10)
        XCTAssertEqual(selection.formats, [.wavFloat32, .alac24, .aac96, .aac160])
        XCTAssertEqual(Format.allCases.compactMap(\.kbps), [96, 128, 160, 192, 256])
        XCTAssertEqual(Format.allCases.compactMap(\.bitDepth), [32, 16, 16, 24])
        XCTAssertEqual(Format.allCases.map(\.fileExtension),
                       ["wav", "wav", "m4a", "m4a", "m4a", "m4a", "m4a", "m4a", "m4a"])
        rejects(.unsupported, try plan(supported: []))
    }

    func testEstimateDistinguishesTargetRateFromAReferencePCMSize() throws {
        let p = try plan()
        XCTAssertGreaterThan(p.estimatedBytes(for: .wav16), 1_920_000)
        XCTAssertGreaterThan(p.estimatedBytes(for: .wavFloat32), 3_840_000)
        XCTAssertEqual(p.estimatedBytes(for: .alac16), 1_920_000)
        XCTAssertEqual(p.estimatedBytes(for: .alac24), 2_880_000)
        let aac = p.estimatedBytes(for: .aac128)
        XCTAssertTrue((160_000...172_000).contains(aac))
        XCTAssertEqual(try plan(channels: 1).estimatedBytes(for: .aac128), aac)
        XCTAssertLessThan(p.estimatedBytes(for: .aac96), aac)
        XCTAssertGreaterThan(p.estimatedBytes(for: .aac256), aac)
        XCTAssertEqual(p.estimatedSavingsPercent(for: .aac128),
                       100 * (1 - Double(aac) / Double(p.sourceBytes)), accuracy: 1e-8)
        XCTAssertLessThan(p.estimatedSavingsPercent(for: .wavFloat32), 0)
    }

    func testSourceAndOutputBoundariesAreCheckedBeforeArithmetic() throws {
        for rate in [Int.min, 0, 7_999, 192_001, Int.max] { rejects(.unsupported, try plan(rate: rate)) }
        for count in [Int.min, 0, 3, 8, Int.max] { rejects(.unsupported, try plan(channels: count)) }
        for count in [Int64.min, 0, Int64.max] { rejects(.unsupported, try plan(frames: count)) }
        rejects(.invalidSource, try plan(bytes: 0))
        rejects(.tooLarge, try plan(bytes: Int64.max))
        let limit = Plan.maximumFileBytes
        let big = try plan(frames: limit / 8, bytes: limit)
        XCTAssertFalse(big.formats.contains(.wavFloat32))
        XCTAssertTrue(big.formats.contains(.wav16))
        XCTAssertTrue(big.formats.contains(.aac128))
        rejects(.tooLarge, try plan(frames: limit / 8, supported: [.wavFloat32]))
        rejects(.tooLarge, try plan(rate: 192_000, frames: 192_000 * 7 * 86_400))
        XCTAssertNoThrow(try plan(rate: 8_000, channels: 1, frames: 1, bytes: 44))
    }

    func testReceiptRequiresVerifiedFramesChannelsAndActualBytes() throws {
        let p = try plan(supported: [.wav16, .aac128])
        func result(_ format: Format = .wav16, rate: Int = 48_000, channels: Int = 2,
                    frames: Int64 = 480_000, bytes: Int64 = 1_920_044) throws -> Plan.Output {
            try p.output(format: format, sampleRate: rate, channels: channels, frames: frames, bytes: bytes)
        }
        let output = try result()
        XCTAssertEqual(output.duration, 10)
        XCTAssertEqual(output.bytes, 1_920_044)
        XCTAssertEqual(output.format, .wav16)
        XCTAssertNil(output.measuredKbps)
        rejects(.verification, try result(.aac128, bytes: 159_873))
        rejects(.unsupported, try result(.aac96))
        rejects(.verification, try result(rate: 44_100))
        rejects(.verification, try result(channels: 1))
        rejects(.verification, try result(frames: 479_999))
        rejects(.verification, try result(frames: 480_001))
        rejects(.verification, try result(bytes: 1_920_000))
        rejects(.verification, try result(.aac128, bytes: 0))
        rejects(.tooLarge, try result(bytes: Plan.maximumFileBytes + 1))
    }

    func testAACRateUsesEncodedPacketsAndChecksPrimingPaddingAndContainer() throws {
        let p = try plan(frames: 48_000)
        func check(valid: Int64 = 48_000, priming: Int32 = 2_112, tail: Int32 = 64,
                   packetFrames: UInt32 = 1_024, packets: UInt64 = 49,
                   payload: UInt64 = 16_725, format: Format = .aac128) throws -> Plan.Output {
            let table = Plan.AACPackets(validFrames: valid, priming: priming, remainder: tail,
                                        framesPerPacket: packetFrames, count: packets, bytes: payload)
            return try p.output(format: format, sampleRate: 48_000, channels: 2, frames: 48_000,
                                bytes: 18_000, aac: table)
        }
        XCTAssertEqual(try XCTUnwrap(check().measuredKbps), 128, accuracy: 0.01)
        rejects(.verification, try check(valid: 47_999))
        rejects(.verification, try check(priming: -1))
        rejects(.verification, try check(tail: 63))
        rejects(.verification, try check(packetFrames: 0))
        rejects(.verification, try check(packets: UInt64.max))
        rejects(.verification, try check(payload: 0))
        rejects(.verification, try check(payload: 18_000))
        rejects(.verification, try check(format: .aac96))
        let mono = try plan(rate: 44_100, channels: 1, frames: 44_100)
        let table = Plan.AACPackets(validFrames: 44_100, priming: 2_112, remainder: 892,
                                    framesPerPacket: 1_024, count: 46, bytes: 12_817)
        let result = try mono.output(format: .aac96, sampleRate: 44_100, channels: 1, frames: 44_100,
                                     bytes: 17_207, aac: table)
        XCTAssertEqual(try XCTUnwrap(result.measuredKbps), 96, accuracy: 0.01)
    }

    func testPresentationWindowAccountsForPrimingAndClipsOnlyTheBoundaryPackets() throws {
        let p = try plan(frames: 100)
        func window(_ start: Double, frames: Int, lead: Int = 0, tail: Int = 0,
                    written: Int64 = 0) throws -> Range<Int> {
            try p.window(outputStart: start, rawFrames: frames, trimStart: lead, trimEnd: tail, written: written)
        }
        XCTAssertEqual(try window(-10, frames: 10, lead: 10), 0..<0)
        XCTAssertEqual(try window(-3, frames: 20, lead: 2, tail: 1), 5..<19)
        XCTAssertEqual(try window(14, frames: 100, written: 14), 0..<86)
        XCTAssertEqual(try window(100, frames: 8, written: 100), 0..<0)
        rejects(.verification, try window(1, frames: 10))
        rejects(.verification, try window(3, frames: 10, written: 4))
        rejects(.verification, try window(0, frames: 3, lead: 2, tail: 2))
        rejects(.verification, try window(0, frames: Int.max))
        rejects(.verification, try window(0, frames: 3, lead: Int.min))
        for value in [Double.infinity, -.infinity, .nan, Double(Int64.max)] {
            rejects(.verification, try window(value, frames: 8))
        }
    }

    func testIntegerSamplesUseExplicitDepthAndNeverNormalizeOrSilentlyClip() throws {
        for depth in [16, 24] {
            let unit: Int32 = 1 << (depth - 1)
            XCTAssertEqual(try Plan.integerSample(-1, bitDepth: depth), -unit)
            XCTAssertEqual(try Plan.integerSample(1, bitDepth: depth), unit - 1)
            XCTAssertEqual(try Plan.integerSample(0.5, bitDepth: depth), unit / 2)
            XCTAssertEqual(try Plan.integerSample(-0.5, bitDepth: depth), -unit / 2)
            for value: Float in [.nan, -.infinity, .infinity, -1.01, 1.01] {
                rejects(.unsupported, try Plan.integerSample(value, bitDepth: depth))
            }
        }
        rejects(.unsupported, try Plan.integerSample(0, bitDepth: Int.max))
        XCTAssertEqual(try Plan.integerSample(1 / Float(8_388_608), bitDepth: 24), 1)
        XCTAssertEqual(try Plan.integerSample(1 / Float(8_388_608), bitDepth: 16), 0)
    }
}
