import Foundation

public enum JerkgramGhostFlag: String, CaseIterable {
    case readMessages = "jerkgram.GhostMode.ReadMessages"
    case anonymousStories = "jerkgram.GhostMode.AnonymousStories"
    case typingActions = "jerkgram.GhostMode.TypingActions"
    case recordingActions = "jerkgram.GhostMode.HideRecording"
    case uploadingActions = "jerkgram.GhostMode.HideUploading"
    case stickerActivity = "jerkgram.GhostMode.HideStickerActivity"
    case gameActivity = "jerkgram.GhostMode.HideGameActivity"
    case emojiActivity = "jerkgram.GhostMode.HideEmojiActivity"
    case presence = "jerkgram.GhostMode.Presence"
    case scheduledSend = "jerkgram.GhostMode.ScheduledSend"

    public var supportsPeerOverride: Bool {
        switch self {
        case .presence, .scheduledSend: return false
        default: return true
        }
    }
}

/// Build203 settingsSnapshot. Missing means leave exceptions alone, an explicit empty map clears them.
public struct JerkgramGhostExceptionsSnapshot: Codable, Equatable {
    public static let key = "jerkgram.GhostMode.Exceptions"
    public let version: Int
    public let peers: [String: [String: Bool]]

    public var valid: Bool {
        guard self.version == 1, self.peers.count <= 100_000 else { return false }
        for (key, flags) in self.peers {
            guard let id = Int64(key), id != 0, String(id) == key, !flags.isEmpty,
                  flags.keys.allSatisfy({ JerkgramGhostFlag(rawValue: $0)?.supportsPeerOverride == true }) else { return false }
        }
        return true
    }

    /// JSONDecoder enforces actual booleans. A conditional cast to a dictionary of
    /// Swift Bool can also accept a stored NSNumber(0) or NSNumber(1).
    public init?(stored: Any) {
        guard JSONSerialization.isValidJSONObject(stored),
              let data = try? JSONSerialization.data(withJSONObject: stored),
              let peers = try? JSONDecoder().decode([String: [String: Bool]].self, from: data) else { return nil }
        self.version = 1
        self.peers = peers
        guard self.valid else { return nil }
    }

    /// Only this versioned entry is allowed to exceed the receipt's scalar limit.
    /// The digest must be reproducible after reopening, independent of dictionary order.
    public var recoveryValue: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard self.valid, let bytes = try? encoder.encode(self) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    public static func recover(_ value: String) -> Self? {
        guard let decoded = try? JSONDecoder().decode(Self.self, from: Data(value.utf8)),
              let roundTrip = decoded.recoveryValue, roundTrip.utf8.elementsEqual(value.utf8) else { return nil }
        return decoded
    }
}

public enum JerkgramGhostPeerOverride: Equatable {
    case inherit
    case suppress
    case allow
}

/// Call reload on account activation, before querying. Queries never read defaults.
/// All account and peer identifiers are canonical PeerId.toInt64() values.
public final class JerkgramGhostModePolicy {
    public static let shared = JerkgramGhostModePolicy()

    /// A live Account owns one token. Duplicate contexts for the same account
    /// share a reference count; the final token release makes it evictable.
    public final class Registration {
        private let release: () -> Void
        fileprivate init(release: @escaping () -> Void) { self.release = release }
        deinit { self.release() }
    }

    /// AccountManager has one current authorization record. Its id survives the
    /// transition to Account and a restart, unlike a screen or a phone number.
    public struct Login: Equatable {
        let recordId: Int64
        let testingEnvironment: Bool

        fileprivate var identifier: String {
            return (testingEnvironment ? "test/" : "main/") + String(recordId)
        }

        fileprivate static func valid(_ value: String) -> Bool {
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "main" || parts[0] == "test",
                  let id = Int64(parts[1]) else { return false }
            return String(id) == parts[1]
        }
    }

    // Only an explicit ON is staged. No global legacy flag identifies an owner.
    private static let pendingKey = "jerkgram.SafeLogin.PendingAccount.V1"

    private func pendingSelection(_ login: Login) -> Bool? {
        guard let value = defaults.object(forKey: Self.pendingKey) else { return false }
        guard let identifier = value as? String else { return nil }
        if Login.valid(identifier) { return identifier == login.identifier }
        let parts = identifier.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "applying1",
              let peer = Int64(parts[3]), peer != 0, String(peer) == parts[3],
              (parts[1] == "test") == (peer < 0) else { return nil }
        let record = parts[1...2].joined(separator: "/")
        guard Login.valid(record) else { return nil }
        return record == login.identifier
    }

    public func selectedBeforeLogin(_ login: Login) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return pendingSelection(login)
    }

    public func selectBeforeLogin(_ login: Login, enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let current = pendingSelection(login), current != enabled else { return }
        if enabled {
            defaults.set(login.identifier, forKey: Self.pendingKey)
        } else {
            defaults.removeObject(forKey: Self.pendingKey)
        }
    }

    public struct Selection: Equatable {
        public let ready: Bool
        public let enabled: Bool
        public let flags: [JerkgramGhostFlag: Bool]
    }

    public func selection(accountPeerId: Int64) -> Selection {
        lock.lock()
        defer { lock.unlock() }
        guard let config = configurations[accountPeerId] else {
            return Selection(ready: false, enabled: false, flags: [:])
        }
        return Selection(ready: config.valid && registrations[accountPeerId] != nil, enabled: config.masterEnabled, flags: config.flags)
    }

    private struct Configuration {
        var masterEnabled = false
        var flags: [JerkgramGhostFlag: Bool] = [:]
        var overrides: [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]] = [:]
        var valid = true

        // Absence of the story key denotes the pre-split format. Project
        // legacy decisions in memory, even with no active account, without
        // writing defaults on a read, login or interrupted archive restore.
        var includingLegacyStories: Configuration {
            guard valid, flags[.anonymousStories] == nil else { return self }
            var value = self
            value.flags[.anonymousStories] = flags[.readMessages]
            for (peer, rules) in overrides where rules[.anonymousStories] == nil {
                if let choice = rules[.readMessages] {
                    value.overrides[peer]?[.anonymousStories] = choice
                }
            }
            return value
        }
    }

    private let defaults: UserDefaults
    private let cacheLimit: Int
    private let lock = NSLock()
    private var configurations: [Int64: Configuration] = [:]
    private var recency: [Int64] = []
    private var registrations: [Int64: Int] = [:]

    public init(defaults: UserDefaults = .standard, cacheLimit: Int = 8) {
        self.defaults = defaults
        self.cacheLimit = min(16, max(4, cacheLimit))
    }

    private func key(_ accountPeerId: Int64, _ suffix: String) -> String {
        return "jerkgram.account.\(accountPeerId).setting.\(suffix)"
    }

    // UserDefaults stores booleans as CFBoolean NSNumbers. Reject numeric/string
    // coercions: e.g. a corrupted integer/string must not enable privacy behavior.
    private func boolean(_ object: Any) -> Bool? {
        guard let number = object as? NSNumber,
              String(cString: number.objCType) == String(cString: NSNumber(value: true).objCType),
              number == NSNumber(value: true) || number == NSNumber(value: false) else {
            return nil
        }
        return number.boolValue
    }

    private func readStored(_ accountPeerId: Int64) -> Configuration {
        var result = Configuration()
        if let value = defaults.object(forKey: key(accountPeerId, "jerkgram.GhostMode.Enabled")) {
            if let enabled = boolean(value) { result.masterEnabled = enabled }
            else { result.masterEnabled = false; result.valid = false }
        }
        for flag in JerkgramGhostFlag.allCases {
            if let value = defaults.object(forKey: key(accountPeerId, flag.rawValue)) {
                if let enabled = boolean(value) { result.flags[flag] = enabled }
                else { result.valid = false }
            }
        }
        guard let object = defaults.object(forKey: key(accountPeerId, JerkgramGhostExceptionsSnapshot.key)) else {
            return result
        }
        guard let peers = object as? [String: Any] else {
            result.valid = false
            return result
        }
        for (peerKey, value) in peers {
            guard let peerId = Int64(peerKey), String(peerId) == peerKey,
                  let flags = value as? [String: Any] else {
                result.valid = false
                continue
            }
            for (flagKey, value) in flags {
                guard let flag = JerkgramGhostFlag(rawValue: flagKey),
                      flag.supportsPeerOverride, let enabled = boolean(value) else {
                    result.valid = false
                    continue
                }
                result.overrides[peerId, default: [:]][flag] = enabled ? .suppress : .allow
            }
        }
        return result
    }

    private func cache(_ configuration: Configuration, for accountPeerId: Int64) {
        configurations[accountPeerId] = configuration.includingLegacyStories
        touch(accountPeerId)
        trimCache()
    }

    private func trimCache() {
        // Live contexts are authoritative, never LRU victims. Only inactive
        // snapshots consume the bounded spare cache; lifetime release reclaims
        // excess entries without hot-path reads or a guessed account maximum.
        while recency.count > max(cacheLimit, registrations.count) {
            guard let index = recency.firstIndex(where: { registrations[$0] == nil }) else { break }
            configurations.removeValue(forKey: recency.remove(at: index))
        }
    }

    // The phone-entry button on a new login selects the full privacy preset.
    // Commit the master last, after verifying every child on disk. A number
    // change on an active account keeps its original, narrower semantics.
    private static let loginFlags = JerkgramGhostFlag.allCases.filter { $0 != .scheduledSend }
    private static let numberChangeFlags: [JerkgramGhostFlag] = [.readMessages, .typingActions, .presence]

    /// A signed-in owner changes the current profile, never a pending login or another account.
    public func toggleForNumberChange(accountPeerId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard accountPeerId != 0, registrations[accountPeerId] != nil else { return }
        let stored = readStored(accountPeerId)
        guard stored.valid else {
            cache(stored, for: accountPeerId)
            return
        }
        if !stored.masterEnabled && stored.flags.isEmpty && stored.overrides.isEmpty {
            for flag in Self.numberChangeFlags {
                defaults.set(true, forKey: key(accountPeerId, flag.rawValue))
            }
            let actual = readStored(accountPeerId)
            guard actual.valid, Self.numberChangeFlags.allSatisfy({ actual.flags[$0] == true }) else {
                // No child values existed on entry. A failed initialization
                // must not make a subsequent retry look like a saved preset.
                for flag in Self.numberChangeFlags where actual.flags[flag] == true {
                    defaults.removeObject(forKey: key(accountPeerId, flag.rawValue))
                }
                cache(readStored(accountPeerId), for: accountPeerId)
                return
            }
        }
        defaults.set(!stored.masterEnabled, forKey: key(accountPeerId, "jerkgram.GhostMode.Enabled"))
        cache(readStored(accountPeerId), for: accountPeerId)
    }

    private func applyLoginSelection(_ login: Login, to accountPeerId: Int64, stored: Configuration) -> Configuration {
        guard accountPeerId != 0, pendingSelection(login) == true else { return stored }
        // Once the account is known, bind retries to the actual peer before
        // committing any flag. A pre-existing subset of ON flags is not
        // evidence of an interrupted login.
        let applying = "applying1/\(login.identifier)/\(accountPeerId)"
        let pending = defaults.string(forKey: Self.pendingKey)
        let resuming = pending == applying
        guard resuming || pending == login.identifier else { return stored }
        let master = key(accountPeerId, "jerkgram.GhostMode.Enabled")
        let flags = Self.loginFlags
        guard stored.valid, defaults.object(forKey: master) == nil,
              defaults.object(forKey: key(accountPeerId, JerkgramGhostExceptionsSnapshot.key)) == nil,
              stored.flags.isEmpty || (resuming && stored.flags.allSatisfy({ flags.contains($0.key) && $0.value })) else {
            // A saved choice (including OFF), exception or unsupported value wins.
            defaults.removeObject(forKey: Self.pendingKey)
            return stored
        }
        if !resuming {
            defaults.set(applying, forKey: Self.pendingKey)
            guard defaults.string(forKey: Self.pendingKey) == applying else { return stored }
        }
        for flag in flags where stored.flags[flag] == nil {
            defaults.set(true, forKey: key(accountPeerId, flag.rawValue))
        }
        guard flags.allSatisfy({ flag in
            defaults.object(forKey: key(accountPeerId, flag.rawValue)).flatMap(boolean) == true
        }) else { return readStored(accountPeerId) }
        defaults.set(true, forKey: master)
        let actual = readStored(accountPeerId)
        if actual.valid && actual.masterEnabled && flags.allSatisfy({ actual.flags[$0] == true }) {
            defaults.removeObject(forKey: Self.pendingKey)
        }
        return actual
    }

    public func retain(accountPeerId: Int64, login: Login? = nil) -> Registration {
        lock.lock()
        registrations[accountPeerId, default: 0] += 1
        var configuration = readStored(accountPeerId)
        if let login, login.testingEnvironment == (accountPeerId < 0) {
            configuration = applyLoginSelection(login, to: accountPeerId, stored: configuration)
        }
        cache(configuration, for: accountPeerId)
        lock.unlock()
        return Registration(release: { [weak self] in self?.release(accountPeerId: accountPeerId) })
    }

    private func release(accountPeerId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        if let count = registrations[accountPeerId], count > 1 { registrations[accountPeerId] = count - 1 }
        else { registrations.removeValue(forKey: accountPeerId) }
        trimCache()
    }

    private func touch(_ accountPeerId: Int64) {
        recency.removeAll(where: { $0 == accountPeerId })
        recency.append(accountPeerId)
    }

    public func reload(accountPeerId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        cache(readStored(accountPeerId), for: accountPeerId)
    }

    public func shouldSuppress(accountPeerId: Int64, peerId: Int64? = nil, flag: JerkgramGhostFlag) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let config = configurations[accountPeerId] else { return false }
        guard registrations[accountPeerId] != nil, config.valid, config.masterEnabled else { return false }
        if flag.supportsPeerOverride, let peerId = peerId,
           let override = config.overrides[peerId]?[flag] {
            switch override {
            case .suppress: return true
            case .allow: return false
            case .inherit: break
            }
        }
        return config.flags[flag] ?? false
    }

    /// Readiness is not the configured master toggle. Invalid/unregistered
    /// state preserves the existing normal Telegram behavior and must never
    /// be advertised by UI as an effective privacy guarantee.
    public func isReady(accountPeerId: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return registrations[accountPeerId] != nil && configurations[accountPeerId]?.valid == true
    }

    /// One clock sample per batch. The release enqueues for +12 whole seconds.
    public func delayedSendTime(accountPeerId: Int64, explicit: Int32?, now: @autoclosure () -> TimeInterval = Date().timeIntervalSince1970) -> Int32? {
        guard explicit == nil, self.shouldSuppress(accountPeerId: accountPeerId, flag: .scheduledSend) else { return explicit }
        let seconds = now().rounded(.down)
        guard seconds >= 0, seconds < Double(Int32.max - 12) else { return nil }
        return Int32(seconds) + 12
    }

    public func masterEnabled(accountPeerId: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return configurations[accountPeerId]?.masterEnabled ?? false
    }

    public func configuredValue(accountPeerId: Int64, flag: JerkgramGhostFlag) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return configurations[accountPeerId]?.flags[flag] ?? false
    }

    public func peerOverrides(accountPeerId: Int64) -> [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]] {
        lock.lock()
        defer { lock.unlock() }
        return configurations[accountPeerId]?.overrides ?? [:]
    }

    /// One serialized account batch. Missing fields retain their stored values.
    /// .inherit removes that flag; seven inherits remove the entire peer entry.
    /// Presence/scheduledSend peer entries are ignored and never persisted.
    public func update(
        accountPeerId: Int64,
        masterEnabled: Bool? = nil,
        flags: [JerkgramGhostFlag: Bool] = [:],
        peerOverrides: [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]] = [:]
    ) {
        lock.lock()
        defer { lock.unlock() }
        let original = readStored(accountPeerId)
        guard original.valid else {
            cache(original, for: accountPeerId)
            return
        }
        let changingReceipts = flags[.readMessages] != nil || flags[.anonymousStories] != nil ||
            peerOverrides.values.contains { $0[.readMessages] != nil || $0[.anonymousStories] != nil }
        var originalOverrides = original.overrides
        if original.flags[.anonymousStories] == nil && changingReceipts {
            // Freeze the old effective choices before changing either axis.
            // Copy peers first. The global Boolean (including explicit OFF)
            // finishes the split and makes later .inherit unambiguous. On a
            // failed write neither old choice may be changed by this update.
            let prior = original.includingLegacyStories
            if prior.overrides != original.overrides {
                writeOverrides(prior.overrides, accountPeerId: accountPeerId)
                let stored = readStored(accountPeerId)
                guard stored.valid, stored.overrides == prior.overrides else {
                    cache(stored, for: accountPeerId)
                    return
                }
            }
            let value = prior.flags[.anonymousStories] ?? false
            let storyKey = key(accountPeerId, JerkgramGhostFlag.anonymousStories.rawValue)
            defaults.set(value, forKey: storyKey)
            guard defaults.object(forKey: storyKey).flatMap(boolean) == value else {
                cache(readStored(accountPeerId), for: accountPeerId)
                return
            }
            originalOverrides = prior.overrides
        }
        if let enabled = masterEnabled {
            defaults.set(enabled, forKey: key(accountPeerId, "jerkgram.GhostMode.Enabled"))
        }
        for (flag, enabled) in flags {
            defaults.set(enabled, forKey: key(accountPeerId, flag.rawValue))
        }
        if !peerOverrides.isEmpty {
            var overrides = originalOverrides
            for (peerId, values) in peerOverrides {
                for (flag, value) in values where flag.supportsPeerOverride {
                    switch value {
                    case .inherit: overrides[peerId]?.removeValue(forKey: flag)
                    case .suppress, .allow: overrides[peerId, default: [:]][flag] = value
                    }
                }
                if overrides[peerId]?.isEmpty == true { overrides.removeValue(forKey: peerId) }
            }
            writeOverrides(overrides, accountPeerId: accountPeerId)
        }
        cache(readStored(accountPeerId), for: accountPeerId)
    }

    @discardableResult
    public func removePeerOverride(accountPeerId: Int64, peerId: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let original = readStored(accountPeerId)
        guard original.valid else {
            cache(original, for: accountPeerId)
            return false
        }
        var overrides = original.overrides
        overrides.removeValue(forKey: peerId)
        writeOverrides(overrides, accountPeerId: accountPeerId)
        let actual = readStored(accountPeerId)
        cache(actual, for: accountPeerId)
        return actual.valid && actual.overrides == overrides
    }

    private func writeOverrides(
        _ overrides: [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]], accountPeerId: Int64
    ) {
        var stored: [String: [String: Bool]] = [:]
        for (peerId, values) in overrides {
            for (flag, value) in values where flag.supportsPeerOverride {
                switch value {
                case .inherit: break
                case .suppress: stored[String(peerId), default: [:]][flag.rawValue] = true
                case .allow: stored[String(peerId), default: [:]][flag.rawValue] = false
                }
            }
        }
        defaults.set(stored, forKey: key(accountPeerId, JerkgramGhostExceptionsSnapshot.key))
    }
}
