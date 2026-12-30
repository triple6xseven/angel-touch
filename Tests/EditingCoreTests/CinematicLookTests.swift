import XCTest
@testable import EditingCore

final class CinematicLookTests: XCTestCase {
    func testSharedPresetsAreDistinctAndEditable() {
        let looks = CinematicLook.allCases
        XCTAssertEqual(looks.count, 6)
        XCTAssertEqual(Set(looks.map(\.rawValue)).count, 6)
        XCTAssertTrue(looks.allSatisfy { !$0.grade.isNeutral })
        XCTAssertEqual(PhotoLook.allCases.compactMap(\.cinematic), looks)
        let samples: [(Double, Double, Double)] = [
            (0.02,0.02,0.02), (0.18,0.18,0.18), (0.72,0.72,0.72),
            (0.45,0.22,0.12), (0.05,0.4,0.14), (0.12,0.2,0.53)
        ]
        let signatures = looks.map { look in samples.flatMap { sample -> [Double] in
            let pixel = look.grade.outputRGB(r: sample.0, g: sample.1, b: sample.2)
            return [pixel.r, pixel.g, pixel.b]
        }}
        for i in signatures.indices {
            for j in signatures.indices where j > i {
                XCTAssertGreaterThan(zip(signatures[i], signatures[j]).map { abs($0.0 - $0.1) }.max() ?? 0, 0.07)
            }
        }
        let cool = CinematicLook.blueHour.grade.outputRGB(r: 0.18, g: 0.18, b: 0.18)
        let warm = CinematicLook.amberDusk.grade.outputRGB(r: 0.18, g: 0.18, b: 0.18)
        XCTAssertGreaterThan(cool.b, cool.r)
        XCTAssertGreaterThan(warm.r, warm.b)
    }
}
