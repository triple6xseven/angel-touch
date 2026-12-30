// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PrivacyTrackingPlanTests:XCTestCase {
    func testMiddleAnchorProducesTwoOrderedDirectionsAndCompleteCoverage() throws {
        let p=try XCTUnwrap(PrivacyTrackingPlan(sourceStart:1000,duration:1200,anchorOffset:623))
        XCTAssertEqual(p.anchor,1623)
        XCTAssertEqual(p.backward,[1523,1423,1323,1223,1123,1023,1000])
        XCTAssertEqual(p.forward,[1723,1823,1923,2023,2123,2199])
        XCTAssertTrue(p.permitsRepeatedFrame(at:1000,backwards:true))
        XCTAssertTrue(p.permitsRepeatedFrame(at:2199,backwards:false))
        XCTAssertFalse(p.permitsRepeatedFrame(at:1023,backwards:true))
        XCTAssertFalse(p.permitsRepeatedFrame(at:1723,backwards:false))
        let sorted=Array(p.backward.reversed())+[p.anchor]+p.forward+[p.end]
        XCTAssertEqual(sorted.first,p.start);XCTAssertEqual(sorted.last,p.end)
        XCTAssertTrue(zip(sorted,sorted.dropFirst()).allSatisfy{ $0.1>$0.0 && $0.1-$0.0<=PrivacyMask.maximumGapTicks })
    }

    func testFiveMinuteTrackRoundTripsAndRetainsCoverageAtOriginalCadence() throws {
        let duration=PrivacyTrackingPlan.maximumDuration
        let p=try XCTUnwrap(PrivacyTrackingPlan(sourceStart:245,duration:duration,anchorOffset:79_321))
        let ticks=Array(p.backward.reversed())+[p.anchor]+p.forward+[p.end]
        let region=try XCTUnwrap(UnitRegion(x:0.1,y:0.1,width:0.2,height:0.2))
        let other=try XCTUnwrap(UnitRegion(x:0.2,y:0.2,width:0.2,height:0.2))
        let samples=ticks.enumerated().map { PrivacyMask.Sample(tick:$0.element,region:$0.offset.isMultiple(of:2) ? region:other) }
        XCTAssertGreaterThan(samples.count,302)
        let mask=try XCTUnwrap(PrivacyMask(style:.cover,region:region,samples:samples))
        let encoded=try JSONEncoder().encode(mask)
        XCTAssertLessThan(encoded.count,300_000)
        let decoded=try JSONDecoder().decode(PrivacyMask.self,from:encoded)
        XCTAssertEqual(decoded,mask)
        XCTAssertEqual(decoded.restyled(.blur).samples,samples)
        XCTAssertEqual(decoded.restyled(.blur).style,.blur)
        XCTAssertTrue(decoded.covers(start:p.start,end:p.end,assetEnd:p.end))
        XCTAssertFalse(decoded.covers(start:p.start,end:p.end+1,assetEnd:p.end+1))
        XCTAssertNotNil(decoded.region(at:Double(p.end)-50))
        XCTAssertNil(PrivacyMask(style:.cover,region:region,samples:Array(repeating:samples[0],count:PrivacyMask.maximumSamples+1)))
    }

    func testLegacyObservationBoundaryPreservesEditableProject() throws {
        let r=try XCTUnwrap(UnitRegion(x:0.1,y:0.1,width:0.2,height:0.2))
        for count in [302,303] {
            let samples=(0..<count).map {PrivacyMask.Sample(tick:Int64($0)*100,region:r)}
            let asset=MediaAsset(filename:"legacy-boundary.mov",kind:.video,durationTicks:Int64(count-1)*100)
            let clip=Clip(assetID:asset.id,sourceDurationTicks:asset.durationTicks)
            var project=Project(assets:[asset],clips:[clip])
            let mask=try XCTUnwrap(PrivacyMask(style:.cover,region:r,samples:samples))
            XCTAssertEqual(mask.exceedsLegacySampleLimit,count==303)
            try project.setPrivacyMask(clipID:clip.id,mask:mask)
            let data=try JSONEncoder().encode(project)
            let restored=try JSONDecoder().decode(Project.self,from:data)
            XCTAssertEqual(restored,project)
            XCTAssertEqual(restored.clips[0].privacyMask?.samples.count,count)
        }
    }

    func testBoundariesAndOverflow() throws {
        for d in [Int64(120),121,600,18000,18001,36000,180000] {
            for a in [0,1,d/2,d-2,d-1] {
                let p=try XCTUnwrap(PrivacyTrackingPlan(sourceStart:37,duration:d,anchorOffset:a))
                let ticks=Array(p.backward.reversed())+[p.anchor]+p.forward+[p.end]
                XCTAssertEqual(ticks.first,37);XCTAssertEqual(ticks.last,37+d)
                XCTAssertEqual(Set(ticks).count,ticks.count)
                XCTAssertLessThanOrEqual(ticks.count,PrivacyMask.maximumSamples)
                XCTAssertTrue(zip(ticks,ticks.dropFirst()).allSatisfy{ $0.1>$0.0 && $0.1-$0.0<=PrivacyMask.maximumGapTicks })
            }
        }
        for d in [-1,0,119,180001,Int64.max] {
            XCTAssertNil(PrivacyTrackingPlan(sourceStart:0,duration:d,anchorOffset:0))
        }
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:-1,duration:120,anchorOffset:0))
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:Int64.max-10,duration:120,anchorOffset:0))
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:0,duration:120,anchorOffset:-1))
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:0,duration:120,anchorOffset:120))
    }
}
