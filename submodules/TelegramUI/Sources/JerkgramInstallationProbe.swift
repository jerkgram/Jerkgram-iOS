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

    // Creating the data directory makes a subsequent launch look like an
    // upgrade. Persist proof before that first write, even if root preparation
    // then fails. Only a proven fresh install pays for this durability barrier.
    static func prepareForStorage(_ evidence: Evidence, domain: String?,
                                  defaults: UserDefaults = .standard) -> Bool {
        guard evidence == .fresh else { return true }
        return beginInitialDefaults(evidence, domain: domain, defaults: defaults) &&
            defaults.synchronize() && hasPendingDefaults(domain: domain, defaults: defaults)
    }

    static func beginInitialDefaults(_ evidence: Evidence, domain: String?,
                                     defaults: UserDefaults = .standard) -> Bool {
        guard evidence != .unknown, let domain, !domain.isEmpty else { return false }
        if evidence == .fresh {
            if !self.hasPendingDefaults(domain: domain, defaults: defaults) {
                defaults.set(domain, forKey: pendingKey)
            }
            return true
        }
        return self.hasPendingDefaults(domain: domain, defaults: defaults)
    }

    static func hasPendingDefaults(domain: String?, defaults: UserDefaults) -> Bool {
        guard let domain, !domain.isEmpty else { return false }
        return defaults.object(forKey: pendingKey) as? String == domain
    }

    // The collector may clear the marker as soon as its first choice commits.
    // Verify both UI writes first, including on a retry after an interruption.
    static func prepareInitialDefaults(_ evidence: Evidence, domain: String?, defaults: UserDefaults = .standard,
                                       initialize: (UserDefaults) -> Bool) -> Bool {
        guard beginInitialDefaults(evidence, domain: domain, defaults: defaults) else { return evidence != .fresh }
        return hasPendingDefaults(domain: domain, defaults: defaults) &&
            initialize(defaults) && defaults.synchronize()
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
           values.contains(where: { key, value in
               // A process may have stopped after the durable first-launch
               // marker and before the first mkdir. All directories must
               // still be empty, and no other setting may be present.
               if key == pendingKey { return value as? String != domain }
               return JerkgramUsagePreference.settingName(for: key) != nil
           }) {
            return .provenExisting
        }
        return .fresh
    }

    private enum DirectoryState { case empty, nonempty, unknown }
    private enum Level { case group, library, privateDocuments, leaf }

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
            // Some packages create the container while resolving its URL.
            // Accept only the empty directory already inspected below, never
            // a symlink, another child, or an arbitrary nonempty Documents.
            if level == .privateDocuments && name == "AppGroup" {
                guard entry.pointee.d_type == UInt8(DT_DIR) else { return .unknown }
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

    private static func sameDirectory(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs.standardizedFileURL.path == rhs.standardizedFileURL.path { return true }
        var a = stat()
        var b = stat()
        return lstat(lhs.path, &a) == 0 && lstat(rhs.path, &b) == 0 &&
            (a.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) &&
            (b.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) &&
            a.st_dev == b.st_dev && a.st_ino == b.st_ino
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
        let isPrivateRoot = sameDirectory(appGroupURL, userDirectories[0].appendingPathComponent("AppGroup", isDirectory: true))
        guard case .empty = self.directoryState(appGroupURL.path, missingIsEmpty: isPrivateRoot, level: .group) else { return .unknown }
        for (index, directory) in userDirectories.enumerated() {
            let level: Level = isPrivateRoot && index == 0 ? .privateDocuments : .leaf
            switch self.directoryState(directory.path, missingIsEmpty: true, level: level) {
            case .nonempty: return .provenExisting
            case .unknown: return .unknown
            case .empty: break
            }
        }
        return .fresh
    }
}
