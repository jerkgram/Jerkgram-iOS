import Foundation
#if os(iOS)
import CryptoKit
import Security
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

typealias JerkgramAtomicPublish = (() throws -> Void) throws -> Void

/// Owned internal files only; never apply this policy to a user-selected
/// export destination or the whole Documents directory.
enum JerkgramStorageBackupPolicy: Equatable {
    case durable
    case disposable
}

enum JerkgramPrivateStorage {
    private static let writeLock = NSLock()

    static func directory(_ url: URL, backup: JerkgramStorageBackupPolicy = .durable) throws {
        #if os(iOS)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try self.protect(url, backup: backup)
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    static func protect(_ url: URL, backup: JerkgramStorageBackupPolicy = .durable) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        var ownedURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = backup == .disposable
        try ownedURL.setResourceValues(values)
        #endif
    }

    /// The caller may validate a retention/owner revision immediately before
    /// atomic publication, without holding its policy lock during encoding,
    /// file creation, protection or fsync.
    static func write(_ data: Data, to url: URL, backup: JerkgramStorageBackupPolicy = .durable) throws {
        try self.write(data, to: url, backup: backup, publish: nil)
    }

    fileprivate static func write(_ data: Data, to url: URL,
                                  backup: JerkgramStorageBackupPolicy = .durable,
                                  publish: JerkgramAtomicPublish?) throws {
        #if os(iOS)
        let options: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication
        #else
        let options: Data.WritingOptions = []
        #endif
        self.writeLock.lock()
        defer { self.writeLock.unlock() }
        let stage = url.deletingLastPathComponent().appendingPathComponent(".private-write-" + url.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: stage) }
        try data.write(to: stage, options: options)
        try self.protect(stage, backup: .disposable)
        let handle = try FileHandle(forWritingTo: stage)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        // Apply final backup disposition only after syncing the staged
        // complete bytes. Failure leaves the prior canonical untouched.
        try self.protect(stage, backup: backup)
        let commit = {
            guard rename(stage.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        if let publish { try publish(commit) } else { try commit() }
    }

    struct FileIdentity: Equatable {
        let size: UInt64
        let inode: UInt64?
        let device: UInt64?
        let modified: Date?

        var isVerifiable: Bool { inode != nil && device != nil && modified != nil }
    }

    static func attributesIfExists(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    static func fileIdentity(_ url: URL) throws -> FileIdentity? {
        guard let attributes = try self.attributesIfExists(url) else { return nil }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        return FileIdentity(size: size.uint64Value, inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            device: (attributes[.systemNumber] as? NSNumber)?.uint64Value,
            modified: attributes[.modificationDate] as? Date)
    }

    static func fileSize(_ url: URL) throws -> UInt64? {
        return try self.fileIdentity(url)?.size
    }

    /// Repair only known durable/derived owners, including inactive account
    /// directories. No payload read, no migration, no directory creation.
    /// Run off the main/capture queues; denied or missing paths stay untouched.
    static func repairKnownBackupPolicies(root: URL) {
        #if os(iOS)
        func repair(_ url: URL, type: FileAttributeType, backup: JerkgramStorageBackupPolicy) -> Bool {
            guard let attributes = try? self.attributesIfExists(url),
                  attributes[.type] as? FileAttributeType == type else { return false }
            do { try self.protect(url, backup: backup); return true }
            catch { return false }
        }
        func children(_ directory: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? []
        }
        guard repair(root, type: .typeDirectory, backup: .durable) else { return }
        let accounts = root.appendingPathComponent("accounts", isDirectory: true)
        if repair(accounts, type: .typeDirectory, backup: .durable) {
            for account in children(accounts) where Int64(account.lastPathComponent) != nil {
                guard repair(account, type: .typeDirectory, backup: .durable) else { continue }
                for name in ["events.jsonl", "retention.json"] {
                    _ = repair(account.appendingPathComponent(name), type: .typeRegular, backup: .durable)
                }
                _ = repair(account.appendingPathComponent("events.index.jsonl"), type: .typeRegular, backup: .disposable)
            }
        }
        #endif
    }


}

// The intermediate local remediation wrote JG1 records. Ordinary current
// JSONL is the public Build200 representation and never needs a key.
enum JerkgramLegacyArchiveMigration {
    static let marker = Data("JG1:".utf8)
    static let maximumPlaintextFrameBytes = 64 * 1024 * 1024
    static let maximumLegacyFrameBytes = maximumPlaintextFrameBytes * 2

    static func isLegacyEncryptedPrefix(_ prefix: Data) -> Bool {
        return !prefix.isEmpty && self.marker.starts(with: prefix)
    }

    /// Transactional format conversion. The production decoder authenticates
    /// each old frame with its existing AES-GCM key. A decoder seam permits
    /// host tests of failure/atomicity without claiming a crypto test.
    static func convert(source: URL, accountPeerId: Int64, decodeFrame: (Data) throws -> Data,
                        beforePublish: () throws -> Void = {}) throws {
        let decoder = JSONDecoder()
        let stage = source.deletingLastPathComponent().appendingPathComponent(".events-migration-to-jsonl")
        defer { try? FileManager.default.removeItem(at: stage) }
        try JerkgramPrivateStorage.write(Data(), to: stage, backup: .disposable)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: stage)
        defer { try? output.close() }
        var pending = Data()
        var identities = Set<JerkgramEventId>()
        var written: UInt64 = 0
        while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
            pending.append(chunk)
            while let end = pending.firstIndex(of: 0x0a) {
                let frame = Data(pending[...end])
                pending.removeSubrange(...end)
                guard frame.count <= self.maximumLegacyFrameBytes, frame.starts(with: self.marker) else {
                    throw JerkgramCoreError.invalidArchiveStorageFormat
                }
                let plaintext = try decodeFrame(frame)
                guard plaintext.count <= self.maximumPlaintextFrameBytes,
                      !plaintext.contains(0x0a), !plaintext.contains(0x0d) else {
                    throw JerkgramCoreError.invalidArchiveStorageFormat
                }
                let event = try decoder.decode(JerkgramCanonicalEvent.self, from: plaintext)
                guard event.schemaVersion == 1, event.accountPeerId == accountPeerId else {
                    throw JerkgramCoreError.invalidArchiveStorageFormat
                }
                guard identities.insert(event.eventId).inserted else { throw JerkgramCoreError.duplicateEvent(event.eventId) }
                try output.write(contentsOf: plaintext)
                try output.write(contentsOf: Data([0x0a]))
                written += UInt64(plaintext.count + 1)
            }
            guard pending.count <= self.maximumLegacyFrameBytes else { throw CocoaError(.fileReadTooLarge) }
        }
        // Never discard a corrupt/incomplete encrypted tail or convert an
        // unknown/missing-key file into an empty plaintext archive.
        guard pending.isEmpty, !identities.isEmpty else { throw JerkgramCoreError.invalidArchiveStorageFormat }
        try output.synchronize()
        try output.close()
        guard try JerkgramPrivateStorage.fileSize(stage) == written else { throw CocoaError(.fileWriteUnknown) }
        try JerkgramPrivateStorage.protect(stage, backup: .durable)
        // Source remains untouched until all old frames authenticated and the
        // new complete bytes are synced and ready for same-volume rename.
        try beforePublish()
        guard rename(stage.path, source.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

#if os(iOS)
/// Read-only backwards compatibility for the unapproved intermediate local
/// AES-GCM format. No key creation, update or deletion. No new encrypted writes.
private enum JerkgramLegacyArchiveCipher {
    private static let service = "Jerkgram.PrivateArchive.AEAD.v1"

    static func existingKey(account: Int64) throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.service,
            kSecAttrAccount as String: String(account),
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else {
            throw JerkgramCoreError.legacyArchiveKeyUnavailable
        }
        return SymmetricKey(data: data)
    }

    static func open(_ frame: Data, key: SymmetricKey, account: Int64) throws -> Data {
        let marker = JerkgramLegacyArchiveMigration.marker
        guard frame.starts(with: marker), frame.last == 0x0a,
              let combined = Data(base64Encoded: Data(frame.dropFirst(marker.count).dropLast())) else {
            throw JerkgramCoreError.invalidArchiveStorageFormat
        }
        let aad = Data("Jerkgram.PrivateArchive.v1:\(account):events".utf8)
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }
}
#endif

public protocol JerkgramEventStore {
    func append(_ event: JerkgramCanonicalEvent) throws
    func events(accountPeerId: Int64, chatPeerId: Int64?) throws -> [JerkgramCanonicalEvent]
    func replaceAtomically(accountPeerId: Int64, events: [JerkgramCanonicalEvent]) throws
}

public final class JerkgramJSONLEventStore: JerkgramEventStore {
    private struct AccountIndexState {
        var records: [JerkgramCanonicalEventIndexRecord]
        var recordsByEventId: [JerkgramEventId: JerkgramCanonicalEventIndexRecord]
        var recordsByChat: [Int64: [JerkgramCanonicalEventIndexRecord]]
        var canonicalLength: UInt64
    }

    private static let sharedLock = NSRecursiveLock()
    private static var sharedIndexStates: [String: AccountIndexState] = [:]
    // Shared-lock protected metadata only; never retain an archive key.
    private static var preparedAccounts: [String: JerkgramPrivateStorage.FileIdentity] = [:]
    private static var verifiedPlaintext: [String: JerkgramPrivateStorage.FileIdentity] = [:]

    private let rootURL: URL
    private let requiresActiveOwner: Bool
    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder

    public convenience init(rootURL: URL) {
        self.init(rootURL: rootURL, recorderOwned: false)
    }

    fileprivate init(rootURL: URL, recorderOwned: Bool) {
        self.rootURL = rootURL
        let standard = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Jerkgram", isDirectory: true).standardizedFileURL.path
        self.requiresActiveOwner = !recorderOwned && rootURL.standardizedFileURL.path == standard
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
    }

    fileprivate func discardMemoryState(accountPeerId: Int64) {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        let key = self.stateKey(accountPeerId)
        Self.sharedIndexStates.removeValue(forKey: key)
        Self.preparedAccounts.removeValue(forKey: key)
        Self.verifiedPlaintext.removeValue(forKey: key)
    }

    fileprivate func prepareArchiveProtection(accountPeerId: Int64) throws {
        // If there is no archive yet, do not manufacture an account directory
        // or key at launch. Durable user archives remain backup-eligible.
        if let attributes = try JerkgramPrivateStorage.attributesIfExists(self.rootURL) {
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw CocoaError(.fileReadUnknown) }
            try JerkgramPrivateStorage.protect(self.rootURL)
        }
        guard try JerkgramPrivateStorage.fileSize(self.accountURL(accountPeerId)) != nil else { return }
        try self.prepareStorageLocked(accountPeerId)
        _ = try self.ensureIndexLocked(accountPeerId)
    }

    /// Serialize a complete read/modify/replace operation with all JSONL
    /// writers, including other store instances and rollback calls.
    public func withExclusiveAccess<T>(_ body: () throws -> T) rethrows -> T {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        return try body()
    }

    public func append(_ event: JerkgramCanonicalEvent) throws {
        try self.appendBatch([event])
    }

    public func appendBatch(_ events: [JerkgramCanonicalEvent]) throws {
        try self.appendBatch(events, allowExistingIdentical: false)
    }

    public func appendBatchRecovering(_ events: [JerkgramCanonicalEvent]) throws {
        try self.appendBatch(events, allowExistingIdentical: true)
    }

    private func appendBatch(
        _ events: [JerkgramCanonicalEvent],
        allowExistingIdentical: Bool
    ) throws {
        guard !events.isEmpty else { return }
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }

        var accountOrder: [Int64] = []
        var grouped: [Int64: [JerkgramCanonicalEvent]] = [:]
        for event in events {
            if grouped[event.accountPeerId] == nil {
                accountOrder.append(event.accountPeerId)
            }
            grouped[event.accountPeerId, default: []].append(event)
        }
        for accountPeerId in accountOrder {
            guard let accountEvents = grouped[accountPeerId] else { continue }
            try self.appendLocked(
                accountPeerId: accountPeerId,
                events: accountEvents,
                allowExistingIdentical: allowExistingIdentical
            )
        }
    }

    /// Archive retry is append-only. Existing identities and all newly captured
    /// events survive a process death; callers never restore an old snapshot.
    /// Validate the complete incoming batch before the first append.
    public func mergeArchiveEvents(accountPeerId: Int64, events: [JerkgramCanonicalEvent]) throws {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        for event in events {
            guard event.schemaVersion == 1 else { throw JerkgramCoreError.unsupportedSchemaVersion(event.schemaVersion) }
            guard event.accountPeerId == accountPeerId else {
                throw JerkgramCoreError.accountScopeMismatch(expected: accountPeerId, actual: event.accountPeerId)
            }
        }
        // Recovering capture append can intentionally operate without a warm
        // index. Import must build it first to deduplicate against all history.
        _ = try self.ensureIndexLocked(accountPeerId)
        try self.appendLocked(accountPeerId: accountPeerId, events: events, allowExistingIdentical: true)
    }

    public func indexRecords(
        accountPeerId: Int64,
        chatPeerId: Int64,
        afterSequence: Int64? = nil,
        throughSequence: Int64? = nil
    ) throws -> [JerkgramCanonicalEventIndexRecord] {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        let state = try self.ensureIndexLocked(accountPeerId)
        return self.filteredRecords(
            state.recordsByChat[chatPeerId] ?? [],
            chatPeerId: chatPeerId,
            afterSequence: afterSequence,
            throughSequence: throughSequence
        )
    }

    public func readyIndexRecords(
        accountPeerId: Int64,
        chatPeerId: Int64,
        afterSequence: Int64? = nil,
        throughSequence: Int64? = nil
    ) throws -> [JerkgramCanonicalEventIndexRecord] {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        guard let state = try self.readyIndexLocked(accountPeerId) else {
            throw JerkgramCoreError.indexNotReady(accountPeerId)
        }
        return self.filteredRecords(
            state.recordsByChat[chatPeerId] ?? [],
            chatPeerId: chatPeerId,
            afterSequence: afterSequence,
            throughSequence: throughSequence
        )
    }

    private func filteredRecords(
        _ records: [JerkgramCanonicalEventIndexRecord],
        chatPeerId: Int64,
        afterSequence: Int64?,
        throughSequence: Int64?
    ) -> [JerkgramCanonicalEventIndexRecord] {
        // All callers pass one account's recordsByChat bucket. Construction,
        // index reload and append/merge maintain (sequence, eventId) ordering.
        // Reuse that ordering and avoid rescanning/sorting an unchanged prefix
        // for canonical index range queries. Persistent data is untouched.
        let lower = afterSequence.map { self.sequenceUpperBound(records, $0) } ?? 0
        let upper = throughSequence.map { self.sequenceUpperBound(records, $0) } ?? records.count
        guard lower < upper else { return [] }
        return Array(records[lower..<upper])
    }

    private func sequenceUpperBound(
        _ records: [JerkgramCanonicalEventIndexRecord],
        _ sequence: Int64
    ) -> Int {
        var lower = 0
        var upper = records.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if records[middle].sequence <= sequence {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    public func events(accountPeerId: Int64, chatPeerId: Int64?) throws -> [JerkgramCanonicalEvent] {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        if let chatPeerId {
            let state = try self.ensureIndexLocked(accountPeerId)
            let handle = try FileHandle(forReadingFrom: self.accountURL(accountPeerId))
            defer { try? handle.close() }
            return try state.records.lazy.filter { $0.chatPeerId == chatPeerId }.map {
                try self.readEvent(handle: handle, record: $0)
            }.sorted { lhs, rhs in
                if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
                return lhs.eventId < rhs.eventId
            }
        }
        return try self.loadAccount(accountPeerId).sorted { lhs, rhs in
            if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
            return lhs.eventId < rhs.eventId
        }
    }

    public func eventPage(
        accountPeerId: Int64,
        chatPeerId: Int64,
        beforeSequence: Int64? = nil,
        beforeEventId: JerkgramEventId? = nil,
        limit: Int = 250
    ) throws -> [JerkgramCanonicalEvent] {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        guard limit > 0 else { return [] }
        let state = try self.ensureIndexLocked(accountPeerId)
        let chatRecords = state.recordsByChat[chatPeerId] ?? []
        let upperBound = self.pageUpperBound(
            records: chatRecords,
            beforeSequence: beforeSequence,
            beforeEventId: beforeEventId
        )
        let lowerBound = max(0, upperBound - limit)
        let records = chatRecords[lowerBound..<upperBound].reversed()
        guard !records.isEmpty else { return [] }
        let handle = try FileHandle(forReadingFrom: self.accountURL(accountPeerId))
        defer { try? handle.close() }
        return try records.map { try self.readEvent(handle: handle, record: $0) }
    }

    public func replaceAtomically(accountPeerId: Int64, events: [JerkgramCanonicalEvent]) throws {
        try self.replaceAtomically(accountPeerId: accountPeerId, events: events, publish: nil)
    }

    fileprivate func replaceAtomically(accountPeerId: Int64, events: [JerkgramCanonicalEvent],
                                       publish: JerkgramAtomicPublish?) throws {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        for event in events where event.accountPeerId != accountPeerId {
            throw JerkgramCoreError.accountScopeMismatch(expected: accountPeerId, actual: event.accountPeerId)
        }
        var identities = Set<JerkgramEventId>()
        for event in events {
            guard identities.insert(event.eventId).inserted else {
                throw JerkgramCoreError.duplicateEvent(event.eventId)
            }
        }
        let ordered = events.sorted { lhs, rhs in
            if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
            return lhs.eventId < rhs.eventId
        }
        try self.prepareStorageLocked(accountPeerId)
        try self.validateExistingCanonicalForReplacementLocked(accountPeerId)
        let (data, state) = try self.canonicalDataAndIndex(events: ordered, accountPeerId: accountPeerId)
        let url = self.accountURL(accountPeerId)
        // The index is disposable. Invalidate it before replacing canonical
        // data so a crash can never pair new JSONL bytes with old metadata.
        Self.sharedIndexStates.removeValue(forKey: self.stateKey(accountPeerId))
        try self.removeIndexIfPresent(accountPeerId)
        try JerkgramPrivateStorage.write(data, to: url, publish: publish)
        // Canonical replacement already committed. A derivative-index error
        // must not report that the canonical write did not happen.
        do {
            try self.publishIndexLocked(accountPeerId: accountPeerId, records: state.records)
        } catch {
            try? self.removeIndexIfPresent(accountPeerId)
        }
        Self.sharedIndexStates[self.stateKey(accountPeerId)] = state
        self.markVerifiedPlaintextLocked(accountPeerId)
        self.rememberPreparedIdentityLocked(accountPeerId)
    }

    /// Scope and policy are checked after staging and before the sole
    /// canonical rename. No physical media/file owner is swept here.
    func expireHistory(accountPeerId: Int64, configuration: JerkgramRetentionConfiguration,
                                  nowMs: Int64, publish: @escaping JerkgramAtomicPublish) throws -> Bool {
        return try self.withExclusiveAccess {
            guard try JerkgramPrivateStorage.fileSize(self.accountURL(accountPeerId)) != nil else { return false }
            let original = try self.events(accountPeerId: accountPeerId, chatPeerId: nil)
            let retained = try JerkgramRetentionEngine.automaticHistoryRetention(events: original, configuration: configuration, nowMs: nowMs)
            guard retained != original else { return false }
            try self.replaceAtomically(accountPeerId: accountPeerId, events: retained, publish: publish)
            return true
        }
    }

    private func appendLocked(
        accountPeerId: Int64,
        events: [JerkgramCanonicalEvent],
        allowExistingIdentical: Bool
    ) throws {
        try self.prepareStorageLocked(accountPeerId)
        // This is the existing worker boundary. A cold or obsolete index
        // must be rebuilt from complete canonical records before retry/dedup;
        // never append against an unvalidated or truncated original.
        var state = try self.ensureIndexLocked(accountPeerId)
        var pendingIds = Set<JerkgramEventId>()
        var newEvents: [JerkgramCanonicalEvent] = []
        for event in events {
            precondition(event.accountPeerId == accountPeerId)
            guard pendingIds.insert(event.eventId).inserted else {
                throw JerkgramCoreError.duplicateEvent(event.eventId)
            }
            if let existingRecord = state.recordsByEventId[event.eventId] {
                let existing = try self.readEvent(accountPeerId: accountPeerId, record: existingRecord)
                if existing == event {
                    if allowExistingIdentical { continue }
                    throw JerkgramCoreError.duplicateEvent(event.eventId)
                } else {
                    throw JerkgramCoreError.conflictingEvent(event.eventId)
                }
            }
            newEvents.append(event)
        }
        guard !newEvents.isEmpty else { return }

        let canonicalURL = self.accountURL(accountPeerId)
        if try JerkgramPrivateStorage.fileSize(canonicalURL) == nil {
            try JerkgramPrivateStorage.write(Data(), to: canonicalURL)
        }
        let previousIdentity = try JerkgramPrivateStorage.fileIdentity(canonicalURL)
        let wasVerified = previousIdentity != nil && Self.verifiedPlaintext[self.stateKey(accountPeerId)] == previousIdentity
        let existingLength = previousIdentity?.size ?? 0
        guard state.canonicalLength == existingLength else {
            throw JerkgramCoreError.invalidArchiveStorageFormat
        }

        var canonicalAppend = Data()
        var newRecords: [JerkgramCanonicalEventIndexRecord] = []
        var nextOffset = state.canonicalLength
        for event in newEvents {
            let line = try self.encodeLine(event, accountPeerId: accountPeerId, index: false)
            let record = try self.indexRecord(
                event: event,
                byteOffset: nextOffset,
                byteLength: UInt64(line.count)
            )
            canonicalAppend.append(line)
            newRecords.append(record)
            nextOffset += UInt64(line.count)
        }

        do {
            let canonicalHandle = try FileHandle(forWritingTo: canonicalURL)
            defer { try? canonicalHandle.close() }
            if #available(iOS 13.4, *) {
                _ = try canonicalHandle.seekToEnd()
                try canonicalHandle.write(contentsOf: canonicalAppend)
            } else {
                canonicalHandle.seekToEndOfFile()
                canonicalHandle.write(canonicalAppend)
            }
            try canonicalHandle.synchronize()
        } catch {
            if let rollbackHandle = try? FileHandle(forWritingTo: canonicalURL) {
                try? rollbackHandle.truncate(atOffset: state.canonicalLength)
                try? rollbackHandle.synchronize()
                try? rollbackHandle.close()
            }
            throw error
        }

        self.rememberPreparedIdentityLocked(accountPeerId)
        if wasVerified && state.canonicalLength == existingLength {
            self.markVerifiedPlaintextLocked(accountPeerId)
        } else {
            Self.verifiedPlaintext.removeValue(forKey: self.stateKey(accountPeerId))
        }

        do {
            try self.appendIndexLocked(accountPeerId: accountPeerId, records: newRecords)
            state.records.append(contentsOf: newRecords)
            for record in newRecords {
                state.recordsByEventId[record.eventId] = record
            }
            for (chatPeerId, unsortedAdditions) in Dictionary(
                grouping: newRecords,
                by: { $0.chatPeerId }
            ) {
                let additions = unsortedAdditions.sorted { self.recordComesEarlier($0, $1) }
                if let first = additions.first,
                   let last = state.recordsByChat[chatPeerId]?.last,
                   self.recordComesEarlier(first, last) {
                    state.recordsByChat[chatPeerId] = self.mergeAscending(
                        state.recordsByChat[chatPeerId] ?? [],
                        additions
                    )
                } else {
                    state.recordsByChat[chatPeerId, default: []].append(contentsOf: additions)
                }
            }
            state.canonicalLength = nextOffset
            Self.sharedIndexStates[self.stateKey(accountPeerId)] = state
        } catch {
            Self.sharedIndexStates.removeValue(forKey: self.stateKey(accountPeerId))
            try? FileManager.default.removeItem(at: self.indexURL(accountPeerId))
            if !allowExistingIdentical { throw error }
        }
    }

    private func ensureIndexLocked(_ accountPeerId: Int64) throws -> AccountIndexState {
        try self.prepareStorageLocked(accountPeerId)
        let canonicalURL = self.accountURL(accountPeerId)
        let canonicalLength = try self.fileSize(canonicalURL)
        let key = self.stateKey(accountPeerId)
        if let state = Self.sharedIndexStates[key], state.canonicalLength == canonicalLength {
            return state
        }
        Self.sharedIndexStates.removeValue(forKey: key)
        if let state = try self.readyIndexLocked(accountPeerId) {
            return state
        }

        let data: Data
        if try JerkgramPrivateStorage.fileSize(canonicalURL) != nil {
            data = try Data(contentsOf: canonicalURL, options: .mappedIfSafe)
        } else {
            data = Data()
        }
        let state = try self.buildIndexState(accountPeerId: accountPeerId, canonicalData: data)
        if state.canonicalLength == UInt64(data.count) { self.markVerifiedPlaintextLocked(accountPeerId) }
        try self.publishIndexLocked(accountPeerId: accountPeerId, records: state.records)
        Self.sharedIndexStates[key] = state
        return state
    }

    private func readyIndexLocked(_ accountPeerId: Int64) throws -> AccountIndexState? {
        try self.prepareStorageLocked(accountPeerId)
        let canonicalLength = try self.fileSize(self.accountURL(accountPeerId))
        let key = self.stateKey(accountPeerId)
        if let state = Self.sharedIndexStates[key], state.canonicalLength == canonicalLength {
            return state
        }
        Self.sharedIndexStates.removeValue(forKey: key)
        guard let records = try? self.loadIndex(accountPeerId: accountPeerId),
           self.isCompleteIndex(records, canonicalLength: canonicalLength),
           records.allSatisfy({ $0.accountPeerId == accountPeerId }),
           Set(records.map(\.eventId)).count == records.count else {
            return nil
        }
        let state = AccountIndexState(
            records: records,
            recordsByEventId: Dictionary(uniqueKeysWithValues: records.map { ($0.eventId, $0) }),
            recordsByChat: self.groupedRecordsByChat(records),
            canonicalLength: canonicalLength
        )
        Self.sharedIndexStates[key] = state
        return state
    }

    private func buildIndexState(accountPeerId: Int64, canonicalData: Data) throws -> AccountIndexState {
        var records: [JerkgramCanonicalEventIndexRecord] = []
        var identities: [JerkgramEventId: JerkgramCanonicalEventIndexRecord] = [:]
        var completeLength: UInt64 = 0
        for range in self.completeLineRanges(canonicalData) {
            let line = canonicalData.subdata(in: range)
            let event = try self.decodeLine(JerkgramCanonicalEvent.self, line, accountPeerId: accountPeerId, index: false)
            guard event.schemaVersion == 1 else {
                throw JerkgramCoreError.unsupportedSchemaVersion(event.schemaVersion)
            }
            guard event.accountPeerId == accountPeerId else {
                throw JerkgramCoreError.accountScopeMismatch(
                    expected: accountPeerId,
                    actual: event.accountPeerId
                )
            }
            let record = try self.indexRecord(
                event: event,
                byteOffset: UInt64(range.lowerBound),
                byteLength: UInt64(range.count)
            )
            if identities[event.eventId] != nil {
                throw JerkgramCoreError.duplicateEvent(event.eventId)
            }
            records.append(record)
            identities[event.eventId] = record
            completeLength = UInt64(range.upperBound)
        }
        guard completeLength == UInt64(canonicalData.count) else {
            throw JerkgramCoreError.invalidArchiveStorageFormat
        }
        return AccountIndexState(
            records: records,
            recordsByEventId: identities,
            recordsByChat: self.groupedRecordsByChat(records),
            canonicalLength: completeLength
        )
    }

    private func groupedRecordsByChat(
        _ records: [JerkgramCanonicalEventIndexRecord]
    ) -> [Int64: [JerkgramCanonicalEventIndexRecord]] {
        var result: [Int64: [JerkgramCanonicalEventIndexRecord]] = [:]
        for record in records {
            result[record.chatPeerId, default: []].append(record)
        }
        for chatPeerId in Array(result.keys) {
            result[chatPeerId]?.sort { self.recordComesEarlier($0, $1) }
        }
        return result
    }

    private func mergeAscending(
        _ lhs: [JerkgramCanonicalEventIndexRecord],
        _ rhs: [JerkgramCanonicalEventIndexRecord]
    ) -> [JerkgramCanonicalEventIndexRecord] {
        var result: [JerkgramCanonicalEventIndexRecord] = []
        result.reserveCapacity(lhs.count + rhs.count)
        var lhsIndex = 0
        var rhsIndex = 0
        while lhsIndex < lhs.count && rhsIndex < rhs.count {
            if self.recordComesEarlier(rhs[rhsIndex], lhs[lhsIndex]) {
                result.append(rhs[rhsIndex])
                rhsIndex += 1
            } else {
                result.append(lhs[lhsIndex])
                lhsIndex += 1
            }
        }
        if lhsIndex < lhs.count { result.append(contentsOf: lhs[lhsIndex...]) }
        if rhsIndex < rhs.count { result.append(contentsOf: rhs[rhsIndex...]) }
        return result
    }

    private func pageUpperBound(
        records: [JerkgramCanonicalEventIndexRecord],
        beforeSequence: Int64?,
        beforeEventId: JerkgramEventId?
    ) -> Int {
        guard let beforeSequence else { return records.count }
        var lowerBound = 0
        var upperBound = records.count
        while lowerBound < upperBound {
            let middle = lowerBound + (upperBound - lowerBound) / 2
            let record = records[middle]
            let isBefore: Bool
            if record.sequence != beforeSequence {
                isBefore = record.sequence < beforeSequence
            } else if let beforeEventId {
                isBefore = record.eventId < beforeEventId
            } else {
                isBefore = false
            }
            if isBefore {
                lowerBound = middle + 1
            } else {
                upperBound = middle
            }
        }
        return lowerBound
    }

    private func recordComesEarlier(
        _ lhs: JerkgramCanonicalEventIndexRecord,
        _ rhs: JerkgramCanonicalEventIndexRecord
    ) -> Bool {
        if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
        return lhs.eventId < rhs.eventId
    }

    private func completeLineRanges(_ data: Data) -> [Range<Data.Index>] {
        var result: [Range<Data.Index>] = []
        var lineStart = data.startIndex
        var index = data.startIndex
        while index < data.endIndex {
            if data[index] == 0x0a {
                let next = data.index(after: index)
                if lineStart < index {
                    result.append(lineStart..<next)
                }
                lineStart = next
            }
            index = data.index(after: index)
        }
        return result
    }

    private func indexRecord(
        event: JerkgramCanonicalEvent,
        byteOffset: UInt64,
        byteLength: UInt64
    ) throws -> JerkgramCanonicalEventIndexRecord {
        return JerkgramCanonicalEventIndexRecord(
            accountPeerId: event.accountPeerId,
            chatPeerId: event.chatPeerId,
            eventId: event.eventId,
            sequence: event.sequence,
            kind: event.kind,
            senderPeerId: event.senderPeerId,
            observedAtMs: event.observedAtMs,
            byteOffset: byteOffset,
            byteLength: byteLength,
            messageNamespace: event.messageNamespace,
            messageId: event.messageId,
            locator: try JerkgramCanonicalLocator(
                kind: event.kind,
                relativeFile: "accounts/\(event.accountPeerId)/events.jsonl",
                eventId: event.eventId
            )
        )
    }

    private func readEvent(
        accountPeerId: Int64,
        record: JerkgramCanonicalEventIndexRecord
    ) throws -> JerkgramCanonicalEvent {
        let handle = try FileHandle(forReadingFrom: self.accountURL(accountPeerId))
        defer { try? handle.close() }
        return try self.readEvent(handle: handle, record: record)
    }

    private func readEvent(
        handle: FileHandle,
        record: JerkgramCanonicalEventIndexRecord
    ) throws -> JerkgramCanonicalEvent {
        guard record.byteLength <= UInt64(Int.max) else {
            throw JerkgramCoreError.invalidIndexRange
        }
        try handle.seek(toOffset: record.byteOffset)
        let data: Data
        if #available(iOS 13.4, *) {
            data = try handle.read(upToCount: Int(record.byteLength)) ?? Data()
        } else {
            data = handle.readData(ofLength: Int(record.byteLength))
        }
        guard data.count == Int(record.byteLength) else {
            throw JerkgramCoreError.incompleteRead(
                expected: Int(record.byteLength),
                actual: data.count
            )
        }
        let event = try self.decodeLine(JerkgramCanonicalEvent.self, data, accountPeerId: record.accountPeerId, index: false)
        guard event.schemaVersion == 1 else {
            throw JerkgramCoreError.unsupportedSchemaVersion(event.schemaVersion)
        }
        guard event.accountPeerId == record.accountPeerId, event.eventId == record.eventId else {
            throw JerkgramCoreError.invalidIndexRange
        }
        return event
    }

    /// Preserve the existing portable-export limit in logical JSONL bytes;
    /// legacy JG1 framing overhead must not reduce that limit; ordinary
    /// portable JSONL writes have no crypto framing.
    public func archiveEventsForExport(accountPeerId: Int64, maximumPlaintextBytes: UInt64) throws -> [JerkgramCanonicalEvent] {
        Self.sharedLock.lock()
        defer { Self.sharedLock.unlock() }
        let url = self.accountURL(accountPeerId)
        if let size = try JerkgramPrivateStorage.fileSize(url) {
            let maximumPhysical = maximumPlaintextBytes.multipliedReportingOverflow(by: 2)
            guard !maximumPhysical.overflow, size <= maximumPhysical.partialValue else { throw CocoaError(.fileReadTooLarge) }
        }
        return try self.loadAccount(accountPeerId, maximumPlaintextBytes: maximumPlaintextBytes).sorted { lhs, rhs in
            if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
            return lhs.eventId < rhs.eventId
        }
    }

    private func loadAccount(_ accountPeerId: Int64, maximumPlaintextBytes: UInt64? = nil) throws -> [JerkgramCanonicalEvent] {
        try self.prepareStorageLocked(accountPeerId)
        let url = self.accountURL(accountPeerId)
        guard try JerkgramPrivateStorage.fileSize(url) != nil else { return [] }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var totalBytes: UInt64 = 0
        var identities = Set<JerkgramEventId>()
        let ranges = self.completeLineRanges(data)
        let events = try ranges.map { range -> JerkgramCanonicalEvent in
            let plaintext = try self.plaintextForLine(data.subdata(in: range), accountPeerId: accountPeerId, index: false)
            if let maximumPlaintextBytes {
                let frameSize = UInt64(plaintext.count + 1)
                guard totalBytes <= maximumPlaintextBytes, frameSize <= maximumPlaintextBytes - totalBytes else { throw CocoaError(.fileReadTooLarge) }
                totalBytes += frameSize
            }
            let event = try self.decoder.decode(JerkgramCanonicalEvent.self, from: plaintext)
            guard event.accountPeerId == accountPeerId else {
                throw JerkgramCoreError.accountScopeMismatch(expected: accountPeerId, actual: event.accountPeerId)
            }
            guard event.schemaVersion == 1 else {
                throw JerkgramCoreError.unsupportedSchemaVersion(event.schemaVersion)
            }
            guard identities.insert(event.eventId).inserted else { throw JerkgramCoreError.duplicateEvent(event.eventId) }
            return event
        }
        // A file with no committed records but nonempty bytes is not a
        // valid empty history. Do not return an apparently successful empty export.
        guard data.isEmpty || (!events.isEmpty && ranges.last?.upperBound == data.count) else {
            throw JerkgramCoreError.invalidArchiveStorageFormat
        }
        self.markVerifiedPlaintextLocked(accountPeerId)
        return events
    }

    private func loadIndex(accountPeerId: Int64) throws -> [JerkgramCanonicalEventIndexRecord] {
        let url = self.indexURL(accountPeerId)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try self.completeLineRanges(data).map { range in
            try self.decodeLine(JerkgramCanonicalEventIndexRecord.self, data.subdata(in: range), accountPeerId: accountPeerId, index: true)
        }
    }

    private func appendIndexLocked(accountPeerId: Int64, records: [JerkgramCanonicalEventIndexRecord]) throws {
        let url = self.indexURL(accountPeerId)
        if try JerkgramPrivateStorage.fileSize(url) == nil {
            try JerkgramPrivateStorage.write(Data(), to: url, backup: .disposable)
        }
        var data = Data()
        for record in records {
            data.append(try self.encodeLine(record, accountPeerId: accountPeerId, index: true))
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        if #available(iOS 13.4, *) {
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            handle.seekToEndOfFile()
            handle.write(data)
        }
    }

    private func publishIndexLocked(accountPeerId: Int64, records: [JerkgramCanonicalEventIndexRecord]) throws {
        let url = self.indexURL(accountPeerId)
        var data = Data()
        for record in records {
            data.append(try self.encodeLine(record, accountPeerId: accountPeerId, index: true))
        }
        try JerkgramPrivateStorage.write(data, to: url, backup: .disposable)
    }

    private func canonicalDataAndIndex(events: [JerkgramCanonicalEvent], accountPeerId: Int64) throws -> (Data, AccountIndexState) {
        var data = Data()
        var records: [JerkgramCanonicalEventIndexRecord] = []
        for event in events {
            guard event.schemaVersion == 1 else {
                throw JerkgramCoreError.unsupportedSchemaVersion(event.schemaVersion)
            }
            let line = try self.encodeLine(event, accountPeerId: accountPeerId, index: false)
            records.append(try self.indexRecord(event: event, byteOffset: UInt64(data.count), byteLength: UInt64(line.count)))
            data.append(line)
        }
        return (data, AccountIndexState(records: records,
            recordsByEventId: Dictionary(uniqueKeysWithValues: records.map { ($0.eventId, $0) }),
            recordsByChat: self.groupedRecordsByChat(records), canonicalLength: UInt64(data.count)))
    }

    private func isCompleteIndex(
        _ records: [JerkgramCanonicalEventIndexRecord],
        canonicalLength: UInt64
    ) -> Bool {
        var nextOffset: UInt64 = 0
        for record in records.sorted(by: { $0.byteOffset < $1.byteOffset }) {
            guard nextOffset <= canonicalLength,
                  record.byteLength > 0,
                  record.byteOffset == nextOffset,
                  record.byteLength <= canonicalLength - nextOffset else {
                return false
            }
            nextOffset += record.byteLength
        }
        return nextOffset == canonicalLength
    }

    private func fileSize(_ url: URL) throws -> UInt64 {
        return try JerkgramPrivateStorage.fileSize(url) ?? 0
    }

    private func removeIndexIfPresent(_ accountPeerId: Int64) throws {
        do {
            try FileManager.default.removeItem(at: self.indexURL(accountPeerId))
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // Already absent.
        }
    }

    private func encodeLine<T: Encodable>(_ value: T, accountPeerId: Int64, index: Bool) throws -> Data {
        var line = try self.encoder.encode(value)
        line.append(0x0a)
        return line
    }

    private func decodeLine<T: Decodable>(_ type: T.Type, _ line: Data, accountPeerId: Int64, index: Bool) throws -> T {
        return try self.decoder.decode(type, from: self.plaintextForLine(line, accountPeerId: accountPeerId, index: index))
    }

    private func plaintextForLine(_ line: Data, accountPeerId: Int64, index: Bool) throws -> Data {
        guard line.last == 0x0a, !line.starts(with: JerkgramLegacyArchiveMigration.marker) else {
            throw JerkgramCoreError.invalidArchiveStorageFormat
        }
        return Data(line.dropLast())
    }

    private func rememberPreparedIdentityLocked(_ accountPeerId: Int64) {
        let key = self.stateKey(accountPeerId)
        if let identity = try? JerkgramPrivateStorage.fileIdentity(self.accountURL(accountPeerId)), identity.isVerifiable {
            Self.preparedAccounts[key] = identity
        } else { Self.preparedAccounts.removeValue(forKey: key) }
    }

    private func markVerifiedPlaintextLocked(_ accountPeerId: Int64) {
        let key = self.stateKey(accountPeerId)
        if let identity = try? JerkgramPrivateStorage.fileIdentity(self.accountURL(accountPeerId)), identity.isVerifiable {
            Self.verifiedPlaintext[key] = identity
        } else { Self.verifiedPlaintext.removeValue(forKey: key) }
    }

    private func validateExistingCanonicalForReplacementLocked(_ accountPeerId: Int64) throws {
        let url = self.accountURL(accountPeerId)
        guard let identity = try JerkgramPrivateStorage.fileIdentity(url), identity.size > 0 else { return }
        if identity.isVerifiable, Self.verifiedPlaintext[self.stateKey(accountPeerId)] == identity { return }
        let existing = try Data(contentsOf: url, options: .mappedIfSafe)
        let state = try self.buildIndexState(accountPeerId: accountPeerId, canonicalData: existing)
        // A destructive replacement must not erase a corrupt or incomplete
        // file. Uncommitted tails from older builds are retained for recovery.
        guard state.canonicalLength == identity.size else { throw JerkgramCoreError.invalidArchiveStorageFormat }
        self.markVerifiedPlaintextLocked(accountPeerId)
    }

    /// Worker-only under the existing shared lock. Current ordinary JSONL
    /// stays untouched; old JG1 bytes are converted only after all frames
    /// authenticate with an existing key and a complete stage has synced.
    private func prepareStorageLocked(_ accountPeerId: Int64) throws {
        if self.requiresActiveOwner && !JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId) {
            throw JerkgramCoreError.archiveOwnerUnavailable
        }
        let stateKey = self.stateKey(accountPeerId)
        let url = self.accountURL(accountPeerId)
        let identity = try JerkgramPrivateStorage.fileIdentity(url)
        if let identity, identity.isVerifiable, Self.preparedAccounts[stateKey] == identity { return }
        // Unknown or externally replaced bytes invalidate memory indices.
        Self.preparedAccounts.removeValue(forKey: stateKey)
        Self.verifiedPlaintext.removeValue(forKey: stateKey)
        Self.sharedIndexStates.removeValue(forKey: stateKey)
        let accountDirectory = self.accountDirectoryURL(accountPeerId)
        for directory in [self.rootURL, accountDirectory.deletingLastPathComponent(), accountDirectory] {
            try JerkgramPrivateStorage.directory(directory, backup: .durable)
        }
        // Staging files are derivatives of either the still authoritative
        // source or an already committed canonical. They are never history.
        for name in [".events-migration", ".events-migration-to-jsonl",
                     ".private-write-.events-migration", ".private-write-.events-migration-to-jsonl",
                     ".private-write-events.jsonl", ".private-write-events.index.jsonl"] {
            let derivative = accountDirectory.appendingPathComponent(name)
            if try JerkgramPrivateStorage.fileSize(derivative) != nil { try FileManager.default.removeItem(at: derivative) }
        }
        let indexURL = self.indexURL(accountPeerId)
        if try JerkgramPrivateStorage.fileSize(indexURL) != nil { try JerkgramPrivateStorage.protect(indexURL, backup: .disposable) }
        guard let identity else { return }
        try JerkgramPrivateStorage.protect(url, backup: .durable)
        guard identity.size > 0 else { self.rememberPreparedIdentityLocked(accountPeerId); return }
        let handle = try FileHandle(forReadingFrom: url)
        let prefix = try handle.read(upToCount: JerkgramLegacyArchiveMigration.marker.count) ?? Data()
        try handle.close()
        if JerkgramLegacyArchiveMigration.isLegacyEncryptedPrefix(prefix) {
            #if os(iOS)
            let key = try JerkgramLegacyArchiveCipher.existingKey(account: accountPeerId)
            try JerkgramLegacyArchiveMigration.convert(source: url, accountPeerId: accountPeerId, decodeFrame: { frame in
                try JerkgramLegacyArchiveCipher.open(frame, key: key, account: accountPeerId)
            }, beforePublish: { try self.removeIndexIfPresent(accountPeerId) })
            self.markVerifiedPlaintextLocked(accountPeerId)
            #else
            // Portable host builds do not have iOS Security.framework. Never
            // reinterpret old ciphertext as ordinary JSONL.
            throw JerkgramCoreError.legacyArchiveKeyUnavailable
            #endif
        } else {
            // Ordinary writer emitted JSON objects. Accept legacy leading
            // whitespace as JSON; unknown framing must not be appended to.
            guard let first = prefix.first, [0x7b, 0x20, 0x09, 0x0a, 0x0d].contains(first) else {
                throw JerkgramCoreError.invalidArchiveStorageFormat
            }
        }
        self.rememberPreparedIdentityLocked(accountPeerId)
    }

    private func accountDirectoryURL(_ accountPeerId: Int64) -> URL {
        return self.rootURL.appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(String(accountPeerId), isDirectory: true)
    }

    private func stateKey(_ accountPeerId: Int64) -> String {
        return self.rootURL.standardizedFileURL.path + ":" + String(accountPeerId)
    }

    private func accountURL(_ accountPeerId: Int64) -> URL {
        return self.accountDirectoryURL(accountPeerId)
            .appendingPathComponent("events.jsonl", isDirectory: false)
    }

    private func indexURL(_ accountPeerId: Int64) -> URL {
        return self.accountDirectoryURL(accountPeerId)
            .appendingPathComponent("events.index.jsonl", isDirectory: false)
    }
}

/// Shared operation lease for explicit import/clear/settings and maintenance;
/// only a short metadata lock, not a lock around UI or storage I/O.
public enum JerkgramLocalStorageOperations {
    private static let lock = NSLock()
    private static var leases: [Int64: UUID] = [:]

    public static func begin(accountPeerId: Int64) -> UUID? {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.leases[accountPeerId] == nil, self.leases.count < 64 else { return nil }
        let lease = UUID()
        self.leases[accountPeerId] = lease
        return lease
    }

    public static func end(accountPeerId: Int64, lease: UUID) {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self.leases[accountPeerId] == lease { self.leases.removeValue(forKey: accountPeerId) }
    }
}

public struct JerkgramArchiveCaptureTicket {
    fileprivate let registration: UUID
    fileprivate let accountPeerId: Int64
    fileprivate let epochs: [JerkgramLocalDataCategory: UInt64]
    fileprivate let messageGeneration: String?
}

public final class JerkgramArchiveAccountRegistration {
    fileprivate let id: UUID
    fileprivate init(id: UUID) { self.id = id }

    public var allowsAccess: Bool {
        return JerkgramArchiveOwnerRegistry.shared.allowsAccess(registration: self.id)
    }

    public func retire() {
        JerkgramCaptureRecorder.retire(registration: self.id)
    }

    deinit { self.retire() }
}

/// Only runtime identities; the old on-disk path has no trustworthy test/prod
/// attribution. Never guess that a test account owns a peer-only legacy path.
/// Access is allowed only for a concrete live main production registration
/// without another environment/record claiming the same peer.
final class JerkgramArchiveOwnerRegistry {
    static let shared = JerkgramArchiveOwnerRegistry()
    private struct Owner {
        let namespace: ObjectIdentifier
        let recordId: Int64
        let storageOwner: ObjectIdentifier
        let mediaOwner: ObjectIdentifier
        let accountPeerId: Int64
        let testing: Bool
        let supplementary: Bool
    }
    private let lock = NSLock()
    private var owners: [UUID: Owner] = [:]
    private var clearEpochs: [Int64: [JerkgramLocalDataCategory: UInt64]] = [:]
    private var messageGenerations: [Int64: String] = [:]

    func register(namespace: AnyObject, recordId: Int64, storageOwner: AnyObject, mediaOwner: AnyObject, accountPeerId: Int64,
                  testing: Bool, supplementary: Bool) -> UUID {
        self.lock.lock()
        defer { self.lock.unlock() }
        let id = UUID()
        self.owners[id] = Owner(namespace: ObjectIdentifier(namespace), recordId: recordId,
            storageOwner: ObjectIdentifier(storageOwner), mediaOwner: ObjectIdentifier(mediaOwner), accountPeerId: accountPeerId,
            testing: testing, supplementary: supplementary)
        return id
    }

    private func eligible(_ id: UUID, owner: Owner) -> Bool {
        guard !owner.testing, !owner.supplementary else { return false }
        return !self.owners.contains { otherId, other in
            otherId != id && other.accountPeerId == owner.accountPeerId
                && (other.namespace != owner.namespace || other.recordId != owner.recordId || other.testing != owner.testing)
        }
    }

    func allowsAccess(registration: UUID) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let owner = self.owners[registration] else { return false }
        return self.eligible(registration, owner: owner)
    }

    func allowsAccess(accountPeerId: Int64) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.owners.contains { id, owner in
            owner.accountPeerId == accountPeerId && self.eligible(id, owner: owner)
        }
    }

    func allowsMediaAccess(accountPeerId: Int64, mediaOwner: AnyObject) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.owners.contains { id, owner in
            owner.accountPeerId == accountPeerId && owner.mediaOwner == ObjectIdentifier(mediaOwner) && self.eligible(id, owner: owner)
        }
    }

    func withMediaAccess<T>(accountPeerId: Int64, mediaOwner: AnyObject, _ body: () throws -> T) throws -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.owners.contains(where: { id, owner in
            owner.accountPeerId == accountPeerId && owner.mediaOwner == ObjectIdentifier(mediaOwner) && self.eligible(id, owner: owner)
        }) else { throw JerkgramCoreError.archiveOwnerUnavailable }
        return try body()
    }

    func withCurrentAccess<T>(accountPeerId: Int64, _ body: () throws -> T) throws -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.owners.contains(where: { id, owner in owner.accountPeerId == accountPeerId && self.eligible(id, owner: owner) }) else {
            throw JerkgramCoreError.archiveOwnerUnavailable
        }
        return try body()
    }

    func activePeers() -> Set<Int64> {
        self.lock.lock()
        defer { self.lock.unlock() }
        return Set(self.owners.compactMap { id, owner in self.eligible(id, owner: owner) ? owner.accountPeerId : nil })
    }

    func ticket(storageOwner: AnyObject, accountPeerId: Int64) -> JerkgramArchiveCaptureTicket? {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let entry = self.owners.first(where: { id, owner in
            owner.storageOwner == ObjectIdentifier(storageOwner) && owner.accountPeerId == accountPeerId && self.eligible(id, owner: owner)
        }) else { return nil }
        return JerkgramArchiveCaptureTicket(registration: entry.key, accountPeerId: accountPeerId,
            epochs: self.clearEpochs[accountPeerId] ?? [:],
            messageGeneration: self.messageGenerations[accountPeerId])
    }

    /// Linearize admission with retirement; submit() only enqueues a closure,
    /// does not perform I/O. Once accepted, pending work is preserved even
    /// if its Account instance is retired while the worker is waiting.
    func admit(_ ticket: JerkgramArchiveCaptureTicket, category: JerkgramLocalDataCategory, submit: () -> Void) {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let owner = self.owners[ticket.registration], self.eligible(ticket.registration, owner: owner),
              owner.accountPeerId == ticket.accountPeerId,
              self.epochMatchesLocked(ticket, category: category) else { return }
        submit()
    }

    private func epochMatchesLocked(_ ticket: JerkgramArchiveCaptureTicket, category: JerkgramLocalDataCategory) -> Bool {
        return (self.clearEpochs[ticket.accountPeerId]?[category] ?? 0) == (ticket.epochs[category] ?? 0)
    }

    func activeTicketMatches(_ ticket: JerkgramArchiveCaptureTicket, category: JerkgramLocalDataCategory) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let owner = self.owners[ticket.registration], self.eligible(ticket.registration, owner: owner),
              owner.accountPeerId == ticket.accountPeerId else { return false }
        return self.epochMatchesLocked(ticket, category: category)
    }

    func epochMatches(_ ticket: JerkgramArchiveCaptureTicket, category: JerkgramLocalDataCategory) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.epochMatchesLocked(ticket, category: category)
    }

    @discardableResult
    func markCleared(accountPeerId: Int64, categories: Set<JerkgramLocalDataCategory>) -> String? {
        self.lock.lock()
        defer { self.lock.unlock() }
        for category in categories {
            self.clearEpochs[accountPeerId, default: [:]][category, default: 0] &+= 1
        }
        if categories.contains(.messages) {
            let generation = UUID().uuidString
            self.messageGenerations[accountPeerId] = generation
            return generation
        }
        return nil
    }

    func retire(registration: UUID) -> Int64? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.owners.removeValue(forKey: registration)?.accountPeerId
    }

    func retire(namespace: AnyObject, recordId: Int64) -> Set<Int64> {
        self.lock.lock()
        defer { self.lock.unlock() }
        let namespace = ObjectIdentifier(namespace)
        let retired = self.owners.filter { _, owner in owner.namespace == namespace && owner.recordId == recordId }
        for id in retired.keys { self.owners.removeValue(forKey: id) }
        return Set(retired.values.map(\.accountPeerId))
    }
}

public struct JerkgramCaptureAvailability: Equatable {
    public let storageUnavailable: Bool
    public let droppedNewEvents: Int
    public static let available = JerkgramCaptureAvailability(storageUnavailable: false, droppedNewEvents: 0)
}

/// Worker-owned bounded fair admission. Retry delay and queue head belong
/// to the concrete account, never to the process-wide recorder.
final class JerkgramCaptureBacklog {
    struct OwnerState {
        var events: [JerkgramCanonicalEvent] = []
        var failures = 0
        var retryAt: Double = 0
    }
    private(set) var owners: [Int64: OwnerState] = [:]
    private var order: [Int64] = []
    let capacity: Int
    private(set) var count = 0

    init(capacity: Int) { self.capacity = capacity }

    /// Prefer dropping an event from an unavailable owner over evicting a
    /// healthy account's accepted capture. Return the exact owner whose
    /// uncommitted event was displaced; caller reports a gap.
    func enqueue(_ event: JerkgramCanonicalEvent) -> Int64? {
        let peer = event.accountPeerId
        var dropped: Int64?
        if self.count >= self.capacity {
            let incomingBlocked = (self.owners[peer]?.failures ?? 0) > 0
            let eligible = self.order.filter { !(self.owners[$0]?.events.isEmpty ?? true) }
            let victim: Int64?
            if incomingBlocked {
                victim = self.owners[peer]?.events.isEmpty == false ? peer : nil
            } else {
                let blocked = eligible.filter { (self.owners[$0]?.failures ?? 0) > 0 }
                let candidates = blocked.isEmpty ? eligible : blocked
                victim = candidates.max { (self.owners[$0]?.events.count ?? 0) < (self.owners[$1]?.events.count ?? 0) }
            }
            guard let victim else { return peer }
            self.owners[victim]?.events.removeFirst()
            self.count -= 1
            dropped = victim
        }
        if self.owners[peer] == nil {
            self.order.append(peer)
            self.owners[peer] = OwnerState()
        }
        self.owners[peer]?.events.append(event)
        self.count += 1
        return dropped
    }

    func nextOwner(now: Double) -> Int64? {
        guard let i = self.order.firstIndex(where: { peer in
            guard let owner = self.owners[peer] else { return false }
            return !owner.events.isEmpty && owner.retryAt <= now
        }) else { return nil }
        let peer = self.order.remove(at: i)
        self.order.append(peer)
        return peer
    }

    func nextRetryTime() -> Double? {
        return self.owners.values.filter { !$0.events.isEmpty }.map(\.retryAt).min()
    }

    func batch(accountPeerId: Int64, limit: Int) -> [JerkgramCanonicalEvent] {
        return Array((self.owners[accountPeerId]?.events ?? []).prefix(limit))
    }

    func succeed(accountPeerId: Int64, count: Int) {
        guard var owner = self.owners[accountPeerId] else { return }
        let drained = min(count, owner.events.count)
        owner.events.removeFirst(drained)
        self.count -= drained
        owner.failures = 0
        owner.retryAt = 0
        if owner.events.isEmpty {
            self.owners.removeValue(forKey: accountPeerId)
            self.order.removeAll { $0 == accountPeerId }
        } else { self.owners[accountPeerId] = owner }
    }

    func fail(accountPeerId: Int64, now: Double) {
        guard var owner = self.owners[accountPeerId] else { return }
        owner.failures = min(owner.failures + 1, 6)
        owner.retryAt = now + min(30.0, pow(2.0, Double(owner.failures - 1)))
        self.owners[accountPeerId] = owner
    }
}

public enum JerkgramCaptureRecorder {
    private static let queueKey = DispatchSpecificKey<Void>()
    private static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "jerkgram.capture.recorder", qos: .utility)
        queue.setSpecific(key: JerkgramCaptureRecorder.queueKey, value: ())
        return queue
    }()
    private static let maximumBatchSize = 32
    private static let maximumBatchDelay: Double = 0.25
    private static let rootURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Jerkgram", isDirectory: true)
    // This worker may finish already accepted production work after logout;
    // public store/UI accesses are separately gated by the live owner.
    private static let store = JerkgramJSONLEventStore(rootURL: rootURL, recorderOwned: true)
    private static let backlog = JerkgramCaptureBacklog(capacity: 4_096)
    private static var sequenceCounter: Int64 = 0
    private static var scheduledAt: Double?
    private static var scheduledGeneration: UInt64 = 0
    private static var maintenanceTimerStarted = false
    private static var lastMaintenance: [Int64: Double] = [:]
    private static var maintenanceRetries: Set<Int64> = []
    private static let availabilityLock = NSLock()
    private static var availability: [Int64: JerkgramCaptureAvailability] = [:]

    private static var monotonicNow: Double { ProcessInfo.processInfo.systemUptime }

    public static func captureAvailability(accountPeerId: Int64) -> JerkgramCaptureAvailability {
        self.availabilityLock.lock()
        defer { self.availabilityLock.unlock() }
        return self.availability[accountPeerId] ?? .available
    }

    private static func setAvailability(accountPeerId: Int64, unavailable: Bool? = nil, dropped: Bool = false) {
        self.availabilityLock.lock()
        let previous = self.availability[accountPeerId] ?? .available
        let next = JerkgramCaptureAvailability(storageUnavailable: unavailable ?? previous.storageUnavailable,
            droppedNewEvents: dropped && previous.droppedNewEvents < Int.max ? previous.droppedNewEvents + 1 : previous.droppedNewEvents)
        if next == .available { self.availability.removeValue(forKey: accountPeerId) }
        else { self.availability[accountPeerId] = next }
        self.availabilityLock.unlock()
    }

    public static func registerAccount(namespace: AnyObject, recordId: Int64, storageOwner: AnyObject, mediaOwner: AnyObject,
                                       accountPeerId: Int64, testing: Bool, supplementary: Bool) -> JerkgramArchiveAccountRegistration {
        let id = JerkgramArchiveOwnerRegistry.shared.register(namespace: namespace, recordId: recordId,
            storageOwner: storageOwner, mediaOwner: mediaOwner, accountPeerId: accountPeerId, testing: testing, supplementary: supplementary)
        let result = JerkgramArchiveAccountRegistration(id: id)
        if result.allowsAccess {
            self.scheduleArchiveProtection(accountPeerId: accountPeerId)
            self.requestRetentionMaintenance(accountPeerId: accountPeerId)
        }
        _ = self.lifecycleObservers
        return result
    }

    fileprivate static func retire(registration: UUID) {
        if let peer = JerkgramArchiveOwnerRegistry.shared.retire(registration: registration) {
            self.finishRetirement(accountPeerId: peer)
        }
    }

    public static func retireAccount(namespace: AnyObject, recordId: Int64) {
        for peer in JerkgramArchiveOwnerRegistry.shared.retire(namespace: namespace, recordId: recordId) {
            self.finishRetirement(accountPeerId: peer)
        }
    }

    private static func finishRetirement(accountPeerId: Int64) {
        self.queue.async {
            if !JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId) {
                // Preserve committed archive and device key. Flush only
                // admitted pre-retirement work; failed pending work remains
                // bounded and attributed, never silently erased on logout.
                do { try self.drain(accountPeerId: accountPeerId) } catch {}
                self.store.discardMemoryState(accountPeerId: accountPeerId)
                JerkgramRetentionRuntime.retireSnapshot(accountPeerId: accountPeerId)
                self.lastMaintenance.removeValue(forKey: accountPeerId)
            }
            self.scheduleNextFlush()
        }
    }

    public static func nativeMediaAccessAllowed(accountPeerId: Int64, mediaOwner: AnyObject) -> Bool {
        return JerkgramArchiveOwnerRegistry.shared.allowsMediaAccess(accountPeerId: accountPeerId, mediaOwner: mediaOwner)
    }

    public static func withNativeMediaAccess<T>(accountPeerId: Int64, mediaOwner: AnyObject, _ body: () throws -> T) throws -> T {
        return try JerkgramArchiveOwnerRegistry.shared.withMediaAccess(accountPeerId: accountPeerId, mediaOwner: mediaOwner, body)
    }

    /// Native queued preservation can recheck the same clear epoch when
    /// called with a main-production replay ticket.
    public static func mediaPreservationIsCurrent(_ ticket: JerkgramArchiveCaptureTicket) -> Bool {
        return JerkgramArchiveOwnerRegistry.shared.activeTicketMatches(ticket, category: .media)
    }

    public static func nativeHistoryIsCurrent(_ ticket: JerkgramArchiveCaptureTicket?) -> Bool {
        guard let ticket else { return false } // nil is not owner provenance
        return JerkgramArchiveOwnerRegistry.shared.activeTicketMatches(ticket, category: .messages)
    }

    public static func nativeHistoryGeneration(_ ticket: JerkgramArchiveCaptureTicket?) -> String? {
        return ticket?.messageGeneration
    }

    public static func captureTicket(storageOwner: AnyObject, accountPeerId: Int64) -> JerkgramArchiveCaptureTicket? {
        return JerkgramArchiveOwnerRegistry.shared.ticket(storageOwner: storageOwner, accountPeerId: accountPeerId)
    }

    // Notifications only enqueue worker work. No archive I/O on main.
    private static let lifecycleObservers: [NSObjectProtocol] = [
        NotificationCenter.default.addObserver(forName: Notification.Name("UIApplicationDidEnterBackgroundNotification"),
            object: nil, queue: nil, using: { _ in JerkgramCaptureRecorder.requestLifecycleFlush() }),
        NotificationCenter.default.addObserver(forName: Notification.Name("UIApplicationWillTerminateNotification"),
            object: nil, queue: nil, using: { _ in JerkgramCaptureRecorder.requestLifecycleFlush() }),
        NotificationCenter.default.addObserver(forName: Notification.Name("UIApplicationDidBecomeActiveNotification"),
            object: nil, queue: nil, using: { _ in JerkgramCaptureRecorder.requestForegroundMaintenance() }),
    ]

    private static func requestLifecycleFlush() {
        self.queue.async { self.scheduleNextFlush() }
    }

    private static func requestForegroundMaintenance() {
        self.queue.async {
            let now = self.monotonicNow
            for peer in JerkgramArchiveOwnerRegistry.shared.activePeers() {
                if self.captureAvailability(accountPeerId: peer).storageUnavailable {
                    self.scheduleArchiveProtection(accountPeerId: peer)
                }
                if now - (self.lastMaintenance[peer] ?? -21_600) >= 21_600 {
                    self.queue.async { self.maintenance(accountPeerId: peer) }
                }
            }
        }
    }

    private static func scheduleMaintenanceTimer() {
        if self.maintenanceTimerStarted { return }
        self.maintenanceTimerStarted = true
        self.queue.asyncAfter(deadline: .now() + 21_600) {
            self.maintenanceTimerStarted = false
            self.requestForegroundMaintenance()
            if !JerkgramArchiveOwnerRegistry.shared.activePeers().isEmpty { self.scheduleMaintenanceTimer() }
        }
    }

    public static func requestRetentionMaintenance(accountPeerId: Int64) {
        self.queue.async {
            self.maintenance(accountPeerId: accountPeerId)
            if JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId) { self.scheduleMaintenanceTimer() }
        }
    }

    private static func maintenance(accountPeerId: Int64) {
        guard JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId),
              let policy = JerkgramRetentionRuntime.maintenancePolicy(accountPeerId: accountPeerId) else { return }
        guard let lease = JerkgramLocalStorageOperations.begin(accountPeerId: accountPeerId) else {
            // A settings save can enqueue maintenance before releasing its
            // metadata lease; retry rather than waiting for six hours.
            if self.maintenanceRetries.insert(accountPeerId).inserted {
                self.queue.asyncAfter(deadline: .now() + 1.0) {
                    self.maintenanceRetries.remove(accountPeerId)
                    self.maintenance(accountPeerId: accountPeerId)
                }
            }
            return
        }
        // The same lease protects import, clear and settings saves.
        defer { JerkgramLocalStorageOperations.end(accountPeerId: accountPeerId, lease: lease) }
        self.lastMaintenance[accountPeerId] = self.monotonicNow
        do {
            try self.drain(accountPeerId: accountPeerId)
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            _ = try self.store.expireHistory(accountPeerId: accountPeerId,
                configuration: policy.configuration, nowMs: now, publish: { commit in
                    try JerkgramArchiveOwnerRegistry.shared.withCurrentAccess(accountPeerId: accountPeerId) {
                        try JerkgramRetentionRuntime.publishMaintenance(policy, commit)
                    }
                })
            self.setAvailability(accountPeerId: accountPeerId, unavailable: false)
        } catch {
            // No destructive fallback on unavailable key, corrupt source, or
            // a policy/session change between planning and publication.
            if (error as? JerkgramCoreError) != .retentionPolicyChanged {
                self.setAvailability(accountPeerId: accountPeerId, unavailable: true)
            }
        }
        self.scheduleNextFlush()
    }

    private static let repairLegacyBackupPolicies: Void = {
        DispatchQueue.global(qos: .utility).async {
            JerkgramPrivateStorage.repairKnownBackupPolicies(root: JerkgramCaptureRecorder.rootURL)
        }
    }()

    public static func scheduleArchiveProtection(accountPeerId: Int64) {
        _ = self.repairLegacyBackupPolicies
        self.queue.async {
            guard JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId) else { return }
            do {
                try self.store.withExclusiveAccess { try self.store.prepareArchiveProtection(accountPeerId: accountPeerId) }
                self.setAvailability(accountPeerId: accountPeerId, unavailable: false)
            } catch {
                self.setAvailability(accountPeerId: accountPeerId, unavailable: true)
                NSLog("[Jerkgram archive] protection migration unavailable; source retained")
            }
        }
    }

    private static func category(_ kind: JerkgramEventKind) -> JerkgramLocalDataCategory {
        switch kind {
        case .deletedMessage, .editedMessage, .deletedReply: return .messages
        case .recoveredMedia: return .media
        case .profileSnapshot, .presence, .gift, .personalChannel: return .profiles
        }
    }

    /// Ticket is captured inside the source replay and submitted after its
    /// Postbox commit. No "current account" or peer-only fallback.
    public static func record(ticket: JerkgramArchiveCaptureTicket,
                              chatPeerId: Int64, kind: JerkgramEventKind, senderPeerId: Int64?,
                              messageNamespace: Int32?, messageId: Int32?, observedAtMs: Int64,
                              payload: JerkgramEventPayload) {
        let category = self.category(kind)
        JerkgramArchiveOwnerRegistry.shared.admit(ticket, category: category) {
            self.queue.async {
                guard JerkgramArchiveOwnerRegistry.shared.epochMatches(ticket, category: category) else { return }
                self.sequenceCounter &+= 1
                let base = observedAtMs.multipliedReportingOverflow(by: 1_000)
                let sequence = base.overflow ? observedAtMs : base.partialValue.addingReportingOverflow(self.sequenceCounter).partialValue
                let event = JerkgramCanonicalEvent(accountPeerId: ticket.accountPeerId, chatPeerId: chatPeerId,
                    eventId: .random(), sequence: sequence, kind: kind, senderPeerId: senderPeerId,
                    messageNamespace: messageNamespace, messageId: messageId, observedAtMs: observedAtMs, payload: payload)
                if let dropped = self.backlog.enqueue(event) {
                    self.setAvailability(accountPeerId: dropped, dropped: true)
                    NSLog("[Jerkgram capture] uncommitted event displaced after bounded storage backlog")
                }
                let delay = self.backlog.batch(accountPeerId: ticket.accountPeerId, limit: self.maximumBatchSize).count >= self.maximumBatchSize ? 0.0 : self.maximumBatchDelay
                self.scheduleNextFlush(minimumDelay: delay)
            }
        }
    }

    private static func scheduleNextFlush(minimumDelay: Double = 0.0) {
        guard let retry = self.backlog.nextRetryTime() else {
            self.scheduledGeneration &+= 1
            self.scheduledAt = nil
            return
        }
        let now = self.monotonicNow
        let deadline = max(now + minimumDelay, retry)
        if let existing = self.scheduledAt, existing <= deadline { return }
        self.scheduledGeneration &+= 1
        let generation = self.scheduledGeneration
        self.scheduledAt = deadline
        self.queue.asyncAfter(deadline: .now() + max(0, deadline - now)) {
            guard self.scheduledGeneration == generation else { return }
            self.scheduledAt = nil
            if let peer = self.backlog.nextOwner(now: self.monotonicNow) {
                do { try self.flushOne(accountPeerId: peer) } catch {}
            }
            self.scheduleNextFlush()
        }
    }

    private static func flushOne(accountPeerId: Int64) throws {
        let batch = self.backlog.batch(accountPeerId: accountPeerId, limit: self.maximumBatchSize)
        guard !batch.isEmpty else { return }
        do {
            try self.store.appendBatchRecovering(batch)
            self.backlog.succeed(accountPeerId: accountPeerId, count: batch.count)
            self.setAvailability(accountPeerId: accountPeerId, unavailable: false)
            if !JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId) && self.backlog.batch(accountPeerId: accountPeerId, limit: 1).isEmpty {
                self.store.discardMemoryState(accountPeerId: accountPeerId)
            }
        } catch {
            self.backlog.fail(accountPeerId: accountPeerId, now: self.monotonicNow)
            self.setAvailability(accountPeerId: accountPeerId, unavailable: true)
            NSLog("[Jerkgram capture] owner append failed; retry scheduled")
            throw error
        }
    }

    private static func drain(accountPeerId: Int64) throws {
        while !self.backlog.batch(accountPeerId: accountPeerId, limit: 1).isEmpty {
            do { try self.flushOne(accountPeerId: accountPeerId) }
            catch { throw JerkgramSelectiveCleanupError.pendingWrites }
        }
    }

    /// Selected owner's accepted writes only. Other unavailable accounts
    /// cannot block a normal delete/export operation.
    public static func withFlushedWrites<T>(accountPeerId: Int64, _ body: @escaping () throws -> T) throws -> T {
        let operation = { () throws -> T in
            defer { self.scheduleNextFlush() }
            guard JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId) else { throw JerkgramCoreError.archiveOwnerUnavailable }
            try self.drain(accountPeerId: accountPeerId)
            guard JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: accountPeerId) else { throw JerkgramCoreError.archiveOwnerUnavailable }
            return try body()
        }
        if DispatchQueue.getSpecific(key: self.queueKey) != nil { return try operation() }
        return try self.queue.sync(execute: operation)
    }

    @discardableResult
    public static func markClearCommitted(accountPeerId: Int64, categories: Set<JerkgramLocalDataCategory>) -> String? {
        // Called on recorder worker just after canonical commit, before any
        // independent owner can fail. Old replay tickets for cleared groups
        // may not recreate those rows; other categories continue normally.
        precondition(DispatchQueue.getSpecific(key: self.queueKey) != nil)
        let generation = JerkgramArchiveOwnerRegistry.shared.markCleared(accountPeerId: accountPeerId, categories: categories)
        return generation
    }

    public static func flushSynchronously(accountPeerId: Int64) throws {
        try self.withFlushedWrites(accountPeerId: accountPeerId) {}
    }

    /// Compatibility for independent historical host fixtures; production UI
    /// must use the account-scoped operation above.
    public static func withFlushedWrites<T>(_ body: @escaping () throws -> T) throws -> T {
        let operation = { () throws -> T in
            defer { self.scheduleNextFlush() }
            for peer in Array(self.backlog.owners.keys) { try self.drain(accountPeerId: peer) }
            return try body()
        }
        if DispatchQueue.getSpecific(key: self.queueKey) != nil { return try operation() }
        return try self.queue.sync(execute: operation)
    }
}
