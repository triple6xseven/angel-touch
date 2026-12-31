import XCTest
@testable import EditingCore

final class PhotoMultiTouchCropTests: XCTestCase {
    typealias Contact = PhotoEdit.CropContactDelta
    func testFourCornersShareEdgesAndAreOrderIndependent() {
        let contacts: [Contact] = [
            .init(handle: .topLeft, dx: 0.1, dy: 0.2),
            .init(handle: .topRight, dx: -0.1, dy: 0.1),
            .init(handle: .bottomLeft, dx: 0.2, dy: -0.1),
            .init(handle: .bottomRight, dx: -0.2, dy: -0.2)
        ]
        for a in 0..<4 {
            for b in 0..<4 where a != b {
                for c in 0..<4 where c != a && c != b {
                    let d = 6 - a - b - c
                    var edit = PhotoEdit()
                    edit.adjustCrop(contacts: [contacts[a], contacts[b], contacts[c], contacts[d]], width: 400, height: 200)
                    XCTAssertEqual(edit.cropRect(width: 400, height: 200), PixelRect(x: 60, y: 30, width: 280, height: 140))
                }
            }
        }
    }
    func testSingleCornerMatchesExistingBehaviorAndNoopPreservesRecipe() {
        var before = PhotoEdit(); before.quarterTurns = 1; before.mirrored = true
        for handle in PhotoEdit.CropHandle.allCases {
            var a = before, b = before
            a.adjustCrop(handle, dx: 0.15, dy: 0.12, width: 400, height: 200)
            b.adjustCrop(contacts: [.init(handle: handle, dx: 0.15, dy: 0.12)], width: 400, height: 200)
            XCTAssertEqual(a, b)
        }
        var same = before
        same.adjustCrop(contacts: [.init(handle: .topLeft, dx: 0, dy: 0), .init(handle: .bottomRight, dx: 0, dy: 0)], width: 400, height: 200)
        XCTAssertEqual(before, same)
    }
    func testCrossedCornersClampAndDoNotFlip() throws {
        for turns in 0..<4 {
            for mirror in [false, true] {
                var edit = PhotoEdit(); edit.quarterTurns = turns; edit.mirrored = mirror
                edit.adjustCrop(contacts: [.init(handle: .topLeft, dx: 1, dy: 1), .init(handle: .bottomRight, dx: -1, dy: -1)], width: 400, height: 200)
                let rect = try XCTUnwrap(edit.cropRect(width: 400, height: 200))
                XCTAssertEqual(rect.width, 1); XCTAssertEqual(rect.height, 1)
                XCTAssertEqual(edit.quarterTurns, turns); XCTAssertEqual(edit.mirrored, mirror)
            }
        }
    }
    func testDuplicateOrMixedMoveAdmissionIsRejected() {
        let original = PhotoEdit()
        for contacts: [Contact] in [
            [.init(handle: .topLeft, dx: 0.3, dy: 0.3), .init(handle: .topLeft, dx: 0.1, dy: 0.1)],
            [.init(handle: .move, dx: 0.3, dy: 0.3), .init(handle: .bottomRight, dx: -0.3, dy: -0.3)]
        ] {
            var edit = original
            edit.adjustCrop(contacts: contacts, width: 400, height: 200)
            XCTAssertEqual(edit, original)
        }
    }
}
