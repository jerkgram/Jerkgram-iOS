import Foundation
import Darwin
import SwiftSignalKit

/// Only a marker of interrupted work. The caller must own a private, persistent
/// metadata directory (never a picker URL), exclude other processes and run on
/// its file worker. No contents, source URL or automatic recovery in this type.
struct DocumentImportJournal {
    struct Owner: Codable, Equatable {
        let recordId: Int64
        let peerId: Int64
        let isTesting: Bool
    }

    struct Intent: Codable, Equatable {
        enum Phase: Int, Codable {
            case mutationStarted = 0
            case storesApplied = 1
            case foldersApplied = 2
        }
        let owner: Owner
        let operationId: UUID
        let manifestSHA256: String
        let phase: Phase
    }

    enum Failure: Error {
        case invalid, stale, unavailable
    }

    private static let lock = NSLock()
    private static let limit = 4096
    let directory: URL
    let owner: Owner

    // Keep the original directory alive across confirmation and both
    // transactions. A replacement at the same path must not inherit a lease.
    final class DirectoryLease {
        let fd: Int32

        init?(_ url: URL) {
            guard url.isFileURL, (url.host ?? "").isEmpty, !url.path.utf8.contains(0) else { return nil }
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            self.fd = fd
        }

        func matches(_ url: URL) -> Bool {
            var held = stat()
            var current = stat()
            return fstat(self.fd, &held) == 0 && lstat(url.path, &current) == 0
                && current.st_mode & S_IFMT == S_IFDIR
                && held.st_dev == current.st_dev && held.st_ino == current.st_ino
        }

        deinit { _ = close(self.fd) }
    }

    private let lease: DirectoryLease?

    init(directory: URL, owner: Owner) {
        self.directory = directory
        self.owner = owner
        self.lease = DirectoryLease(directory)
    }

    // Legacy marker slot. Never infer ownership from this name alone.
    private var name: String {
        let record = String(UInt64(bitPattern: self.owner.recordId), radix: 16)
        return (self.owner.isTesting ? "test-" : "production-") + record + ".json"
    }

    private typealias OwnedEntry = (intent: Intent, info: stat)

    private func withDirectory<T>(_ action: (Int32) throws -> T) throws -> T {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let lease = self.lease, lease.matches(self.directory) else { throw Failure.unavailable }
        return try action(lease.fd)
    }

    private func locked<T>(_ action: (Int32, OwnedEntry?) throws -> T) throws -> T {
        try self.withDirectory { fd in
            try action(fd, self.readOwned(fd, name: self.name))
        }
    }

    // Permission checks and staging may take time. Revalidate the exact entry
    // after them, including the case where the slot was originally empty.
    private func matches(_ directory: Int32, name: String, expected: stat?) -> Bool {
        var current = stat()
        guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT && expected == nil
        }
        guard let expected else { return false }
        return Self.sameEntry(expected, current)
    }

    private func record(_ directory: Int32, name: String) throws -> (data: Data, info: stat)? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT, self.lease?.matches(self.directory) == true, self.matches(directory, name: name, expected: nil) { return nil }
            throw Failure.unavailable
        }
        defer { _ = close(fd) }
        var info = stat()
        var entry = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == entry.st_dev, info.st_ino == entry.st_ino,
              info.st_size > 0, info.st_size <= Self.limit else { throw Failure.invalid }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let start = bytes.baseAddress else { return -1 }
            return Darwin.read(fd, start, bytes.count)
        }
        var extra: UInt8 = 0
        guard count == data.count, Darwin.read(fd, &extra, 1) == 0 else { throw Failure.invalid }
        guard self.lease?.matches(self.directory) == true,
              fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              Self.sameEntry(info, entry) else { throw Failure.stale }
        return (data, info)
    }

    // Codable deliberately tolerates extra keys. A destructive operation
    // must not take ownership of an unknown version of a continuity record.
    private static func known(_ data: Data, keys: Set<String>) -> Bool {
        guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let owner = fields["owner"] as? [String: Any] else { return false }
        return Set(fields.keys) == keys && Set(owner.keys) == ["peerId", "recordId", "isTesting"]
    }

    private func readOwned(_ directory: Int32, name: String, skipForeign: Bool = false) throws -> OwnedEntry? {
        guard let (data, info) = try self.record(directory, name: name) else { return nil }
        guard Self.known(data, keys: ["owner", "operationId", "manifestSHA256", "phase"]),
              let value = try? JSONDecoder().decode(Intent.self, from: data),
              Self.valid(value.manifestSHA256) else { throw Failure.invalid }
        if value.owner != self.owner {
            if skipForeign { return nil }
            throw Failure.invalid
        }
        // Old scratch files may predate the protection policy. Never use an
        // unprotected committed marker to authorize a new transaction.
        if name == self.name && self.directory.lastPathComponent != Self.legacyImportRoot {
            try Self.verifyProtection(self.directory.appendingPathComponent(name))
        }
        return (value, info)
    }

    private static func sameEntry(_ original: stat, _ current: stat) -> Bool {
        return current.st_dev == original.st_dev && current.st_ino == original.st_ino
            && current.st_nlink == 1 && current.st_size == original.st_size
            && current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec
            && current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
    }

    private static func valid(_ digest: String) -> Bool {
        return digest.utf8.count == 64 && digest.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    private func save<T: Codable & Equatable>(_ value: T, directory: Int32, replacing previous: stat?, allowed: () -> Bool) throws -> T {
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= Self.limit else { throw Failure.invalid }
        let temporary = UUID().uuidString + ".tmp"
        var url = self.directory.appendingPathComponent(temporary)
        guard self.lease?.matches(self.directory) == true else { throw Failure.stale }
        try bytes.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
        let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { _ = close(fd) }
        var written = stat()
        guard fstat(fd, &written) == 0, (written.st_mode & S_IFMT) == S_IFREG,
              written.st_nlink == 1, written.st_size == bytes.count else { throw Failure.invalid }
        var installed = false
        defer {
            var entry = stat()
            if !installed, fstatat(directory, temporary, &entry, AT_SYMLINK_NOFOLLOW) == 0,
               entry.st_dev == written.st_dev, entry.st_ino == written.st_ino, entry.st_nlink == 1 {
                _ = unlinkat(directory, temporary, 0)
            }
        }
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try url.setResourceValues(flags)
        try Self.verifyProtection(url)
        guard fsync(fd) == 0, self.lease?.matches(self.directory) == true,
              let verified = try self.record(directory, name: temporary), verified.data == bytes,
              try JSONDecoder().decode(T.self, from: verified.data) == value,
              verified.info.st_dev == written.st_dev, verified.info.st_ino == written.st_ino,
              allowed(), self.lease?.matches(self.directory) == true,
              self.matches(directory, name: temporary, expected: verified.info),
              self.matches(directory, name: self.name, expected: previous),
              renameat(directory, temporary, directory, self.name) == 0 else { throw Failure.unavailable }
        installed = true
        let destination = self.directory.appendingPathComponent(self.name)
        try Self.verifyProtection(destination)
        guard try self.record(directory, name: self.name)?.data == bytes else { throw Failure.unavailable }
        return value
    }

    // Build203 keeps clear and import interruption records in two distinct
    // support directories. A legacy record can only block work or warn about
    // it. It cannot grant access, replay a deletion or install preferences.
    private static let legacyImportRoot = "JerkgramArchiveContinuity"
    private static let clearRoot = "JerkgramClearContinuity"

    private static func existing(_ component: String, owner: Owner, base: URL) throws -> Self? {
        let directory = base.appendingPathComponent(component, isDirectory: true)
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        let journal = Self(directory: directory, owner: owner)
        guard info.st_mode & S_IFMT == S_IFDIR, journal.lease?.matches(directory) == true else { throw Failure.invalid }
        return journal
    }

    static func legacyImport(owner: Owner, base: URL) throws -> Intent? {
        try existing(legacyImportRoot, owner: owner, base: base)?.pending()
    }

    // Completing a new import cannot dismiss the record for another archive.
    func finishLegacy(_ previous: Intent, matching marker: Intent, allowed: () -> Bool) throws {
        guard marker.owner == self.owner, marker.phase == .storesApplied,
              previous.owner == self.owner, previous.manifestSHA256 == marker.manifestSHA256,
              try self.pending() == marker else { throw Failure.stale }
        if let legacy = try Self.existing(Self.legacyImportRoot, owner: self.owner, base: self.directory.deletingLastPathComponent()) {
            try legacy.remove(previous, phase: previous.phase, allowed: allowed)
        }
    }

    struct Clear: Codable, Equatable {
        static let categories: Set<String> = ["messages", "profiles", "media", "verifiedMessages",
                                              "unlinkedMessages", "unlinkedEntries", "verifiedMedia", "unlinkedMedia",
                                              "capturedMedia", "linkedAttachments", "verifiedProfiles"]
        let owner: Owner
        let operationId: UUID
        let pendingCategories: Set<String>
        let selectedCategories: Set<String>

        var includesPendingProfiles: Bool {
            self.pendingCategories.contains("profiles") || self.pendingCategories.contains("verifiedProfiles")
        }
    }

    private func clearRecord(_ fd: Int32) throws -> (intent: Clear, info: stat)? {
        guard self.directory.lastPathComponent == Self.clearRoot else { throw Failure.invalid }
        guard let (data, info) = try self.record(fd, name: self.name) else { return nil }
        guard Self.known(data, keys: ["owner", "operationId", "pendingCategories", "selectedCategories"]),
              let value = try? JSONDecoder().decode(Clear.self, from: data), value.owner == self.owner,
              !value.pendingCategories.isEmpty, value.pendingCategories.isSubset(of: Clear.categories),
              value.selectedCategories.isSubset(of: value.pendingCategories) else { throw Failure.invalid }
        return (value, info)
    }

    static func pendingClear(owner: Owner, base: URL) throws -> Clear? {
        guard let journal = try existing(clearRoot, owner: owner, base: base) else { return nil }
        return try journal.withDirectory { fd in try journal.clearRecord(fd)?.intent }
    }

    static func canTransfer(owner: Owner, base: URL) -> Bool {
        do { return try pendingClear(owner: owner, base: base) == nil }
        catch { return false }
    }

    static func beginClear(owner: Owner, base: URL, selecting categories: Set<String>, replacing expected: Clear?,
                           allowed: () -> Bool) throws -> (Self, Clear) {
        guard !categories.isEmpty, categories.isSubset(of: Clear.categories), allowed() else { throw Failure.invalid }
        let directory = base.appendingPathComponent(clearRoot, isDirectory: true)
        if try existing(clearRoot, owner: owner, base: base) == nil {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.protectionKey: FileProtectionType.complete])
        }
        let journal = Self(directory: directory, owner: owner)
        return try journal.withDirectory { fd in
            let current = try journal.clearRecord(fd)
            guard current?.intent == expected, allowed() else { throw Failure.stale }
            let pending = categories.union(expected?.pendingCategories ?? [])
            // A full clear covers an interrupted subset. The converse must
            // never acknowledge an unfinished file or imported-history clear.
            var selected = categories
            for (full, subset) in [("messages", "verifiedMessages"), ("messages", "unlinkedMessages"),
                                   ("messages", "unlinkedEntries"), ("unlinkedMessages", "unlinkedEntries"),
                                   ("verifiedMessages", "unlinkedEntries"), ("media", "verifiedMedia"),
                                   ("media", "unlinkedMedia"), ("verifiedMedia", "unlinkedMedia"),
                                   ("media", "capturedMedia"), ("verifiedMedia", "capturedMedia"),
                                   ("unlinkedMedia", "capturedMedia"), ("media", "linkedAttachments"),
                                   ("verifiedMedia", "linkedAttachments"),
                                   ("profiles", "verifiedProfiles")] {
                if categories.contains(full), pending.contains(subset) { selected.insert(subset) }
            }
            let value = Clear(owner: owner, operationId: UUID(), pendingCategories: pending, selectedCategories: selected)
            return (journal, try journal.save(value, directory: fd, replacing: current?.info, allowed: allowed))
        }
    }

    // Dismiss only the outer notice. The marker is the
    // only file this action can touch. Never retry a deletion, infer success,
    // or create a replacement marker if the original disappeared.
    static func dismissClear(owner: Owner, base: URL, expected: Clear, allowed: () -> Bool) throws {
        guard expected.owner == owner, allowed(), let journal = try existing(clearRoot, owner: owner, base: base) else {
            throw Failure.stale
        }
        try journal.withDirectory { fd in
            guard let current = try journal.clearRecord(fd), current.intent == expected,
                  journal.lease?.matches(journal.directory) == true,
                  journal.matches(fd, name: journal.name, expected: current.info), allowed() else { throw Failure.stale }
            guard unlinkat(fd, journal.name, 0) == 0 else { throw Failure.unavailable }
        }
    }

    func finishClear(_ intent: Clear, allowed: () -> Bool) throws {
        try self.withDirectory { fd in
            guard let current = try self.clearRecord(fd), current.intent == intent,
                  !intent.selectedCategories.isEmpty, allowed() else { throw Failure.stale }
            let remaining = intent.pendingCategories.subtracting(intent.selectedCategories)
            if remaining.isEmpty {
                guard self.lease?.matches(self.directory) == true,
                      self.matches(fd, name: self.name, expected: current.info),
                      unlinkat(fd, self.name, 0) == 0 else { throw Failure.unavailable }
            } else {
                let value = Clear(owner: self.owner, operationId: intent.operationId,
                                  pendingCategories: remaining, selectedCategories: [])
                _ = try self.save(value, directory: fd, replacing: current.info, allowed: allowed)
            }
        }
    }

    struct Sweep: Equatable {
        var inspected = 0
        var reclaimedBytes: Int64 = 0
        var incomplete = false
    }

    struct ScratchPreview {
        fileprivate struct Candidate {
            let name: String
            let info: stat
            let intent: Intent
        }

        fileprivate let lease: DirectoryLease
        fileprivate let owner: Owner
        fileprivate let marker: Intent?
        fileprivate var files: [Candidate] = []
        fileprivate var inspected = 0
        fileprivate(set) var scanFailed = false
        fileprivate(set) var eligibleBytes: Int64 = 0
        var hasMore: Bool { self.eligibleBytes > self.bytes }
        var incomplete: Bool { self.scanFailed || self.hasMore }
        var interrupted: Bool { self.marker != nil }
        var pending: Intent? { self.marker }
        var phase: Intent.Phase? { self.marker?.phase }
        var bytes: Int64 { self.files.reduce(0) { $0 + Int64($1.info.st_size) } }
    }

    // A missing root is normal on a clean install. Inaccessible metadata
    // must not masquerade as zero bytes or an absent recovery marker.
    static func existingSettings(owner: Owner, base: URL) throws -> Self? {
        guard let value = try existing("JerkgramSettingsImport", owner: owner, base: base) else { return nil }
        try Self.verifyProtection(value.directory)
        return value
    }

    // Read a bounded snapshot only on the Data page. Never
    // expose filenames or count the intent itself towards reclaimable space.
    func settingsScratch(now: Date = Date(), allowed: () -> Bool = { true }) throws -> ScratchPreview {
        guard allowed() else { throw Failure.stale }
        guard self.directory.lastPathComponent == "JerkgramSettingsImport" else { throw Failure.invalid }
        guard let lease = self.lease else { throw Failure.unavailable }
        let marker = try self.pending()
        var preview = ScratchPreview(lease: lease, owner: self.owner, marker: marker)
        // Bound retained candidates, not unrelated entries. Scan on the
        // cancellable worker without holding the cross-account writer lock.
        let interrupted = Atomic(value: false)
        guard let files = FileManager.default.enumerator(at: self.directory, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles], errorHandler: { _, _ in
            _ = interrupted.swap(true)
            return false
        }) else { throw Failure.unavailable }
        for case let file as URL in files {
            guard allowed() else { throw Failure.stale }
            preview.inspected += 1
            let name = file.lastPathComponent
            guard file.pathExtension == "tmp", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  name == id.uuidString + ".tmp" else { continue }
            // Count all eligible bytes, but retain only the batch that will
            // be confirmed. A broken entry is not evidence of an empty store.
            let owned: (intent: Intent, info: stat)
            do {
                guard let entry = try self.readOwned(lease.fd, name: name, skipForeign: true) else { continue }
                owned = entry
            } catch {
                preview.scanFailed = true
                continue
            }
            let modified = Double(owned.info.st_mtimespec.tv_sec) + Double(owned.info.st_mtimespec.tv_nsec) / 1e9
            guard now.timeIntervalSince1970 - modified >= 86400 else { continue }
            let (total, overflow) = preview.eligibleBytes.addingReportingOverflow(Int64(owned.info.st_size))
            guard !overflow else { throw Failure.invalid }
            preview.eligibleBytes = total
            guard preview.files.count < 128 else { continue }
            preview.files.append(.init(name: name, info: owned.info, intent: owned.intent))
        }
        guard allowed(), try self.pending() == marker else { throw Failure.stale }
        if interrupted.with({ $0 }) { preview.scanFailed = true }
        return preview
    }

    func reclaim(_ preview: ScratchPreview, allowed: () -> Bool = { true }) throws -> Sweep {
        guard self.directory.lastPathComponent == "JerkgramSettingsImport", preview.owner == self.owner,
              preview.lease.matches(self.directory) else { throw Failure.invalid }
        return try self.locked { directory, marker in
            guard marker?.intent == preview.marker, allowed() else { throw Failure.stale }
            var sweep = Sweep(inspected: preview.inspected, incomplete: preview.scanFailed)
            for file in preview.files {
                guard allowed() else { sweep.incomplete = true; break }
                let name = file.name
                guard let owned = try? self.readOwned(directory, name: name), owned.intent == file.intent,
                      Self.sameEntry(file.info, owned.info), allowed(),
                      self.lease?.matches(self.directory) == true,
                      self.matches(directory, name: self.name, expected: marker?.info),
                      self.matches(directory, name: name, expected: owned.info),
                      unlinkat(directory, name, 0) == 0 else {
                    sweep.incomplete = true
                    continue
                }
                sweep.reclaimedBytes += Int64(owned.info.st_size)
            }
            return sweep
        }
    }

    func pending() throws -> Intent? {
        return try self.locked { _, current in current?.intent }
    }

    // After independent admission and fresh explicit confirmation. A prior
    // interrupted operation can only be superseded if it is still the exact
    // marker seen by the caller when presenting that confirmation.
    func beginConfirmed(_ inspection: DocumentArchiveInspection, replacing previous: Intent?, allowed: () -> Bool = { true }) throws -> Intent {
        guard case let .inventoryMatched(_, _, _, digest) = inspection, Self.valid(digest) else { throw Failure.invalid }
        return try self.locked { fd, current in
            guard current?.intent == previous, allowed() else { throw Failure.stale }
            return try self.save(Intent(owner: self.owner, operationId: UUID(), manifestSHA256: digest, phase: .mutationStarted), directory: fd, replacing: current?.info, allowed: allowed)
        }
    }

    func advance(_ intent: Intent, to phase: Intent.Phase, allowed: () -> Bool = { true }) throws -> Intent {
        return try self.locked { fd, current in
            guard let current, current.intent == intent, allowed(), phase.rawValue == intent.phase.rawValue + 1 else { throw Failure.stale }
            return try self.save(Intent(owner: self.owner, operationId: intent.operationId, manifestSHA256: intent.manifestSHA256, phase: phase), directory: fd, replacing: current.info, allowed: allowed)
        }
    }

    // The settings transfer now commits its organization before defaults.
    // Its marker must never complete a different full archive workflow.
    func finishSettings(_ intent: Intent, allowed: () -> Bool = { true }) throws {
        guard self.directory.lastPathComponent == "JerkgramSettingsImport" else { throw Failure.invalid }
        try self.remove(intent, phase: .storesApplied, allowed: allowed)
    }

    // Only for a unique TempBox allocation owned by this operation.
    static func protectScratch(_ directory: URL) throws {
        var url = directory
        guard let lease = DirectoryLease(url), lease.matches(url) else { throw Failure.unavailable }
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try url.setResourceValues(flags)
        guard lease.matches(url) else { throw Failure.stale }
        try Self.verifyProtection(url)
    }

    private static func verifyProtection(_ url: URL) throws {
        #if os(iOS) && !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.protectionKey] as? FileProtectionType == .complete,
              try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw Failure.unavailable
        }
        #endif
    }

    static func settings(owner: Owner, base: URL) throws -> Self {
        var url = base.appendingPathComponent("JerkgramSettingsImport", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        let journal = Self(directory: url, owner: owner)
        guard journal.lease?.matches(url) == true else { throw Failure.unavailable }
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try url.setResourceValues(flags)
        try Self.verifyProtection(url)
        guard journal.lease?.matches(url) == true else { throw Failure.stale }
        return journal
    }

    func finish(_ intent: Intent, allowed: () -> Bool = { true }) throws {
        try self.remove(intent, phase: .foldersApplied, allowed: allowed)
    }

    private func remove(_ intent: Intent, phase: Intent.Phase, allowed: () -> Bool) throws {
        try self.locked { fd, current in
            guard let current, current.intent == intent, intent.phase == phase,
                  allowed(), self.lease?.matches(self.directory) == true,
                  self.matches(fd, name: self.name, expected: current.info) else { throw Failure.stale }
            guard unlinkat(fd, self.name, 0) == 0 else { throw Failure.unavailable }
        }
    }
}
