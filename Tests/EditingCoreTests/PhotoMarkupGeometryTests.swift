import XCTest
@testable import EditingCore

final class PhotoMarkupGeometryTests: XCTestCase {
    func testAllCardinalMirrorMappingsAgreeWithPhotoCrop() throws {
        for turns in 0...3 {
            for mirror in [false, true] {
                var edit = PhotoEdit()
                edit.crop = .free
                edit.setUprightFreeCrop(try XCTUnwrap(UnitRegion(x: 0.12, y: 0.18, width: 0.62, height: 0.70)))
                edit.quarterTurns = turns; edit.mirrored = mirror
                let g = try XCTUnwrap(PhotoMarkupGeometry(edit: edit, width: 300, height: 190))
                for u in [0.1, 0.5, 0.9] {
                    for v in [0.1, 0.5, 0.9] {
                        let x = u * Double(g.crop.width), y = v * Double(g.crop.height)
                        let actual = try XCTUnwrap(g.sourcePoint(x: x, y: y))
                        let reference = try XCTUnwrap(edit.sourcePoint(x: u, y: v, width: 300, height: 190))
                        XCTAssertEqual(actual.x, reference.x, accuracy: 1e-10)
                        XCTAssertEqual(actual.y, reference.y, accuracy: 1e-10)
                        let back = g.outputPoint(actual)
                        XCTAssertEqual(back.x, x, accuracy: 1e-8)
                        XCTAssertEqual(back.y, y, accuracy: 1e-8)
                    }
                }
                XCTAssertNil(g.sourcePoint(x: -1, y: 5))
                XCTAssertNil(g.sourcePoint(x: 1, y: Double(g.crop.height) + 1))
            }
        }
    }

    func testAsymmetricMarkSurvivesRotateAndMirror() throws {
        var edit = PhotoEdit()
        edit.quarterTurns = 1; edit.mirrored = true
        let g = try XCTUnwrap(PhotoMarkupGeometry(edit: edit, width: 300, height: 190))
        let point = try XCTUnwrap(MarkupPoint(x: 0.2, y: 0.7))
        let output = g.outputPoint(point)
        XCTAssertEqual(output.x, 133, accuracy: 1e-8)
        XCTAssertEqual(output.y, 60, accuracy: 1e-8)
    }
}
