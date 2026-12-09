import Foundation

/// Runtime capability for the exact native Postbox instance. The peer id and
/// environment determine legacy storage namespace; the instance and revision
/// distinguish old callbacks after clear, logout or account replacement.
public struct JerkgramLegacyProfileHistoryToken: Equatable {
    public let accountPeerId: Int64
    public let recordId: Int64
    public let testingEnvironment: Bool
    fileprivate let instance: UUID
    fileprivate let revision: UInt64

    public var defaultsPrefix: String {
        return self.testingEnvironment ? "jerkgram.testing." : "jerkgram."
    }
}

/// Shared owner for old Defaults-backed profile/presence/gift histories. Token
/// acquisition/revocation is cheap and nonblocking with respect to disk I/O.
/// All legacy write and clear work runs on one utility queue. New observations
/// are not admitted during an explicit clear; old callbacks cannot repopulate
/// from their previously loaded values after the clear boundary.
public final class JerkgramLegacyProfileHistoryLifecycle {
    public static let shared = JerkgramLegacyProfileHistoryLifecycle()
    public let queue = DispatchQueue(label: "org.jerkgram.profile-history.legacy", qos: .utility)
    private let lock = NSLock()
    private struct Entry {
        let accountPeerId: Int64
        let recordId: Int64
        let testingEnvironment: Bool
        var revision: UInt64
        var clearing: Bool
    }
    private var entries: [UUID: Entry] = [:]
    private var revision: UInt64 = 0
    private var pendingCount = 0
    private let maximumPending = 4096
    private var pendingByInstance: [UUID: Int] = [:]
    private let maximumPendingPerInstance = 1024
    // Queue-confined invalidators; callbacks must not dispatch synchronously
    // to the observer/Postbox or this queue.
    private var invalidators: [String: (Int64, Bool) -> Void] = [:]

    private func tokenLocked(_ instance: UUID, _ entry: Entry) -> JerkgramLegacyProfileHistoryToken {
        return JerkgramLegacyProfileHistoryToken(accountPeerId: entry.accountPeerId, recordId: entry.recordId,
            testingEnvironment: entry.testingEnvironment, instance: instance, revision: entry.revision)
    }

    @discardableResult func register(instance: UUID, accountPeerId: Int64, recordId: Int64, testingEnvironment: Bool,
                                    suspendUntilReady: Bool = false) -> JerkgramLegacyProfileHistoryToken? {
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
        let conflicts = self.entries.filter { $0.value.accountPeerId == accountPeerId && $0.value.testingEnvironment == testingEnvironment }
        for (id, var entry) in conflicts {
            entry.revision = self.revision
            self.entries[id] = entry
        }
        let entry = Entry(accountPeerId: accountPeerId, recordId: recordId, testingEnvironment: testingEnvironment, revision: self.revision, clearing: suspendUntilReady)
        self.entries[instance] = entry
        let token = self.tokenLocked(instance, entry)
        self.lock.unlock()
        if !retired.isEmpty || !conflicts.isEmpty { self.invalidateAsync(accountPeerId: accountPeerId, testingEnvironment: testingEnvironment) }
        return token
    }

    func unregister(instance: UUID) {
        self.lock.lock()
        let removed = self.entries.removeValue(forKey: instance)
        self.lock.unlock()
        if let removed { self.invalidateAsync(accountPeerId: removed.accountPeerId, testingEnvironment: removed.testingEnvironment) }
    }

    private func uniquelyOwnedLocked(_ entry: Entry) -> Bool {
        // The compatibility namespace does not include a record id. Never let
        // two simultaneous records of the same logical account claim it.
        return self.entries.values.filter { $0.accountPeerId == entry.accountPeerId && $0.testingEnvironment == entry.testingEnvironment }.count == 1
    }

    func token(instance: UUID, accountPeerId: Int64) -> JerkgramLegacyProfileHistoryToken? {
        self.lock.lock(); defer { self.lock.unlock() }
        guard let entry = self.entries[instance], entry.accountPeerId == accountPeerId, !entry.clearing, self.uniquelyOwnedLocked(entry) else { return nil }
        return self.tokenLocked(instance, entry)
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

    func beginClear(instance: UUID, accountPeerId: Int64) -> JerkgramLegacyProfileHistoryToken? {
        self.lock.lock(); defer { self.lock.unlock() }
        guard var entry = self.entries[instance], entry.accountPeerId == accountPeerId, !entry.clearing, self.uniquelyOwnedLocked(entry) else { return nil }
        self.revision &+= 1
        entry.revision = self.revision
        entry.clearing = true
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
        guard var entry = self.entries[token.instance], entry.clearing, self.tokenLocked(token.instance, entry) == token else { return }
        entry.clearing = false
        self.entries[token.instance] = entry
    }

    public func registerCacheInvalidator(owner: String, invalidate: @escaping (Int64, Bool) -> Void) {
        self.queue.async { self.invalidators[owner] = invalidate }
    }

    private func invalidateAsync(accountPeerId: Int64, testingEnvironment: Bool) {
        self.queue.async { for invalidate in self.invalidators.values { invalidate(accountPeerId, testingEnvironment) } }
    }

    public func enqueue(_ token: JerkgramLegacyProfileHistoryToken?, _ body: @escaping (JerkgramLegacyProfileHistoryToken?) -> Void) {
        guard let token else { body(nil); return }
        self.lock.lock()
        guard let entry = self.entries[token.instance], !entry.clearing,
              self.uniquelyOwnedLocked(entry), self.tokenLocked(token.instance, entry) == token,
              self.pendingCount < self.maximumPending,
              self.pendingByInstance[token.instance, default: 0] < self.maximumPendingPerInstance else {
            self.lock.unlock()
            body(nil)
            return
        }
        self.pendingCount += 1
        self.pendingByInstance[token.instance, default: 0] += 1
        self.lock.unlock()
        self.queue.async {
            defer {
                self.lock.lock()
                self.pendingCount -= 1
                let remaining = self.pendingByInstance[token.instance, default: 1] - 1
                if remaining == 0 { self.pendingByInstance.removeValue(forKey: token.instance) }
                else { self.pendingByInstance[token.instance] = remaining }
                self.lock.unlock()
            }
            // Re-check after any waiting on the owner queue. A clear may have
            // invalidated an otherwise valid admission.
            if self.isCurrent(token) { body(token) } else { body(nil) }
        }
    }

    /// Observer utility queue only. Capture Foundation values after earlier
    /// admitted legacy writers, without moving SQL work onto this queue.
    func archiveSnapshot<T>(_ token: JerkgramLegacyProfileHistoryToken, _ body: () -> T) -> T? {
        return self.queue.sync {
            guard self.isCurrent(token) else { return nil }
            let value = body()
            guard self.isCurrent(token) else { return nil }
            return value
        }
    }

    /// Observer utility queue only. Queued old writers fail admission. A writer
    /// already executing completes before the deletion, then caches are invalidated.
    func clearLegacy(_ token: JerkgramLegacyProfileHistoryToken, _ body: () throws -> Void) rethrows -> Bool {
        return try self.queue.sync {
            guard self.isClearing(token) else { return false }
            for invalidate in self.invalidators.values { invalidate(token.accountPeerId, token.testingEnvironment) }
            try body()
            return self.isClearing(token)
        }
    }
}
