// SPDX-License-Identifier: GPL-3.0-only
// MenuBox project-owned code. See LICENSE and TRADEMARKS.md for GPL section 7 terms.

import Foundation
import MacAppCore
import CoreFoundation
import Darwin

/// Container-scoped preferences access, verified against the actual stored key.
/// Full Disk Access is required; no Apple-only entitlement is added to the app.
final class NativeMenuBarPreferences {
    static let ownBundle = "com.elixirevo.MenuBox"
    // These processes host multiple independent controls. Never toggle the
    // entire host merely because it appears in the app preference store.
    static let sharedSystemHosts: Set<String> = ["com.apple.MenuBarAgent", "com.apple.systemuiserver", "com.apple.controlcenter"]
    static let key = "trackedApplications"
    private static let domain = "group.com.apple.controlcenter"
    private typealias PostDomainChanges = @convention(c) (CFArray) -> Void
    private static let postDomainChanges: PostDomainChanges? = {
        guard let framework = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY | RTLD_LOCAL),
              let symbol = dlsym(framework, "_CFPreferencesPostValuesChangedInDomains") else { return nil }
        return unsafeBitCast(symbol, to: PostDomainChanges.self)
    }()
    static let container = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.controlcenter", isDirectory: true)
    private let defaults: UserDefaults

    struct Document {
        let data: Data
        let entries: [Any]
        let records: [String: Record]
    }
    struct Record {
        let index: Int
        let allowed: Bool
        let locations: [Any]
    }
    enum Failure: MenuBoxLocalizedError {
        case access, schema, missing(String), ambiguous(String), disabled(String), shared(String), concurrentChange, write
        func errorDescription(using localizer: AppLocalizer) -> String {
            switch self {
            case .access: return menuBoxLocalized("MenuBox needs Full Disk Access to hide icons on macOS 27.", localizer: localizer)
            case .schema: return menuBoxLocalized("The menu bar settings format is not supported.", localizer: localizer)
            case .missing(let app): return String(format: menuBoxLocalized("Cannot resolve menu bar settings for %@.", localizer: localizer), app)
            case .ambiguous(let app): return String(format: menuBoxLocalized("More than one menu bar setting controls %@.", localizer: localizer), app)
            case .disabled(let app): return String(format: menuBoxLocalized("%@ is already disabled in macOS menu bar settings, but its icon is still present.", localizer: localizer), app)
            case .shared(let app): return String(format: menuBoxLocalized("Hiding %@ would also affect an icon outside the selected section.", localizer: localizer), app)
            case .concurrentChange: return menuBoxLocalized("Menu bar settings changed. Please try again.", localizer: localizer)
            case .write: return menuBoxLocalized("macOS did not confirm the menu bar setting change.", localizer: localizer)
            }
        }
    }

    init() throws {
        guard (try? Data(contentsOf: Self.file)) != nil,
              let defaults = MenuBarAccessDiagnostics.containerDefaults(Self.container) else { throw Failure.access }
        self.defaults = defaults
        _ = try read()
    }

    static var file: URL {
        container.appendingPathComponent("Library/Preferences/group.com.apple.controlcenter.plist")
    }

    static func bundle(_ location: Any?) -> String? {
        ((location as? [String: Any])?["bundle"] as? [String: Any])?["_0"] as? String
    }

    static func executable(_ location: Any?) -> URL? {
        guard let adhoc = (location as? [String: Any])?["adhocBinary"] as? [String: Any],
              let representation = adhoc["_0"] as? [String: Any],
              let relative = representation["relative"] as? String,
              let url = URL(string: relative), url.isFileURL else { return nil }
        return url.standardizedFileURL
    }

    static func decode(_ data: Data) throws -> Document {
        guard let entries = try PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
              entries.count.isMultiple(of: 2) else { throw Failure.schema }
        var records: [String: Record] = [:]
        for index in stride(from: 0, to: entries.count, by: 2) {
            // Preserve unknown location kinds verbatim, but never control them.
            guard let bundle = bundle(entries[index]) else { continue }
            guard records[bundle] == nil,
                  let value = entries[index + 1] as? [String: Any],
                  Self.bundle(value["location"]) == bundle,
                  let allowed = value["isAllowed"] as? NSNumber,
                  CFGetTypeID(allowed) == CFBooleanGetTypeID(),
                  let locations = value["menuItemLocations"] as? [Any] else { throw Failure.schema }
            records[bundle] = Record(index: index + 1, allowed: allowed.boolValue, locations: locations)
        }
        return Document(data: data, entries: entries, records: records)
    }

    func read() throws -> Document {
        guard let data = defaults.data(forKey: Self.key) else { throw Failure.access }
        return try Self.decode(data)
    }

    // A successful UserDefaults read-back can still be the writer's cached
    // value. Check the persisted records before releasing recovery information.
    static func verifyRestoration(_ flags: [String: Bool], fileURL: URL = file) throws {
        guard !flags.isEmpty else { return }
        guard let contents = try? Data(contentsOf: fileURL) else { throw Failure.access }
        guard let plist = try? PropertyListSerialization.propertyList(from: contents, format: nil) as? [String: Any],
              let data = plist[key] as? Data else { throw Failure.schema }
        let stored = try decode(data)
        for (key, flag) in flags {
            // An uninstalled app can lose its record entirely.
            if let record = stored.records[key], record.allowed != flag { throw Failure.write }
        }
    }

    static func controlKeys(for selected: Set<String>, visible: Set<String>, executables: [String: URL],
                            in document: Document) throws -> Set<String> {
        guard !selected.contains(ownBundle) else { throw Failure.shared(ownBundle) }
        if let host = selected.intersection(sharedSystemHosts).sorted().first { throw Failure.shared(host) }
        var keys = Set<String>()
        for app in selected.sorted() {
            let candidates = controllingRecords(for: app, executables: executables, in: document)
            guard candidates.count <= 1 else { throw Failure.ambiguous(app) }
            guard let key = candidates.first, let record = document.records[key] else { throw Failure.missing(app) }
            guard record.allowed else { throw Failure.disabled(app) }
            let affected = Set(record.locations.compactMap { affectedBundle($0, executables: executables) }).union([key])
            guard !affected.contains(ownBundle), affected.isDisjoint(with: sharedSystemHosts),
                  affected.intersection(visible).isSubset(of: selected) else {
                throw Failure.shared(app)
            }
            keys.insert(key)
        }
        return keys
    }

    /// Ownership discovery also works while our journal has the record hidden.
    /// Allowed flags and collateral effects are checked again before any write.
    static func applicationControlBundles(_ bundles: Set<String>, executables: [String: URL],
                                          in document: Document) -> Set<String> {
        Set(bundles.subtracting(sharedSystemHosts).subtracting([ownBundle]).filter {
            let candidates = controllingRecords(for: $0, executables: executables, in: document)
            guard candidates.count == 1, let key = candidates.first, let record = document.records[key] else { return false }
            let affected = Set(record.locations.compactMap { affectedBundle($0, executables: executables) }).union([key])
            return !affected.contains(ownBundle) && affected.isDisjoint(with: sharedSystemHosts)
        })
    }

    private static func controllingRecords(for app: String, executables: [String: URL],
                                           in document: Document) -> [String] {
        if document.records[app] != nil { return [app] }
        return document.records.filter {
            $0.value.locations.contains { affectedBundle($0, executables: executables) == app }
        }.map(\.key)
    }

    private static func affectedBundle(_ location: Any, executables: [String: URL]) -> String? {
        if let bundle = bundle(location) { return bundle }
        if let url = executable(location) {
            return executables.first { $0.value.standardizedFileURL == url }?.key
        }
        return nil
    }

    static func missingSelfLocations(for selected: Set<String>, keys: Set<String>,
                                     executables: [String: URL], in document: Document) -> Set<String> {
        // macOS can retain a launcher's record containing only an old child
        // executable. Its isAllowed flag then has no effect on the launcher's
        // own icon. Add only the live, selected record owner's identity for the
        // live menu item. Recovery restores visibility and retains the corrected
        // association so MenuBarAgent can re-enable that same item.
        Set(selected.intersection(keys).filter { app in
            guard let record = document.records[app] else { return false }
            return !record.locations.contains { location in
                bundle(location) == app ||
                    (executable(location) != nil && executable(location) == executables[app]?.standardizedFileURL)
            }
        })
    }

    static func changing(_ document: Document, allowed: [String: Bool],
                         includingSelfLocations: Set<String> = [],
                         removingSelfLocations: Set<String> = []) throws -> Data {
        var entries = document.entries
        guard includingSelfLocations.union(removingSelfLocations).isSubset(of: Set(allowed.keys)) else {
            throw Failure.schema
        }
        for (key, flag) in allowed {
            guard key != ownBundle, !sharedSystemHosts.contains(key), let record = document.records[key],
                  var value = entries[record.index] as? [String: Any] else { throw Failure.missing(key) }
            value["isAllowed"] = flag
            var locations = record.locations
            if removingSelfLocations.contains(key) { locations.removeAll { bundle($0) == key } }
            if includingSelfLocations.contains(key), !locations.contains(where: { bundle($0) == key }) {
                locations.append(["bundle": ["_0": key]])
            }
            value["menuItemLocations"] = locations
            entries[record.index] = value
        }
        // Re-encoding even unchanged dictionaries can reorder their keys.
        // Keep the original bytes so retries only republish the notification.
        if NSArray(array: entries).isEqual(to: document.entries) { return document.data }
        return try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
    }

    func write(_ data: Data, replacing expected: Data) throws {
        guard defaults.data(forKey: Self.key) == expected else { throw Failure.concurrentChange }
        if data != expected { defaults.set(data, forKey: Self.key) }
        guard defaults.synchronize(), defaults.data(forKey: Self.key) == data else { throw Failure.write }
        // Container writes can leave MenuBarAgent's cached allow-list stale once
        // System Settings initializes its Menu Bar pane (verified on macOS 27).
        // Publish the committed domain through CFPreferences' external-change
        // path, including idempotent recovery after a missed notification. Local
        // NSUserDefaults.didChangeNotification cannot invalidate another process.
        guard let post = Self.postDomainChanges else { throw Failure.write }
        post([Self.domain] as CFArray)
    }
}
