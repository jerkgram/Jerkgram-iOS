import Foundation

/// Crash-continuity metadata only: never store imported messages, keys, settings,
/// document-provider paths, or a replayable archive in this journal.
public struct JerkgramArchiveJournalOwner: Codable, Equatable {
    public let recordId: Int64
    public let peerId: Int64
    public let isTesting: Bool

    public init(recordId: Int64, peerId: Int64, isTesting: Bool) {
        self.recordId = recordId
        self.peerId = peerId
        self.isTesting = isTesting
    }
}

public enum JerkgramArchiveImportPhase: Int, Codable {
    case mutationStarted = 0
    case storesApplied = 1
    case foldersApplied = 2
}

public struct JerkgramArchiveImportIntent: Codable, Equatable {
    public let owner: JerkgramArchiveJournalOwner
    public let operationId: UUID
    public let manifestSHA256: String
    public let phase: JerkgramArchiveImportPhase
}

public enum JerkgramArchiveContinuityError: Error {
    case invalidIntent
    case staleIntent
    case unsafeDirectory
}

/// A marker is durable before cross-owner mutations begin. The archive is
/// still explicitly reselected by the user on interruption; never auto-replay
/// data against a later clear, account replacement or retention policy.
public final class JerkgramArchiveImportJournal {
    private static let lock = NSLock()
    private let root: URL
    private static let maximumIntentBytes: UInt64 = 4096

    public init(root: URL) {
        self.root = root
    }

    private func path(_ owner: JerkgramArchiveJournalOwner) -> URL {
        let record = String(UInt64(bitPattern: owner.recordId), radix: 16)
        return self.root.appendingPathComponent("\(owner.isTesting ? "test" : "production")-\(record).json")
    }

    private static func validFingerprint(_ value: String) -> Bool {
        return value.utf8.count == 64 && value.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    private func readLocked(_ owner: JerkgramArchiveJournalOwner) throws -> JerkgramArchiveImportIntent? {
        let url = self.path(owner)
        if FileManager.default.fileExists(atPath: self.root.path) {
            let rootValues = try self.root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw JerkgramArchiveContinuityError.unsafeDirectory }
        }
        guard let size = try JerkgramPrivateStorage.fileSize(url) else { return nil }
        guard size > 0, size <= Self.maximumIntentBytes,
              (try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).isRegularFile == true,
              (try url.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else {
            throw JerkgramArchiveContinuityError.invalidIntent
        }
        let value = try JSONDecoder().decode(JerkgramArchiveImportIntent.self, from: Data(contentsOf: url))
        guard value.owner == owner, Self.validFingerprint(value.manifestSHA256) else {
            throw JerkgramArchiveContinuityError.invalidIntent
        }
        try JerkgramPrivateStorage.protect(self.root)
        try JerkgramPrivateStorage.protect(url)
        return value
    }

    public func pending(owner: JerkgramArchiveJournalOwner) throws -> JerkgramArchiveImportIntent? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try self.readLocked(owner)
    }

    private func saveLocked(_ value: JerkgramArchiveImportIntent) throws {
        if FileManager.default.fileExists(atPath: self.root.path) {
            let prior = try self.root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard prior.isDirectory == true, prior.isSymbolicLink != true else { throw JerkgramArchiveContinuityError.unsafeDirectory }
        }
        try JerkgramPrivateStorage.directory(self.root)
        let attributes = try self.root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw JerkgramArchiveContinuityError.unsafeDirectory }
        try JerkgramPrivateStorage.write(JSONEncoder().encode(value), to: self.path(value.owner))
    }

    /// Only after fresh explicit archive confirmation and validation. A prior
    /// metadata-only marker may be replaced, but no existing imported history
    /// is ever removed or replayed by this action.
    public func beginConfirmed(owner: JerkgramArchiveJournalOwner, manifestSHA256: String) throws -> JerkgramArchiveImportIntent {
        guard Self.validFingerprint(manifestSHA256) else { throw JerkgramArchiveContinuityError.invalidIntent }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let value = JerkgramArchiveImportIntent(owner: owner, operationId: UUID(), manifestSHA256: manifestSHA256, phase: .mutationStarted)
        try self.saveLocked(value)
        return value
    }

    public func advance(_ value: JerkgramArchiveImportIntent, to phase: JerkgramArchiveImportPhase) throws -> JerkgramArchiveImportIntent {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let active = try self.readLocked(value.owner), active == value,
              phase.rawValue == active.phase.rawValue + 1 else { throw JerkgramArchiveContinuityError.staleIntent }
        let next = JerkgramArchiveImportIntent(owner: value.owner, operationId: value.operationId, manifestSHA256: value.manifestSHA256, phase: phase)
        try self.saveLocked(next)
        return next
    }

    public func finish(_ value: JerkgramArchiveImportIntent) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard value.phase == .foldersApplied, try self.readLocked(value.owner) == value else {
            throw JerkgramArchiveContinuityError.staleIntent
        }
        try FileManager.default.removeItem(at: self.path(value.owner))
    }
}

/// Staging directories are disposable internal scratch, never user-selected
/// document-provider locations. The exact UUID names were used by older builds
/// as well. A grace period protects a document handoff after process exit.
public enum JerkgramArchiveStaging {
    private static let lock = NSLock()
    private static var active = Set<String>()
    public static let orphanGracePeriod: TimeInterval = 24 * 60 * 60

    private static func ownedName(_ name: String) -> Bool {
        for prefix in ["jerkgram-import-", "jerkgram-export-"] where name.hasPrefix(prefix) {
            let suffix = String(name.dropFirst(prefix.count))
            if let uuid = UUID(uuidString: suffix), uuid.uuidString.caseInsensitiveCompare(suffix) == .orderedSame {
                return true
            }
        }
        return false
    }

    public static func register(_ directory: URL, temporaryRoot: URL) -> Bool {
        let path = directory.standardizedFileURL
        guard path.deletingLastPathComponent().path == temporaryRoot.standardizedFileURL.path,
              Self.ownedName(path.lastPathComponent) else { return false }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return Self.active.insert(path.path).inserted
    }

    public static func release(_ directory: URL) {
        Self.lock.lock()
        Self.active.remove(directory.standardizedFileURL.path)
        Self.lock.unlock()
    }

    /// Worker-only. Unknown names, links, missing dates and active transfers
    /// are deliberately untouched. Inactive interrupted scratch is not a
    /// source of truth; durable import intent is stored separately.
    @discardableResult
    public static func sweepOrphans(temporaryRoot: URL, now: Date = Date()) throws -> Int {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let rootValues = try temporaryRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw JerkgramArchiveContinuityError.unsafeDirectory }
        guard let entries = FileManager.default.enumerator(at: temporaryRoot, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { throw JerkgramArchiveContinuityError.unsafeDirectory }
        var removed = 0
        var inspected = 0
        for case let entry as URL in entries {
            inspected += 1
            if inspected > 4096 || removed == 32 { break }
            guard Self.ownedName(entry.lastPathComponent) else { continue }
            guard let values = try? entry.resourceValues(forKeys: keys), values.isDirectory == true,
                  values.isSymbolicLink != true, let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= Self.orphanGracePeriod else { continue }
            Self.lock.lock()
            let claimed = Self.active.insert(entry.standardizedFileURL.path).inserted
            Self.lock.unlock()
            guard claimed else { continue }
            defer { Self.release(entry) }
            try FileManager.default.removeItem(at: entry)
            removed += 1
        }
        return removed
    }
}

public struct JerkgramMultiOwnerClearIntent: Codable, Equatable {
    public let owner: JerkgramArchiveJournalOwner
    public let operationId: UUID
    public let pendingCategories: Set<String>
    public let selectedCategories: Set<String>
}

/// Records the *confirmed operation*, not a replayable destructive command.
/// Owner-specific generation journals resume their own safely fenced work.
/// Unfinished cross-owner operations remain visible and require fresh consent
/// to delete data that may have arrived after the interruption.
public final class JerkgramMultiOwnerClearJournal {
    private static let lock = NSLock()
    private let root: URL
    private static let allCategories: Set<String> = ["messages", "profiles", "media"]

    public init(root: URL) { self.root = root }

    private func path(_ owner: JerkgramArchiveJournalOwner) -> URL {
        return self.root.appendingPathComponent("\(owner.isTesting ? "test" : "production")-\(String(UInt64(bitPattern: owner.recordId), radix: 16)).json")
    }

    private func validateRoot() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw JerkgramArchiveContinuityError.unsafeDirectory }
        }
    }

    private func readLocked(owner: JerkgramArchiveJournalOwner) throws -> JerkgramMultiOwnerClearIntent? {
        try validateRoot()
        let url = path(owner)
        guard let size = try JerkgramPrivateStorage.fileSize(url) else { return nil }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard size > 0, size <= 4096, values.isRegularFile == true, values.isSymbolicLink != true else { throw JerkgramArchiveContinuityError.invalidIntent }
        let entry = try JSONDecoder().decode(JerkgramMultiOwnerClearIntent.self, from: Data(contentsOf: url))
        guard entry.owner == owner, !entry.pendingCategories.isEmpty, entry.pendingCategories.isSubset(of: Self.allCategories),
              entry.selectedCategories.isSubset(of: entry.pendingCategories) else { throw JerkgramArchiveContinuityError.invalidIntent }
        try JerkgramPrivateStorage.protect(root)
        try JerkgramPrivateStorage.protect(url)
        return entry
    }

    private func saveLocked(_ entry: JerkgramMultiOwnerClearIntent) throws {
        try validateRoot()
        try JerkgramPrivateStorage.directory(root)
        try validateRoot()
        try JerkgramPrivateStorage.write(JSONEncoder().encode(entry), to: path(entry.owner))
    }

    public func pending(owner: JerkgramArchiveJournalOwner) throws -> Set<String> {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return try readLocked(owner: owner)?.pendingCategories ?? []
    }

    public func beginConfirmed(owner: JerkgramArchiveJournalOwner, categories: Set<String>) throws -> JerkgramMultiOwnerClearIntent {
        guard !categories.isEmpty, categories.isSubset(of: Self.allCategories) else { throw JerkgramArchiveContinuityError.invalidIntent }
        Self.lock.lock(); defer { Self.lock.unlock() }
        // Corrupt metadata must not falsely imply that another category cleared.
        // A new explicit clear can replace only this metadata; all data owners
        // still follow the requested categories and never replay this marker.
        let prior: Set<String>
        do { prior = try readLocked(owner: owner)?.pendingCategories ?? [] }
        catch { prior = Self.allCategories }
        let entry = JerkgramMultiOwnerClearIntent(owner: owner, operationId: UUID(),
            pendingCategories: prior.union(categories), selectedCategories: categories)
        try saveLocked(entry)
        return entry
    }

    public func finish(_ entry: JerkgramMultiOwnerClearIntent) throws {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard try readLocked(owner: entry.owner) == entry else { throw JerkgramArchiveContinuityError.staleIntent }
        let remaining = entry.pendingCategories.subtracting(entry.selectedCategories)
        if remaining.isEmpty {
            try FileManager.default.removeItem(at: path(entry.owner))
        } else {
            try saveLocked(JerkgramMultiOwnerClearIntent(owner: entry.owner, operationId: entry.operationId,
                pendingCategories: remaining, selectedCategories: []))
        }
    }
}
