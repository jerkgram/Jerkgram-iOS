import Foundation
import SettingsUI
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Pre-write proof snapshot. Only known empty system directories and iOS
// container metadata may precede a fresh install. Never open a user's file.
enum JerkgramInstallationProbe {
    enum Evidence: String, Codable, Equatable { case fresh, provenExisting, unknown }

    // A cold launch can end between seeding the UI and committing the first
    // usage choice. The marker contains only the app domain and is never part
    // of an account or a settings transfer. A missing/invalid marker cannot
    // turn an existing installation into a fresh one.
    private static let pendingKey = "jerkgram.installation.initialDefaults.v1"

    static func beginInitialDefaults(_ evidence: Evidence, domain: String?,
                                     defaults: UserDefaults = .standard) -> Bool {
        guard evidence != .unknown, let domain, !domain.isEmpty else { return false }
        if evidence == .fresh {
            defaults.set(domain, forKey: pendingKey)
            return true
        }
        return self.hasPendingDefaults(domain: domain, defaults: defaults)
    }

    static func hasPendingDefaults(domain: String?, defaults: UserDefaults) -> Bool {
        guard let domain, !domain.isEmpty else { return false }
        return defaults.object(forKey: pendingKey) as? String == domain
    }

    static func finishInitialDefaults(domain: String?, defaults: UserDefaults) {
        if self.hasPendingDefaults(domain: domain, defaults: defaults) {
            defaults.removeObject(forKey: pendingKey)
        }
    }

    // Take one snapshot before either UI preferences or the usage collector
    // writes to disk. Missing data on a locked or unentitled launch is not
    // evidence of an empty installation.
    static func atLaunch(appGroupURL: URL?, protectedDataAvailable: Bool, domain: String?,
                         defaults: UserDefaults = .standard, files: FileManager = .default) -> Evidence {
        guard protectedDataAvailable, appGroupURL != nil, let domain, !domain.isEmpty else { return .unknown }
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let documents = files.urls(for: .documentDirectory, in: .userDomainMask).first
        let previous = ["jerkgram.telemetry.anonymous.enabled", "jerkgram.runtime.namespaceMigration.v1",
            "jerkgram.Settings.VisualTextMigration.V2", "jerkgram.Settings.RAMMigration.V1"]
        let evidence = self.classify(bundleIdentityAvailable: true,
            legacyEvidence: previous.contains { defaults.object(forKey: $0) != nil },
            appGroupURL: appGroupURL, userDirectories: [documents, support].compactMap { $0 }, fileManager: files)
        guard evidence == .fresh else { return evidence }
        // An older installation can have choices in Preferences alone. Do
        // not enumerate a returning user's domain on the normal launch path.
        if let values = defaults.persistentDomain(forName: domain),
           values.keys.contains(where: { JerkgramUsagePreference.settingName(for: $0) != nil }) {
            return .provenExisting
        }
        return .fresh
    }

    private enum DirectoryState { case empty, nonempty, unknown }
    private enum Level { case group, library, leaf }

    private static func directoryState(_ path: String, missingIsEmpty: Bool, level: Level = .leaf) -> DirectoryState {
        guard let directory = opendir(path) else {
            return missingIsEmpty && errno == ENOENT ? .empty : .unknown
        }
        defer { closedir(directory) }
        // Fixed depth and entry budget even when a group already holds data.
        for _ in 0..<8 {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? .empty : .unknown }
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if name == ".com.apple.mobile_container_manager.metadata.plist" && entry.pointee.d_type == UInt8(DT_REG) {
                continue
            }
            if (level == .group && name == "Library") ||
               (level == .library && (name == "Preferences" || name == "Caches" || name == "Application Support")) {
                guard entry.pointee.d_type == UInt8(DT_DIR) else { return .unknown }
                switch self.directoryState(path + "/" + name, missingIsEmpty: false, level: level == .group ? .library : .leaf) {
                case .empty: continue
                case .nonempty: return .nonempty
                case .unknown: return .unknown
                }
            }
            return .nonempty
        }
        return .unknown
    }

    static func classify(bundleIdentityAvailable: Bool, legacyEvidence: Bool,
                         appGroupURL: URL?, userDirectories: [URL],
                         fileManager: FileManager = .default) -> Evidence {
        if legacyEvidence { return .provenExisting }
        guard bundleIdentityAvailable, let appGroupURL, userDirectories.count == 2 else { return .unknown }
        let root = appGroupURL.appendingPathComponent("telegram-data", isDirectory: true)
        let legacyMetadata = appGroupURL.appendingPathComponent("accounts-metadata", isDirectory: true)
        if fileManager.fileExists(atPath: root.path) || fileManager.fileExists(atPath: legacyMetadata.path) {
            return .provenExisting
        }
        guard case .empty = self.directoryState(appGroupURL.path, missingIsEmpty: false, level: .group) else { return .unknown }
        for directory in userDirectories {
            switch self.directoryState(directory.path, missingIsEmpty: true) {
            case .nonempty: return .provenExisting
            case .unknown: return .unknown
            case .empty: break
            }
        }
        return .fresh
    }
}
