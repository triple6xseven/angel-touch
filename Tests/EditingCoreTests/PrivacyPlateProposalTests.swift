// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PrivacyPlateProposalTests: XCTestCase {
    let size=EditingSize(width:1000,height:600)!
    let text=UnitRegion(x:0.23,y:0.37,width:0.25,height:0.09)!

    func testProposalOnlyIncludesGeometryAndRejectsUnreadableOrOrdinaryText() throws {
        let positive=try XCTUnwrap(PrivacyPlateEvidence.propose(text:"ZX 9274",confidence:0.92,textRegion:text,rawSize:size,orientation:.up))
        XCTAssertLessThan(positive.region.x,text.x)
        XCTAssertLessThan(positive.region.y,text.y)
        XCTAssertGreaterThan(positive.region.x+positive.region.width,text.x+text.width)
        XCTAssertGreaterThan(positive.region.y+positive.region.height,text.y+text.height)
        for negative in ["EXIT","20261229","1080P","4K","AB 1","ZX 9274?","ZX----9274","AB123456789012","АВ9274","SALE - 50%"] {
            XCTAssertNil(PrivacyPlateEvidence.propose(text:negative,confidence:0.99,textRegion:text,rawSize:size,orientation:.up),negative)
        }
        for confidence in [Double.nan,Double.infinity,0.74,1.1] {
            XCTAssertNil(PrivacyPlateEvidence.propose(text:"ZX 9274",confidence:confidence,textRegion:text,rawSize:size,orientation:.up))
        }
        let tiny=try XCTUnwrap(UnitRegion(x:0.1,y:0.1,width:0.05,height:0.01))
        XCTAssertNil(PrivacyPlateEvidence.propose(text:"ZX 9274",confidence:0.99,textRegion:tiny,rawSize:size,orientation:.up))
    }

    func testRawCardinalMappingAndClampedMargins() throws {
        let r=UnitRegion(x:0.1,y:0.3,width:0.2,height:0.1)!
        let expected:[(PrivacyPlateOrientation,[Double])]=[
            (.up,[0.1,0.3,0.2,0.1]),(.right,[0.3,0.7,0.1,0.2]),
            (.down,[0.7,0.6,0.2,0.1]),(.left,[0.6,0.1,0.1,0.2])
        ]
        for (orientation,coords) in expected {
            let actual=try XCTUnwrap(orientation.rawRegion(r))
            for (v,w) in zip([actual.x,actual.y,actual.width,actual.height],coords) {
                XCTAssertEqual(v,w,accuracy:1e-10)
            }
        }
        XCTAssertEqual(PrivacyPlateOrientation.cardinal(a:0,b:1,c:-1,d:0),.right)
        XCTAssertNil(PrivacyPlateOrientation.cardinal(a:-1,b:0,c:0,d:1))
        XCTAssertNil(PrivacyPlateOrientation.cardinal(a:0.7,b:0.7,c:-0.7,d:0.7))
        let portrait=EditingSize(width:600,height:1000)!
        let nearEdge=UnitRegion(x:0.74,y:0.91,width:0.25,height:0.08)!
        let mapped=try XCTUnwrap(PrivacyPlateEvidence.propose(text:"ZX9274",confidence:0.99,textRegion:nearEdge,rawSize:portrait,orientation:.right))
        XCTAssertEqual(mapped.region.x+mapped.region.width,1,accuracy:1e-10)
        XCTAssertEqual(mapped.region.y,0,accuracy:1e-10)
    }

    func testRankedDeduplicatesAndBoundsCandidates() throws {
        var proposals:[PrivacyPlateProposal]=[]
        for i in 0..<7 {
            let r=try XCTUnwrap(UnitRegion(x:0.08,y:0.01+Double(i)*0.14,width:0.20,height:0.06))
            proposals.append(try XCTUnwrap(PrivacyPlateEvidence.propose(text:"ZX9274",confidence:0.8+Double(i)*0.02,textRegion:r,rawSize:size,orientation:.up)))
        }
        let duplicate=PrivacyPlateProposal(region:proposals[6].region,confidence:0.76)
        XCTAssertEqual(PrivacyPlateEvidence.ranked(proposals+[duplicate]),Array(proposals.reversed().prefix(5)))
        XCTAssertEqual(PrivacyPlateEvidence.ranked(Array(repeating:duplicate,count:129)),[])
    }
}
