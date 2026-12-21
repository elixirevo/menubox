// SPDX-License-Identifier: GPL-3.0-only
// MenuBox project-owned code. See LICENSE and TRADEMARKS.md for GPL section 7 terms.

import XCTest
@testable import MenuBox

final class HidingIssueLogTests: XCTestCase {
    func testIssueLogIsPrivateBoundedAndIndependentOfRoutineChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = HidingIssueLog(file: root.appendingPathComponent("issues.log"))
        for _ in 0..<3 { log.record("restore pending | write") }
        XCTAssertEqual(try String(contentsOf: log.file, encoding: .utf8).split(separator: "\n").count, 1)
        for i in 1...HidingIssueLog.limit { log.record("notice\n\(i)") }
        let lines = try String(contentsOf: log.file, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, HidingIssueLog.limit)
        XCTAssertTrue(lines.first?.hasSuffix("notice 1") == true)
        XCTAssertTrue(lines.last?.hasSuffix("notice \(HidingIssueLog.limit)") == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: log.file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testNoBundleNamesOrPathsInIssueSummaries() {
        let name = "com.example.PrivateApp"
        let cause = HidingIssueLog.cause(NativeMenuBarPreferences.Failure.missing(name))
        XCTAssertTrue(cause.hasSuffix(".missing"))
        XCTAssertFalse(cause.contains(name))
        XCTAssertEqual(HidingIssueLog.cause(NSError(domain: name, code: 3)), "other")
        let plan = MenuBarSectionPlanner.Plan(applicationKeys: [name], protectedItemsByDisplay: [:],
            systemItemIDs: []).excluding(.application(name), reason: "Unavailable")
        XCTAssertEqual(HidingIssueLog.exclusions(plan), "1 × Unavailable")
    }
}
