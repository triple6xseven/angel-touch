// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class ProjectListOrderTests:XCTestCase {
    func testStableKeysAndUnknownPreferenceFallback() throws {
        XCTAssertEqual(ProjectListOrder.allCases.map(\.rawValue),["recent","name","clips","largest","smallest"])
        XCTAssertEqual(ProjectListOrder.resolve(nil),.recent)
        XCTAssertEqual(ProjectListOrder.resolve("future"),.recent)
        XCTAssertEqual(ProjectListOrder.resolve(""),.recent)
        let suite="Angel-ProjectOrder-"+UUID().uuidString
        let first=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { first.removePersistentDomain(forName:suite) }
        for order in ProjectListOrder.allCases {
            first.set(order.rawValue,forKey:ProjectListOrder.storageKey)
            let reopened=try XCTUnwrap(UserDefaults(suiteName:suite))
            XCTAssertEqual(ProjectListOrder.resolve(reopened.string(forKey:ProjectListOrder.storageKey)),order)
        }
    }
}
