import Foundation

/// Runtime capability for the exact native Postbox instance. The peer id and
/// environment determine legacy storage namespace; the instance and revision
/// distinguish old callbacks after clear, logout or account replacement.
public struct JerkgramLegacyProfileHistoryToken: Equatable {
    public let accountPeerId: Int64
    public let recordId: Int64
    public let testingEnvironment: Bool
    let instance: UUID
    fileprivate let revision: UInt64

    public var defaultsPrefix: String {
        return self.testingEnvironment ? "jerkgram.testing." : "jerkgram."
    }

    // The transfer journal and the profile store recover independently. A
    // missing database is not proof of an outstanding profile deletion.
    public var canDismissProfileClearNotice: Bool {
        do {
            return try JerkgramProfileClearReceipt.read(self)?.pending != true
        } catch {
            return false
        }
    }
}

/// Both Build203 stores use the logical account's receipt, independent
/// of the native record id. Keep its exact spelling when resuming a clear.
struct JerkgramProfileClearReceipt: Equatable {
    let id: String
    let pending: Bool

    enum Failure: Error { case invalid }

    static func key(_ token: JerkgramLegacyProfileHistoryToken) -> String {
        return token.defaultsPrefix + "ProfileHistoryLifecycle.Clear.\(token.accountPeerId)"
    }

    static func read(_ token: JerkgramLegacyProfileHistoryToken, in defaults: UserDefaults = .standard) throws -> Self? {
        guard let value = defaults.object(forKey: self.key(token)) else { return nil }
        guard let text = value as? String else { throw Failure.invalid }
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, fields[0] == "complete" || fields[0] == "pending",
              UUID(uuidString: String(fields[1])) != nil else { throw Failure.invalid }
        return Self(id: String(fields[1]), pending: fields[0] == "pending")
    }

    func write(_ token: JerkgramLegacyProfileHistoryToken, in defaults: UserDefaults = .standard) throws {
        let key = Self.key(token)
        defaults.set((self.pending ? "pending:" : "complete:") + self.id, forKey: key)
        guard defaults.synchronize(), try Self.read(token, in: defaults) == self else { throw Failure.invalid }
    }
}

/// Shared owner for old Defaults-backed profile/presence/gift histories. Token
/// acquisition/revocation is cheap and nonblocking with respect to disk I/O.
/// Archive snapshots and explicit clears share a utility queue.
public final class JerkgramLegacyProfileHistoryLifecycle {
    public static let shared = JerkgramLegacyProfileHistoryLifecycle()
    public let queue = DispatchQueue(label: "org.jerkgram.profile-history.legacy", qos: .utility)
    private let lock = NSLock()
    private struct Entry {
        let accountPeerId: Int64
        let recordId: Int64
        let testingEnvironment: Bool
        var revision: UInt64
        var archiveRevision: UInt64
        // A conflict revokes the data token without transferring ownership of
        // an in-flight clear. Only that clear may reopen admission when it exits.
        var clearRevision: UInt64?
        var clearing: Bool { self.clearRevision != nil }
        var retainsExcluded: ((Int64) -> Bool)?
    }
    private var entries: [UUID: Entry] = [:]
    private var revision: UInt64 = 0

    private func tokenLocked(_ instance: UUID, _ entry: Entry) -> JerkgramLegacyProfileHistoryToken {
        return JerkgramLegacyProfileHistoryToken(accountPeerId: entry.accountPeerId, recordId: entry.recordId,
            testingEnvironment: entry.testingEnvironment, instance: instance, revision: entry.revision)
    }

    @discardableResult func register(instance: UUID, accountPeerId: Int64, recordId: Int64, testingEnvironment: Bool,
                                    retainsExcluded: ((Int64) -> Bool)? = nil) -> JerkgramLegacyProfileHistoryToken? {
        self.lock.lock()
        if let entry = self.entries[instance] {
            let token = self.tokenLocked(instance, entry)
            self.lock.unlock()
            return token
        }
        self.revision &+= 1
        let retired = self.entries.filter { $0.key != instance && $0.value.recordId == recordId && $0.value.testingEnvironment == testingEnvironment && $0.value.accountPeerId == accountPeerId }
        for (id, _) in retired { self.entries.removeValue(forKey: id) }
        // Invalidate old callbacks permanently even if a colliding record is
        // subsequently retired and the namespace becomes uniquely owned.
        let conflicts = self.entries.filter { $0.value.accountPeerId == accountPeerId }
        for (id, var entry) in conflicts {
            entry.archiveRevision = self.revision
            if entry.testingEnvironment == testingEnvironment { entry.revision = self.revision }
            self.entries[id] = entry
        }
        let entry = Entry(accountPeerId: accountPeerId, recordId: recordId, testingEnvironment: testingEnvironment, revision: self.revision, archiveRevision: self.revision, clearRevision: nil, retainsExcluded: retainsExcluded)
        self.entries[instance] = entry
        let token = self.tokenLocked(instance, entry)
        self.lock.unlock()
        return token
    }

    func unregister(instance: UUID) {
        self.lock.lock()
        self.entries.removeValue(forKey: instance)
        self.lock.unlock()
    }

    private func uniquelyOwnedLocked(_ entry: Entry) -> Bool {
        // The compatibility namespace does not include a record id. Never let
        // two simultaneous records of the same logical account claim it.
        // The caller already resolved this entry. Stop at the first
        // competing owner without allocating a filtered collection.
        if self.entries.count == 1 { return true }
        var found = false
        for other in self.entries.values where other.accountPeerId == entry.accountPeerId && other.testingEnvironment == entry.testingEnvironment {
            if found { return false }
            found = true
        }
        return found
    }

    func token(instance: UUID, accountPeerId: Int64) -> JerkgramLegacyProfileHistoryToken? {
        self.lock.lock(); defer { self.lock.unlock() }
        guard let entry = self.entries[instance], entry.accountPeerId == accountPeerId, !entry.clearing, self.uniquelyOwnedLocked(entry) else { return nil }
        return self.tokenLocked(instance, entry)
    }

    // Build203 Documents and its existing key are scoped by the numerical
    // peer alone. A test account with that ID also excludes production.
    // The owner's own profile clear must not revoke the enclosing transfer.
    func archiveRevision(instance: UUID, peer: Int64, record: Int64) -> UInt64? {
        self.lock.lock(); defer { self.lock.unlock() }
        guard let entry = self.entries[instance], entry.accountPeerId == peer,
              entry.recordId == record, !entry.testingEnvironment,
              !self.entries.contains(where: { $0.key != instance && $0.value.accountPeerId == peer }) else { return nil }
        return entry.archiveRevision
    }

    /// Compatibility reader only; a peer id alone is insufficient when more
    /// than one registered environment/record matches. Prefer exact Account.
    public func token(accountPeerId: Int64) -> JerkgramLegacyProfileHistoryToken? {
        self.lock.lock(); defer { self.lock.unlock() }
        let matching = self.entries.filter { $0.value.accountPeerId == accountPeerId }
        guard matching.count == 1, let (instance, entry) = matching.first, !entry.clearing else { return nil }
        return self.tokenLocked(instance, entry)
    }

    public func isCurrent(_ token: JerkgramLegacyProfileHistoryToken) -> Bool {
        self.lock.lock(); defer { self.lock.unlock() }
        guard let entry = self.entries[token.instance], !entry.clearing, self.uniquelyOwnedLocked(entry) else { return false }
        return self.tokenLocked(token.instance, entry) == token
    }

    func retainsExcluded(instance: UUID, account: Int64, chat: Int64) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let entry = self.entries[instance], entry.accountPeerId == account, !entry.testingEnvironment,
              !entry.clearing, self.uniquelyOwnedLocked(entry) else { return false }
        return entry.retainsExcluded?(chat) == true
    }

    func beginClear(replacing expected: JerkgramLegacyProfileHistoryToken) -> JerkgramLegacyProfileHistoryToken? {
        self.lock.lock(); defer { self.lock.unlock() }
        let instance = expected.instance
        guard var entry = self.entries[instance], !entry.clearing, self.uniquelyOwnedLocked(entry),
              self.tokenLocked(instance, entry) == expected else { return nil }
        self.revision &+= 1
        entry.revision = self.revision
        entry.clearRevision = self.revision
        self.entries[instance] = entry
        return self.tokenLocked(instance, entry)
    }

    func isClearing(_ token: JerkgramLegacyProfileHistoryToken) -> Bool {
        self.lock.lock(); defer { self.lock.unlock() }
        guard let entry = self.entries[token.instance], entry.clearing, self.uniquelyOwnedLocked(entry) else { return false }
        return self.tokenLocked(token.instance, entry) == token
    }

    func finishClear(_ token: JerkgramLegacyProfileHistoryToken) {
        self.lock.lock(); defer { self.lock.unlock() }
        guard var entry = self.entries[token.instance], entry.clearRevision == token.revision else { return }
        entry.clearRevision = nil
        self.entries[token.instance] = entry
    }

    func archiveSnapshot<T>(_ token: JerkgramLegacyProfileHistoryToken, _ body: () -> T) -> T? {
        return self.queue.sync {
            guard self.isCurrent(token) else { return nil }
            let value = body()
            guard self.isCurrent(token) else { return nil }
            return value
        }
    }

    func clearLegacy(_ token: JerkgramLegacyProfileHistoryToken, _ body: () throws -> Void) rethrows -> Bool {
        return try self.queue.sync {
            guard self.isClearing(token) else { return false }
            try body()
            return self.isClearing(token)
        }
    }
}

/// A Codable projection may silently drop a future field. Do not edit that record.
public func jerkgramEditableObservation<Value: Codable>(_ type: Value.Type, from data: Data) -> Value? {
    guard let value = try? JSONDecoder().decode(type, from: data),
          let encoded = try? JSONEncoder().encode(value),
          let original = try? JSONSerialization.jsonObject(with: data) as? NSObject,
          let written = try? JSONSerialization.jsonObject(with: encoded),
          original.isEqual(written) else { return nil }
    return value
}
