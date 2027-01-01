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
    func testInterruptedOpenStopsOnlyMatchingAutoResumeAndStaleCompletion() throws {
        let suite = "AngelOpenAttemptTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("opening.json")
        defaults.set(true, forKey: WorkspaceStartup.resumeKey)
        WorkspaceStartup.remember("legacy", defaults: defaults)
        let first = try ProjectOpenAttempt.begin("legacy", at: journal)
        XCTAssertEqual(ProjectOpenAttempt.read(at: journal), first)
        XCTAssertNil(WorkspaceStartup.resumeID(defaults: defaults, interruptedID: first.projectID))
        let retry = try ProjectOpenAttempt.begin("legacy", at: journal)
        try first.finish(at: journal)
        XCTAssertEqual(ProjectOpenAttempt.read(at: journal), retry)
        let other = UUID().uuidString
        WorkspaceStartup.remember(other, defaults: defaults)
        XCTAssertEqual(WorkspaceStartup.resumeID(defaults: defaults, interruptedID: retry.projectID), other)
        try retry.finish(at: journal)
        XCTAssertNil(ProjectOpenAttempt.read(at: journal))
        XCTAssertThrowsError(try ProjectOpenAttempt.begin("../private", at: journal))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }
}
