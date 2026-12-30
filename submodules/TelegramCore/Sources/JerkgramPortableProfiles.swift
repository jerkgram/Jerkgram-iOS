import Foundation

/// Only histories already read by Foundation. Never accept arbitrary Defaults
/// keys, account policy, observers, reports or assignments from a backup.
public struct JerkgramPortableProfiles: Equatable {
    public let owner: Int64
    public private(set) var records: [String: Data] = [:]
    private var conflicts = Set<String>()
    private var bytes = 0

    public init(owner: Int64) { self.owner = owner }

    private static let families = ["ProfileHistory.V11G", "ProfileIntel3.PersonalChannel", "PresenceHistory1", "GiftHistory1"]

    public func peer(for key: String) -> Int64? {
        guard self.owner > 0 else { return nil }
        guard key.hasPrefix("jerkgram.") else { return nil }
        for family in Self.families {
            let prefix = "jerkgram.\(family).\(self.owner)."
            if key.hasPrefix(prefix) {
                let suffix = key.dropFirst(prefix.count)
                guard let id = Int64(suffix), id > 0, String(id) == suffix else { return nil }
                return id
            }
        }
        return nil
    }

    /// The release appended observations and kept a copy of the last one
    /// in "current". A prefix proves inclusion only when that copy also
    /// agrees. Gift entries change in place and have no such ordering.
    private enum Observations {
        case profiles([JerkgramObservedProfileSnapshotV11G])
        case channels([JerkgramPersonalChannelObservationV11G])
        case presence([JerkgramPresenceHistoryEvent])
        case exactOnly

        func includes(_ source: Self) -> Bool {
            switch (self, source) {
            case let (.profiles(a), .profiles(b)): return a.starts(with: b)
            case let (.channels(a), .channels(b)): return a.starts(with: b)
            case let (.presence(a), .presence(b)): return a.starts(with: b)
            default: return false
            }
        }
    }

    private func observations(_ data: Data, key: String, peer: Int64) -> Observations? {
        switch key {
        case "jerkgram.ProfileHistory.V11G.\(self.owner).\(peer)":
            guard let history = jerkgramEditableObservation(JerkgramObservedProfileHistoryV11G.self, from: data) else { return nil }
            return history.current == history.events.last ? .profiles(history.events) : .exactOnly
        case "jerkgram.ProfileIntel3.PersonalChannel.\(self.owner).\(peer)":
            guard let history = jerkgramEditableObservation(JerkgramPersonalChannelHistoryV11G.self, from: data) else { return nil }
            return history.current == history.events.last ? .channels(history.events) : .exactOnly
        case "jerkgram.PresenceHistory1.\(self.owner).\(peer)":
            guard let events = jerkgramEditableObservation([JerkgramPresenceHistoryEvent].self, from: data) else { return nil }
            return .presence(events)
        case "jerkgram.GiftHistory1.\(self.owner).\(peer)":
            guard jerkgramEditableObservation([JerkgramGiftHistoryEntry].self, from: data) != nil else { return nil }
            return .exactOnly
        default:
            return nil
        }
    }

    /// Build203 kept several immutable legacy_sources rows per Defaults key.
    /// Keep a complete original value, never infer chronology from a row id,
    /// timestamp, archive page order or the number of items on its own.
    public mutating func admit(key: String, peer: Int64, data: Data) throws {
        guard self.peer(for: key) == peer, !self.conflicts.contains(key) else { throw Failure.unrecognized }
        let prior = self.records[key]
        guard prior != data else { return }
        guard let next = self.observations(data, key: key, peer: peer) else { throw Failure.unrecognized }
        if let prior {
            guard let existing = self.observations(prior, key: key, peer: peer) else { throw Failure.unrecognized }
            if existing.includes(next) { return }
            if !next.includes(existing) {
                self.records.removeValue(forKey: key)
                self.bytes -= prior.count
                self.conflicts.insert(key)
                throw Failure.conflict
            }
        }
        let remaining = self.bytes - (prior?.count ?? 0)
        guard data.count <= 64 * 1024 * 1024 - remaining else { throw Failure.tooLarge }
        self.records[key] = data
        self.bytes = remaining + data.count
    }

    public enum Failure: Error { case unrecognized, conflict, tooLarge }

    private func ready(_ defaults: UserDefaults) -> Bool {
        let key = "jerkgram.ProfileHistoryLifecycle.Clear.\(self.owner)"
        guard let value = defaults.object(forKey: key) else { return true }
        guard let status = value as? String, status.hasPrefix("complete:") else { return false }
        return UUID(uuidString: String(status.dropFirst("complete:".count))) != nil
    }

    /// Called only on the export worker. Keep the lifecycle queue free during
    /// validation, encoding and ZIP work. Reject an intervening clear.
    public static func capture(_ account: Account, allowed: () -> Bool) -> Self? {
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        guard allowed(), let token = jerkgramLegacyProfileHistoryToken(account: account), !token.testingEnvironment else { return nil }
        var result = Self(owner: token.accountPeerId)
        let defaults = UserDefaults.standard
        guard let values = lifecycle.archiveSnapshot(token, { () -> [String: Any]? in
            result.ready(defaults) ? JerkgramProfileArchiveRow.LegacyKey.defaultsSnapshot() : nil
        }) ?? nil else { return nil }
        do {
            for (key, value) in values {
                guard allowed() else { return nil }
                guard let peer = result.peer(for: key) else { continue }
                guard let data = value as? Data else { return nil }
                try result.admit(key: key, peer: peer, data: data)
            }
            try account.jerkgramProfileArchive?.refreshForExport(values, token: token, allowed: allowed)
        } catch { return nil }
        guard lifecycle.isCurrent(token), allowed() else { return nil }
        return result
    }

    /// Do any decoding on the transfer worker before writing the journal or
    /// the event file. The observer queue only has to check reviewed bytes.
    func prepare(defaults: UserDefaults, allowed: () -> Bool) -> Restore? {
        guard allowed(), self.ready(defaults) else { return nil }
        var existing: [String: Data] = [:]
        for (key, bytes) in self.records {
            guard allowed() else { return nil }
            guard let stored = defaults.object(forKey: key) else { continue }
            guard let current = stored as? Data else { return nil }
            if current != bytes {
                guard let peer = self.peer(for: key),
                      let local = self.observations(current, key: key, peer: peer),
                      let incoming = self.observations(bytes, key: key, peer: peer),
                      local.includes(incoming) else { return nil }
            }
            existing[key] = current
        }
        guard allowed() else { return nil }
        return Restore(incoming: self, existing: existing)
    }

    struct Restore {
        let incoming: JerkgramPortableProfiles
        let existing: [String: Data]

        func install(defaults: UserDefaults, allowed: () -> Bool) -> Bool {
            guard allowed(), self.incoming.ready(defaults) else { return false }
            for key in self.incoming.records.keys {
                guard allowed() else { return false }
                if let current = defaults.object(forKey: key) {
                    guard let prior = self.existing[key], current as? Data == prior else { return false }
                } else if self.existing[key] != nil {
                    return false
                }
            }
            if self.existing.count != self.incoming.records.count {
                for (key, bytes) in self.incoming.records where self.existing[key] == nil {
                    guard allowed(), defaults.object(forKey: key) == nil else { return false }
                    defaults.set(bytes, forKey: key)
                }
                guard allowed(), defaults.synchronize() else { return false }
            }
            return self.incoming.ready(defaults) && self.incoming.records.allSatisfy {
                allowed() && defaults.data(forKey: $0.key) == (self.existing[$0.key] ?? $0.value)
            } && allowed()
        }
    }

    public func prepareInstall(for account: Account, token: JerkgramLegacyProfileHistoryToken,
                               allowed: @escaping () -> Bool) -> (() -> Bool)? {
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        guard allowed(), token.accountPeerId == self.owner, !token.testingEnvironment,
              token == jerkgramLegacyProfileHistoryToken(account: account),
              let plan = self.prepare(defaults: .standard, allowed: allowed),
              lifecycle.isCurrent(token) else { return nil }
        return {
            guard allowed(), token == jerkgramLegacyProfileHistoryToken(account: account) else { return false }
            if plan.existing.count == plan.incoming.records.count {
                return lifecycle.archiveSnapshot(token) {
                    plan.install(defaults: .standard, allowed: allowed)
                } == true && allowed()
            }
            // Invalidate pre-import observations only if we have work to do.
            guard let boundary = lifecycle.beginClear(replacing: token) else { return false }
            defer { lifecycle.finishClear(boundary) }
            var installed = false
            let admitted = lifecycle.clearLegacy(boundary) {
                installed = plan.install(defaults: .standard, allowed: { allowed() && lifecycle.isClearing(boundary) })
            }
            return admitted && installed && allowed()
        }
    }
}
