// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DirectorDiscontinuityPolicyTests: XCTestCase {
    func testMissingNeighborsAreUnknownNotConfirmedQuiet() {
        typealias D=DirectorDiscontinuityPolicy.Disposition
        func classify(_ left:Double?,_ right:Double?) -> D {
            DirectorDiscontinuityPolicy.classify(activity:0.50,broadJump:true,earlierActivity:left,followingActivity:right)
        }
        XCTAssertEqual(classify(nil,nil),.unknown)
        XCTAssertEqual(classify(0,nil),.unknown)
        XCTAssertEqual(classify(nil,0),.unknown)
        XCTAssertEqual(classify(0,0),.bracketedDiscontinuity)
        XCTAssertEqual(classify(0.099,0.099),.bracketedDiscontinuity)
        XCTAssertEqual(classify(nil,0.10),.motion(0.50))
        XCTAssertEqual(classify(0.10,nil),.motion(0.50))
        XCTAssertEqual(classify(.nan,0),.unknown)
        XCTAssertEqual(classify(0,.infinity),.unknown)
        XCTAssertNil(classify(nil,0).motion)
        XCTAssertNil(classify(0,0).motion)
        XCTAssertEqual(DirectorDiscontinuityPolicy.classify(activity:0.04,broadJump:false,earlierActivity:nil,followingActivity:nil),.motion(0.04))
    }

    func testSequenceBracketsRequireBothWitnessesAndPreserveMotionPolicy() {
        typealias D=DirectorDiscontinuityPolicy.Disposition
        // The native collector emits pending differences in order and carries
        // only accepted motion forward. nil means a missing measurement;
        // a real decoder gap closes this sequence and starts a fresh one.
        func scan(_ raw:[Double?])->[D] {
            var previous:Double?=nil,result:[D]=[]
            for i in raw.indices {
                let current=raw[i]
                let next=i+1<raw.count ? raw[i+1]:nil
                let output=DirectorDiscontinuityPolicy.classify(activity:current,broadJump:current.map{$0>=0.24} ?? false,
                    earlierActivity:previous,followingActivity:next)
                result.append(output);previous=output.motion
            }
            return result
        }
        XCTAssertEqual(scan([nil,0.5]),[.unknown,.unknown])
        XCTAssertEqual(scan([nil,0,0.5]),[.unknown,.motion(0),.unknown])
        XCTAssertEqual(scan([nil,0.5,0]),[.unknown,.unknown,.motion(0)])
        XCTAssertEqual(scan([nil,0,0.5,0]),[.unknown,.motion(0),.bracketedDiscontinuity,.motion(0)])
        XCTAssertEqual(scan([nil,0,0.5,0.5]),[.unknown,.motion(0),.motion(0.5),.motion(0.5)])
        XCTAssertEqual(scan([nil,0,0.5,nil,0]),[.unknown,.motion(0),.unknown,.unknown,.motion(0)])
        // Exhaust the bounded representative triple set for the *old* motion
        // rule. Only bracket admission changes, not accepted motion values.
        for left in [nil,0,0.099,0.10,0.5] as [Double?] {
            for right in [nil,0,0.099,0.10,0.5] as [Double?] {
                let oldMotion:Double?=(left ?? 0)<0.10 && (right ?? 0)<0.10 ? nil:0.5
                let new=DirectorDiscontinuityPolicy.classify(activity:0.5,broadJump:true,earlierActivity:left,followingActivity:right)
                XCTAssertEqual(new.motion,oldMotion)
            }
        }
    }
}
