import Foundation
import XCTest
@testable import EditingCore

final class VisualLayoutTests: XCTestCase {
    // A literal from the original version-1 schema: no visualLayout keys.
    private let legacyJSON = """
    {
      "version": 1,
      "timescale": 600,
      "canvasWidth": 1080,
      "canvasHeight": 1920,
      "assets": [{
        "id": "00000000-0000-0000-0000-000000000001",
        "filename": "capture.mov",
        "kind": "video",
        "durationTicks": 1800
      }],
      "clips": [{
        "id": "00000000-0000-0000-0000-000000000002",
        "assetID": "00000000-0000-0000-0000-000000000001",
        "sourceStartTicks": 120,
        "sourceDurationTicks": 600,
        "timelineStartTicks": 30,
        "track": 0,
        "reversed": false
      }]
    }
    """

    private func fixture() throws -> Project {
        try JSONDecoder().decode(Project.self, from: Data(legacyJSON.utf8))
    }

    private func stack() throws -> ClipVisualLayout {
        let main = try XCTUnwrap(UnitRegion(x: 0.1, y: 0, width: 0.7, height: 1))
        let camera = try XCTUnwrap(UnitRegion(x: 0.75, y: 0.1, width: 0.25, height: 0.3))
        return try XCTUnwrap(ClipVisualLayout(primary: main, webcam: camera, cameraFraction: 0.24))
    }

    func testLegacyProjectStillOpensAndEncodesWithoutLayout() throws {
        let p = try fixture()
        try p.validate()
        XCTAssertNil(p.clips[0].visualLayout)
        let encoded = try JSONEncoder().encode(p)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(raw["version"] as? Int, 1)
        let clips = try XCTUnwrap(raw["clips"] as? [[String: Any]])
        XCTAssertNil(clips[0]["visualLayout"])
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: encoded), p)
    }

    func testDefaultAndBothLayoutsRoundTrip() throws {
        let crop = try XCTUnwrap(UnitRegion(x: 0.05, y: 0.25, width: 0.9, height: 0.5))
        let defaultLayout = try XCTUnwrap(ClipVisualLayout())
        XCTAssertEqual(defaultLayout.primary, .full)
        XCTAssertNil(defaultLayout.webcam)
        XCTAssertEqual(defaultLayout.cameraFraction, 0.30)
        for layout in [defaultLayout, try XCTUnwrap(ClipVisualLayout(primary: crop)), try stack()] {
            var p = try fixture()
            p.clips[0].visualLayout = layout
            try p.validate()
            let encoded = try JSONEncoder().encode(p)
            let decoded = try JSONDecoder().decode(Project.self, from: encoded)
            XCTAssertEqual(decoded, p)
            XCTAssertEqual(decoded.clips[0].visualLayout, layout)
        }
    }

    func testStrictRegionDecodeRejectsOutOfBoundsNonfiniteAndUnrepresentableRectangles() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Inf", negativeInfinity: "-Inf", nan: "NaN")
        let invalid = [
            #"{"x":0.8,"y":0,"width":0.3,"height":1}"#,
            #"{"x":0,"y":0.8,"width":1,"height":0.3}"#,
            #"{"x":-0.1,"y":0,"width":1,"height":1}"#,
            #"{"x":0,"y":0,"width":0,"height":1}"#,
            #"{"x":0,"y":0,"width":1,"height":-1}"#,
            #"{"x":0.8,"y":0,"width":1e-300,"height":1}"#,
            #"{"x":"NaN","y":0,"width":1,"height":1}"#,
            #"{"x":0,"y":0,"width":"+Inf","height":1}"#,
            #"{"x":0,"y":0,"width":1}"#,
        ]
        for json in invalid {
            XCTAssertThrowsError(try decoder.decode(UnitRegion.self, from: Data(json.utf8)), json)
        }
        let selected = try XCTUnwrap(UnitRegion(x: 0.4, y: 0.4, width: 0.2, height: 0.2))
        XCTAssertEqual(try decoder.decode(UnitRegion.self, from: JSONEncoder().encode(selected)), selected)
    }

    func testInvalidLayoutCannotBeConstructedOrDecoded() throws {
        for fraction in [-1, 0, 1, 2, Double.nan, Double.infinity] {
            XCTAssertNil(ClipVisualLayout(webcam: .full, cameraFraction: fraction))
            XCTAssertNil(ClipVisualLayout(cameraFraction: fraction))
        }
        let dec = JSONDecoder()
        dec.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Inf", negativeInfinity: "-Inf", nan: "NaN")
        for fraction in ["-0.01", "0", "1", "1.01", #""+Inf""#, #""NaN""#] {
            let json = """
            {"primary":{"x":0,"y":0,"width":1,"height":1},"cameraFraction":\(fraction)}
            """
            XCTAssertThrowsError(try dec.decode(ClipVisualLayout.self, from: Data(json.utf8)))
        }
        let corruptWebcam = """
        {"primary":{"x":0,"y":0,"width":1,"height":1},
         "webcam":{"x":0.9,"y":0,"width":0.2,"height":0.5},"cameraFraction":0.30}
        """
        XCTAssertThrowsError(try dec.decode(ClipVisualLayout.self, from: Data(corruptWebcam.utf8)))
        let corruptPrimary = """
        {"primary":{"x":0,"y":0,"width":0,"height":1},"cameraFraction":0.30}
        """
        XCTAssertThrowsError(try dec.decode(ClipVisualLayout.self, from: Data(corruptPrimary.utf8)))
    }

    func testLayoutDoesNotLeakIntoAudioAndMalformedProjectRejected() throws {
        var p = try fixture()
        p.clips[0].visualLayout = try stack()
        p.assets[0].kind = .image
        try p.validate() // Still images can use visual regions.
        let encoded = try JSONEncoder().encode(p)
        p.assets[0].kind = .audio
        XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .visualLayoutOnAudio) }
        XCTAssertThrowsError(try JSONEncoder().encode(p))

        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var assets = try XCTUnwrap(raw["assets"] as? [[String: Any]])
        assets[0]["kind"] = "audio"
        raw["assets"] = assets
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self,
            from: JSONSerialization.data(withJSONObject: raw)))
    }

    func testMalformedLayoutInOtherwiseValidProjectFailsDecode() throws {
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(legacyJSON.utf8)) as? [String: Any])
        var clips = try XCTUnwrap(raw["clips"] as? [[String: Any]])
        let malformed: [String: Any] = [
            "primary": ["x": 0, "y": 0, "width": 1, "height": 1],
            "webcam": ["x": 0, "y": 0, "width": 2, "height": 1],
            "cameraFraction": 0.30
        ]
        clips[0]["visualLayout"] = malformed
        raw["clips"] = clips
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self,
            from: JSONSerialization.data(withJSONObject: raw)))
    }

    func testSplitDuplicateTrimReverseKeepLayoutAndHistoryRestoresIt() throws {
        let initial = try fixture()
        let id = initial.clips[0].id
        let layout = try stack()
        var history = try ProjectHistory(initial)
        try history.edit { $0.clips[0].visualLayout = layout }
        history.undo()
        XCTAssertEqual(history.current, initial)
        history.redo()
        XCTAssertEqual(history.current.clips[0].visualLayout, layout)

        try history.edit {
            _ = try $0.split(clipID: id, atTimelineTick: 130)
            _ = try $0.duplicate(clipID: id)
            try $0.reverse(clipID: id)
            try $0.trim(clipID: id, sourceStartTicks: 121, sourceDurationTicks: 98)
        }
        XCTAssertEqual(history.current.clips.count, 3)
        XCTAssertTrue(history.current.clips.allSatisfy { $0.visualLayout == layout })
        try history.current.validate()
        history.undo()
        XCTAssertEqual(history.current.clips.count, 1)
        XCTAssertEqual(history.current.clips[0].visualLayout, layout)
    }
    func testFourZoneArchiveRejectsDowngradeAndRetainsLegacyLayouts() throws {
        var p = try fixture()
        let old = try stack()
        let legacy = try JSONSerialization.jsonObject(with:JSONEncoder().encode(old)) as? [String:Any]
        XCTAssertNil(legacy?["extraWindows"])
        let layout = try XCTUnwrap(ClipVisualLayout(primary:old.primary,webcam:old.webcam,
            cameraFraction:old.cameraFraction,extraWindows:[.full,old.primary]))
        XCTAssertEqual(layout.sourceRegions,[old.primary,old.webcam!,.full,old.primary])
        p.clips[0].visualLayout = layout
        let data = try JSONEncoder().encode(p)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(raw["version"] as? Int,Project.multiZoneFormatVersion)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:data),p)
        for version in [1,11,12] {
            raw["version"] = version
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self,from:JSONSerialization.data(withJSONObject:raw)))
        }
        let base = try fixture()
        // The entire layout is a value; ordinary history and copies must keep
        // all source rectangles instead of reverting to the old two windows.
        var history = try ProjectHistory(base)
        try history.edit { $0.clips[0].visualLayout = layout }
        history.undo()
        XCTAssertEqual(history.current,base)
        history.redo()
        XCTAssertEqual(history.current.clips[0].visualLayout,layout)
    }

    func testFourZoneBoundsAndExactPixelPartition() throws {
        XCTAssertNil(ClipVisualLayout(extraWindows:[.full]))
        XCTAssertNil(ClipVisualLayout(webcam:.full,extraWindows:[.full,.full,.full]))
        for count in 0...2 {
            let layout = try XCTUnwrap(ClipVisualLayout(webcam:.full,cameraFraction:0.31,
                extraWindows:Array(repeating:.full,count:count)))
            for width in [319,320,321] {
                let size = try XCTUnwrap(EditingSize(width:width,height:181))
                let layers = try XCTUnwrap(CompositionGeometry.stackedViews(layout:layout,canvasSize:size))
                XCTAssertEqual(layers.count,count+2)
                let upper = layers.dropLast()
                var end = 0
                for cell in upper {
                    let start = Int((cell.destination.x*Double(width)).rounded())
                    XCTAssertEqual(start,end)
                    let pixels = Int((cell.destination.width*Double(width)).rounded())
                    XCTAssertGreaterThan(pixels,0)
                    end += pixels
                    XCTAssertEqual(cell.destination.height*181,56,accuracy:1e-8)
                }
                XCTAssertEqual(end,width)
                XCTAssertEqual(layers.last!.destination.y*181,56,accuracy:1e-8)
                XCTAssertEqual((layers.last!.destination.y+layers.last!.destination.height)*181,181,accuracy:1e-8)
            }
        }
        let four = try XCTUnwrap(ClipVisualLayout(webcam:.full,extraWindows:[.full,.full]))
        XCTAssertNil(CompositionGeometry.stackedViews(layout:four,canvasSize:try XCTUnwrap(EditingSize(width:2,height:180))))
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(four)) as? [String:Any])
        let region = try XCTUnwrap(raw["webcam"])
        for bad in [[],[region,region,region]] {
            raw["extraWindows"] = bad
            XCTAssertThrowsError(try JSONDecoder().decode(ClipVisualLayout.self,from:JSONSerialization.data(withJSONObject:raw)))
        }
    }

    func testUpperWindowReorderAndRemovalPreserveExactSourceAndUndo() throws {
        let old = try stack()
        let other = try XCTUnwrap(UnitRegion(x: 0.13, y: 0.17, width: 0.23, height: 0.29))
        let last = try XCTUnwrap(UnitRegion(x: 0.61, y: 0.21, width: 0.17, height: 0.19))
        let layout = try XCTUnwrap(ClipVisualLayout(primary: old.primary, webcam: old.webcam,
            cameraFraction: old.cameraFraction, extraWindows: [other,last]))
        for from in 0..<3 {
            for to in 0..<3 where from != to {
                let moved = try XCTUnwrap(layout.movingUpperWindow(from: from,to: to))
                var expected = layout.upperWindows
                let region = expected.remove(at: from)
                expected.insert(region,at: to)
                XCTAssertEqual(moved.upperWindows,expected)
                XCTAssertEqual(moved.primary,layout.primary)
                XCTAssertEqual(moved.cameraFraction,layout.cameraFraction)
                XCTAssertEqual(moved.movingUpperWindow(from: to,to: from),layout)
                XCTAssertEqual(try JSONDecoder().decode(ClipVisualLayout.self,from: JSONEncoder().encode(moved)),moved)
            }
        }
        let removed = try XCTUnwrap(layout.removingUpperWindow(at:0))
        XCTAssertEqual(removed.upperWindows,[other,last])
        XCTAssertEqual(removed.primary,layout.primary)
        let singleUpper = try XCTUnwrap(removed.removingUpperWindow(at:1))
        XCTAssertEqual(singleUpper.upperWindows,[other])
        XCTAssertNil(singleUpper.removingUpperWindow(at:0))
        XCTAssertNil(layout.movingUpperWindow(from:-1,to:0))
        XCTAssertNil(layout.movingUpperWindow(from:0,to:3))
        XCTAssertNil(layout.movingUpperWindow(from:1,to:1))
        XCTAssertNil(layout.removingUpperWindow(at:3))
        var project = try fixture()
        project.clips[0].visualLayout = layout
        var history = try ProjectHistory(project)
        try history.edit { $0.clips[0].visualLayout = removed }
        history.undo()
        XCTAssertEqual(history.current,project)
        history.redo()
        XCTAssertEqual(history.current.clips[0].visualLayout,removed)
    }

}
