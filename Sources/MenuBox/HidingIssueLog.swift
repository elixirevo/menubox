// SPDX-License-Identifier: GPL-3.0-only
// MenuBox project-owned code. See LICENSE and TRADEMARKS.md for GPL section 7 terms.

import Darwin
import Foundation

/// Only static notice titles, exclusion reasons and error cases belong here.
/// A rendered message can contain app names, paths or other private details.
struct HidingIssueLog {
    static let shared = HidingIssueLog(file: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MenuBox/Diagnostics/hiding-issues.log"))
    let file: URL
    static let limit = 200

    static func cause(_ error: Error) -> String {
        guard error is MenuBoxLocalizedError else { return "other" }
        // All MenuBox errors are enums. Strip associated values such as bundle IDs.
        let name = String(describing: error).prefix { $0.isLetter }
        return "\(String(reflecting: type(of: error))).\(name)"
    }

    static func exclusions(_ plan: MenuBarSectionPlanner.Plan) -> String {
        Dictionary(grouping: plan.exclusions, by: \.reason)
            .map { "\($1.count) × \($0)" }.sorted().joined(separator: " / ")
    }

    // Called on the main thread only. The helper never writes this file.
    func record(_ event: String) {
        let manager = FileManager.default
        let directory = file.deletingLastPathComponent()
        let line = event.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(768)
        guard !line.isEmpty else { return }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            let kept = old.split(separator: "\n").suffix(Self.limit - 1)
            // Repeated background retries must not evict earlier notices.
            if !line.hasPrefix("shown | "), let last = kept.last,
               last.drop(while: { $0 != " " }).dropFirst() == line { return }
            let entry = ISO8601DateFormatter().string(from: Date()) + " " + line
            let contents = (kept.map(String.init) + [String(entry)]).joined(separator: "\n") + "\n"
            let temporary = directory.appendingPathComponent(UUID().uuidString)
            guard manager.createFile(atPath: temporary.path, contents: Data(contents.utf8),
                                     attributes: [.posixPermissions: 0o600]) else { return }
            defer { try? manager.removeItem(at: temporary) }
            _ = rename(temporary.path, file.path)
        } catch {
            // Diagnostics must never interrupt hiding or recovery.
        }
    }
}
