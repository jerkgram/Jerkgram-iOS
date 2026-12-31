import Foundation
import Postbox

public func jerkgramLegacyProfileHistoryToken(account: Account) -> JerkgramLegacyProfileHistoryToken? {
    return JerkgramLegacyProfileHistoryLifecycle.shared.token(instance: account.postbox.jerkgramHistoryOwnerInstance, accountPeerId: account.peerId.toInt64())
}
func jerkgramLegacyProfileHistoryToken(transaction: Transaction, accountPeerId: PeerId) -> JerkgramLegacyProfileHistoryToken? {
    guard let instance = transaction.jerkgramHistoryOwnerInstance else { return nil }
    return JerkgramLegacyProfileHistoryLifecycle.shared.token(instance: instance, accountPeerId: accountPeerId.toInt64())
}

/// Only records whose scope and complete payload are recognized are eligible for
/// an explicit clear. No database or directory is unlinked by name.
public struct JerkgramProfileHistorySelection {
    fileprivate let token: JerkgramLegacyProfileHistoryToken
    fileprivate var observer: JerkgramProfileArchiveStore.Review?
    public var hasObserver: Bool { self.observer != nil }
    public fileprivate(set) var observerHasHistory = false
    fileprivate var records: [String: Fingerprint] = [:]
    public fileprivate(set) var bytes: Int64 = 0
    public fileprivate(set) var incomplete = false

    // Keep only a typed digest. An old string and JSON bytes with the same
    // contents must not be interchangeable between review and confirmation.
    fileprivate enum Fingerprint: Equatable {
        case bytes(Data)
        case text(Data)
        case sessionStart(Int64)

        init?(_ value: Any) {
            if let data = value as? Data {
                self = .bytes(sha256Digest(data))
            } else if let text = value as? String {
                self = .text(sha256Digest(Data(text.utf8)))
            } else if let number = value as? NSNumber, ["i", "q"].contains(String(cString: number.objCType)),
                      number.int64Value > 0 {
                self = .sessionStart(number.int64Value)
            } else {
                return nil
            }
        }
    }

    fileprivate var receipt: JerkgramProfileClearReceipt?

    fileprivate mutating func include(_ key: String, _ value: Any, size: Int) {
        guard let fingerprint = Fingerprint(value) else { self.incomplete = true; return }
        self.records[key] = fingerprint
        self.bytes += Int64(size)
    }
}

public func jerkgramReviewProfileHistory(_ account: Account, allowed: () -> Bool) -> JerkgramProfileHistorySelection? {
    guard let token = jerkgramLegacyProfileHistoryToken(account: account), allowed() else { return nil }
    let observer: JerkgramProfileArchiveStore.Review?
    let hasRows: Bool
    do {
        observer = try account.jerkgramProfileArchive?.review()
        if let observer, let store = account.jerkgramProfileArchive {
            hasRows = try store.containsHistory(observer, allowed: allowed)
        } else {
            hasRows = false
        }
    } catch { return nil }
    guard observer == nil || observer?.token == token else { return nil }
    return JerkgramLegacyProfileHistoryLifecycle.shared.archiveSnapshot(token) {
        var selection = JerkgramProfileHistorySelection.capture(token, observer: observer, allowed: allowed)
        selection.observerHasHistory = hasRows
        return selection
    }
}

private extension JerkgramProfileHistorySelection {
    static func capture(_ token: JerkgramLegacyProfileHistoryToken, observer: JerkgramProfileArchiveStore.Review?,
                        recovering: Bool = false, allowed: () -> Bool) -> Self {
        var selection = Self(token: token, observer: observer)
        typealias Source = JerkgramProfileArchiveRow.LegacyKey
        do {
            selection.receipt = try JerkgramProfileClearReceipt.read(token)
            if !recovering && selection.receipt?.pending == true { selection.incomplete = true; return selection }
        } catch {
            selection.incomplete = true
            return selection
        }
        let owner = String(token.accountPeerId)
        func isPeer(_ suffix: Substring) -> Bool {
            guard let id = Int64(suffix) else { return false }
            return id != 0 && String(id) == suffix
        }
        let formats: [(String, (Data) -> Bool)] = [
            ("ProfileHistory.V11G.\(owner).", { jerkgramEditableObservation(JerkgramObservedProfileHistoryV11G.self, from: $0) != nil }),
            ("ProfileIntel3.PersonalChannel.\(owner).", { jerkgramEditableObservation(JerkgramPersonalChannelHistoryV11G.self, from: $0) != nil }),
            ("PresenceHistory1.\(owner).", { jerkgramEditableObservation([JerkgramPresenceHistoryEvent].self, from: $0) != nil }),
            ("GiftHistory1.\(owner).", { jerkgramEditableObservation([JerkgramGiftHistoryEntry].self, from: $0) != nil })
        ]
        let intel = "ProfileIntel2.\(owner)."
        let reports = ["Research.ProfileIntel1.\(owner).", "Research.ProfileIntel2.\(owner)."]
        for (key, value) in Source.defaultsSnapshot() {
            guard allowed() else { selection.incomplete = true; break }
            let namespace: String
            if token.testingEnvironment {
                guard key.hasPrefix(token.defaultsPrefix) else { continue }
                namespace = token.defaultsPrefix
            } else {
                guard let prefix = Source.namespace(in: key) else { continue }
                namespace = prefix
            }
            let name = key.dropFirst(namespace.count)
            if let (prefix, recognizes) = formats.first(where: { name.hasPrefix($0.0) }) {
                guard isPeer(name.dropFirst(prefix.count)), let data = value as? Data, recognizes(data) else {
                    selection.incomplete = true
                    continue
                }
                selection.include(key, data, size: data.count)
            } else if name.hasPrefix(intel) {
                let parts = name.dropFirst(intel.count).split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count == 2, isPeer(parts[0]) else { selection.incomplete = true; continue }
                if parts[1] == "SessionStart", value is NSNumber {
                    selection.include(key, value, size: MemoryLayout<Int64>.size)
                } else if ["Snapshot", "History", "Started", "Updated"].contains(parts[1]), let text = value as? String {
                    selection.include(key, text, size: text.utf8.count)
                } else {
                    selection.incomplete = true
                }
            } else if let prefix = reports.first(where: { name.hasPrefix($0) }) {
                let suffix = name.dropFirst(prefix.count)
                guard ["Target", "Status", "Report", "Updated", "PreviousReport", "PreviousUpdated"].contains(suffix),
                      let text = value as? String else { selection.incomplete = true; continue }
                selection.include(key, text, size: text.utf8.count)
            }
        }
        return selection
    }

    /// The caller holds the account's clearing generation. No SQL work runs
    /// on the shared Defaults queue. The original intent is durable before
    /// SQL commits and remains resumable until both owners acknowledge it.
    func apply(_ database: JerkgramProfileArchiveStore?, during boundary: JerkgramLegacyProfileHistoryToken,
               allowed: () -> Bool, onlyDatabase: Bool = false) throws {
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        let defaults = UserDefaults.standard
        let receipt = self.receipt.flatMap { $0.pending || onlyDatabase ? $0.id : nil } ?? UUID().uuidString.lowercased()
        let pending = JerkgramProfileClearReceipt(id: receipt, pending: true)
        let completed = JerkgramProfileClearReceipt(id: receipt, pending: false)
        func check(_ expected: JerkgramProfileClearReceipt?) throws {
            guard !self.incomplete, allowed(), lifecycle.isClearing(boundary),
                  try JerkgramProfileClearReceipt.read(boundary) == expected else { throw JerkgramProfileClearReceipt.Failure.invalid }
            for (key, fingerprint) in self.records {
                guard allowed(), lifecycle.isClearing(boundary), let value = JerkgramProfileArchiveRow.LegacyKey.persistedValue(for: key),
                      Fingerprint(value) == fingerprint else { throw JerkgramProfileClearReceipt.Failure.invalid }
            }
        }
        func prepare() throws {
            try lifecycle.queue.sync {
                try check(self.receipt)
                if !onlyDatabase && database != nil { try pending.write(boundary) }
            }
        }
        if let observed = self.observer {
            guard let database, observed.token == self.token else { throw JerkgramProfileClearReceipt.Failure.invalid }
            try lifecycle.queue.sync { try check(self.receipt) }
            try database.clear(observed, during: boundary, allowed: allowed, prepare: prepare)
        } else if database != nil {
            try prepare()
        }
        if !onlyDatabase {
            guard try lifecycle.clearLegacy(boundary, {
                try check(database == nil ? self.receipt : pending)
                for key in self.records.keys {
                    guard allowed(), lifecycle.isClearing(boundary) else { throw JerkgramProfileClearReceipt.Failure.invalid }
                    defaults.removeObject(forKey: key)
                }
                guard defaults.synchronize(), allowed(), lifecycle.isClearing(boundary),
                      self.records.keys.allSatisfy({ JerkgramProfileArchiveRow.LegacyKey.persistedValue(for: $0) == nil }) else {
                    throw JerkgramProfileClearReceipt.Failure.invalid
                }
                try checkReceipt()
            }) else { throw JerkgramProfileClearReceipt.Failure.invalid }
        }
        if self.observer != nil {
            try database?.finishClear(boundary, receipt: receipt, allowed: allowed)
        }

        func checkReceipt() throws {
            guard try JerkgramProfileClearReceipt.read(boundary) == (database == nil ? self.receipt : pending) else {
                throw JerkgramProfileClearReceipt.Failure.invalid
            }
            if database != nil {
                do { try completed.write(boundary) } catch {
                    try? pending.write(boundary)
                    throw error
                }
            }
        }
    }
}

/// Admission is closed synchronously for a known pending intent. Only
/// the small Defaults marker is consulted here, never SQL or a file scan.
func jerkgramScheduleProfileRecovery(_ database: JerkgramProfileArchiveStore, token: JerkgramLegacyProfileHistoryToken) {
    let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
    let pending = (try? JerkgramProfileClearReceipt.read(token))?.pending == true
    let opening = pending ? lifecycle.beginClear(replacing: token) : nil
    guard !pending || opening != nil else { return }
    database.scheduleRecovery {
        do {
            try jerkgramResumeProfileClear(database, token: token, opening: opening)
        } catch {
            if let opening { lifecycle.finishClear(opening) }
        }
    }
}

/// A completed clear from an earlier native record can reconcile older
/// authenticated SQL rows but cannot delete newer Defaults.
func jerkgramResumeProfileClear(_ database: JerkgramProfileArchiveStore, token: JerkgramLegacyProfileHistoryToken,
                               opening: JerkgramLegacyProfileHistoryToken? = nil) throws {
    let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
    let receipt = try JerkgramProfileClearReceipt.read(token)
    let current = opening ?? token
    let state = try database.clearState(current)
    guard receipt?.pending == true || state?.pending == true ||
          (state != nil && receipt != nil && state?.applied != receipt?.id) else {
        if let opening { lifecycle.finishClear(opening) }
        return
    }
    let observer = state?.review
    guard let boundary = opening ?? lifecycle.beginClear(replacing: token) else {
        throw JerkgramProfileClearReceipt.Failure.invalid
    }
    let onlyDatabase = receipt?.pending == false
    do {
        let selection = lifecycle.queue.sync { () -> JerkgramProfileHistorySelection in
            if onlyDatabase {
                return JerkgramProfileHistorySelection(token: current, observer: observer, receipt: receipt)
            }
            return JerkgramProfileHistorySelection.capture(current, observer: observer, recovering: true,
                                                          allowed: { lifecycle.isClearing(boundary) })
        }
        guard selection.receipt == receipt else { throw JerkgramProfileClearReceipt.Failure.invalid }
        try selection.apply(database, during: boundary, allowed: { lifecycle.isClearing(boundary) }, onlyDatabase: onlyDatabase)
        lifecycle.finishClear(boundary)
    } catch {
        // Do not admit newer observations into a still-pending deletion.
        lifecycle.finishClear(boundary)
        throw error
    }
}

public func jerkgramClearReviewedProfiles(_ account: Account, selection: JerkgramProfileHistorySelection,
                                          allowed: @escaping () -> Bool, completion: @escaping (JerkgramLegacyProfileHistoryToken?) -> Void) {
    precondition(Thread.isMainThread)
    let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
    guard !selection.incomplete, selection.hasObserver || !selection.records.isEmpty, allowed(),
          jerkgramLegacyProfileHistoryToken(account: account) == selection.token,
          let boundary = lifecycle.beginClear(replacing: selection.token) else {
        completion(nil)
        return
    }
    NotificationCenter.default.post(name: Notification.Name("JerkgramProfileHistoryWillClear"), object: account)
    DispatchQueue.global(qos: .utility).async {
        let finished: Bool
        do {
            try selection.apply(account.jerkgramProfileArchive, during: boundary, allowed: allowed)
            finished = true
        } catch {
            finished = false
        }
        if account.jerkgramProfileArchive != nil, !finished,
           (try? JerkgramProfileClearReceipt.read(boundary))?.pending == true {
            lifecycle.finishClear(boundary)
        } else {
            lifecycle.finishClear(boundary)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("JerkgramProfileHistoryClearFinished"), object: account)
            completion(finished && allowed() && lifecycle.isCurrent(boundary) ? boundary : nil)
        }
    }
}
