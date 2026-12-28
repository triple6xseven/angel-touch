import Foundation
import XCTest
@testable import EditingCore

final class WorkspaceStartupTests: XCTestCase {
    func testFreshAndExistingUsersNeverResumeWithoutExplicitOptIn() throws {
        let suite = "AngelStartupTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        XCTAssertNil(WorkspaceStartup.resumeID(defaults:defaults))
        WorkspaceStartup.remember("legacy",defaults:defaults)
        XCTAssertNil(WorkspaceStartup.resumeID(defaults:defaults))
        defaults.set(true,forKey:WorkspaceStartup.resumeKey)
        XCTAssertEqual(WorkspaceStartup.resumeID(defaults:defaults),"legacy")
        let current=UUID().uuidString
        WorkspaceStartup.remember(current,defaults:defaults)
        XCTAssertEqual(WorkspaceStartup.resumeID(defaults:defaults),current)
        defaults.set(false,forKey:WorkspaceStartup.resumeKey)
        XCTAssertNil(WorkspaceStartup.resumeID(defaults:defaults))
        defaults.set(true,forKey:WorkspaceStartup.resumeKey)
        WorkspaceStartup.forget("legacy",defaults:defaults)
        XCTAssertEqual(WorkspaceStartup.resumeID(defaults:defaults),current)
        WorkspaceStartup.forget(current,defaults:defaults)
        XCTAssertNil(WorkspaceStartup.resumeID(defaults:defaults))
    }
    func testMalformedIdentityNeverResolvesPath() throws {
        let suite="AngelStartupTests-"+UUID().uuidString
        let defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        defaults.set(true,forKey:WorkspaceStartup.resumeKey)
        for id in ["../project.json","/tmp/secret","", "draft-legacy", "unknown"] {
            defaults.set(id,forKey:WorkspaceStartup.lastProjectKey)
            XCTAssertNil(WorkspaceStartup.resumeID(defaults:defaults))
        }
    }
}
