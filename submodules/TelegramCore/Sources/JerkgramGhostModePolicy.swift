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
    public static let profileReloaded = Notification.Name("JerkgramGhostModePolicy.profileReloaded")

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
        edits.lock()
        defer { edits.unlock() }
        if !login.testingEnvironment && JerkgramSettingsProfile.activePrefix(defaults: defaults) != nil { return nil }
        return pendingSelection(login)
    }

    public func selectBeforeLogin(_ login: Login, enabled: Bool) {
        guard beginEdit() else { return }
        defer { endEdit() }
        if enabled && !login.testingEnvironment && JerkgramSettingsProfile.activePrefix(defaults: defaults) != nil { return }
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
        var legacyPeers = false

        // The global story flag and the personal exception map can come
        // from different generations. Project their legacy choices independently.
        var includingLegacyStories: Configuration {
            guard valid else { return self }
            var value = self
            if flags[.anonymousStories] == nil { value.flags[.anonymousStories] = flags[.readMessages] }
            guard legacyPeers else { return value }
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
    // Never hold the hot-path lock across defaults access, parsing or
    // notification delivery. Synchronous defaults observers can reenter.
    private let edits = NSRecursiveLock()
    private var editing = false
    private var pendingReload = false
    private var observation: JerkgramSettingsProfile.Observation?
    private let lock = NSLock()
    private var configurations: [Int64: Configuration] = [:]
    private var recency: [Int64] = []
    private var registrations: [Int64: Int] = [:]

    public init(defaults: UserDefaults = .standard, cacheLimit: Int = 8) {
        self.defaults = defaults
        self.cacheLimit = min(16, max(4, cacheLimit))
        self.observation = JerkgramSettingsProfile.observe(.ghost, defaults: defaults) { [weak self] in
            self?.reloadProfile()
        }
    }

    private func beginEdit() -> Bool {
        edits.lock()
        guard !editing else {
            edits.unlock()
            return false
        }
        editing = true
        return true
    }

    private func endEdit(publish: Bool = false) {
        let reload = pendingReload
        pendingReload = false
        editing = false
        edits.unlock()
        if reload { reloadProfile() }
        if publish { JerkgramSettingsProfile.didChange(defaults: defaults, group: .ghost) }
    }

    private struct Scope {
        let account: Int64
        let personal: String
        let settings: String

        init(_ account: Int64, defaults: UserDefaults) {
            self.account = account
            self.personal = "jerkgram.account.\(account).setting."
            self.settings = JerkgramSettingsProfile.prefix(accountId: account, defaults: defaults)
        }

        var shared: Bool { settings != personal }
        var exceptions: String { personal + JerkgramGhostExceptionsSnapshot.key }
        var master: String { settings + "jerkgram.GhostMode.Enabled" }
        func current(_ defaults: UserDefaults) -> Bool {
            settings == JerkgramSettingsProfile.prefix(accountId: account, defaults: defaults)
        }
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

    private func controls(_ prefix: String) -> Configuration {
        var result = Configuration()
        if let value = defaults.object(forKey: prefix + "jerkgram.GhostMode.Enabled") {
            if let enabled = boolean(value) { result.masterEnabled = enabled }
            else { result.masterEnabled = false; result.valid = false }
        }
        for flag in JerkgramGhostFlag.allCases {
            if let value = defaults.object(forKey: prefix + flag.rawValue) {
                if let enabled = boolean(value) { result.flags[flag] = enabled }
                else { result.valid = false }
            }
        }
        return result
    }

    private func readStored(_ scope: Scope, personal: Bool = false, reuseSharedPeers: Bool = false) -> Configuration {
        var result = controls(personal ? scope.personal : scope.settings)
        // A shared control edit never mutates a personal peer map. Only reuse
        // a validated projection. Explicit reload, activation and exception
        // edits still read the stored map, including its legacy story format.
        if reuseSharedPeers && scope.shared && !personal {
            lock.lock()
            let cached = configurations[scope.account]
            lock.unlock()
            if let cached, cached.valid {
                result.overrides = cached.overrides
                return result
            }
        }
        guard let object = defaults.object(forKey: scope.exceptions) else {
            return result
        }
        result.legacyPeers = scope.shared && !personal
            ? defaults.object(forKey: scope.personal + JerkgramGhostFlag.anonymousStories.rawValue) == nil
            : result.flags[.anonymousStories] == nil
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

    private func cache(_ configuration: Configuration, for accountPeerId: Int64, register: Bool = false, shareControls: Bool = false) {
        let projected = configuration.includingLegacyStories
        lock.lock()
        defer { lock.unlock() }
        if register { registrations[accountPeerId, default: 0] += 1 }
        configurations[accountPeerId] = projected
        if shareControls {
            // A background editor publishes on main asynchronously. Keep
            // sibling registrations consistent even before that delivery.
            for id in recency where id > 0 && id != accountPeerId && configurations[id]?.valid == true {
                configurations[id]?.masterEnabled = projected.masterEnabled
                configurations[id]?.flags = projected.flags
            }
        }
        touch(accountPeerId)
        trimCache()
    }

    private func reloadProfile() {
        edits.lock()
        if editing {
            pendingReload = true
            edits.unlock()
            return
        }
        lock.lock()
        let previous = configurations
        lock.unlock()
        // Neither a shared flag edit nor a profile switch changes a personal
        // peer map. On OFF only the controls return to the personal source.
        let common = JerkgramSettingsProfile.activePrefix(defaults: defaults).map {
            controls($0 + "setting.").includingLegacyStories
        }
        var updated: [Int64: Configuration] = [:]
        for (account, cached) in previous where account > 0 {
            if cached.valid {
                var next = common ?? controls(Scope(account, defaults: defaults).personal).includingLegacyStories
                next.overrides = cached.overrides
                updated[account] = next
            } else {
                updated[account] = readStored(Scope(account, defaults: defaults)).includingLegacyStories
            }
        }
        lock.lock()
        for (account, value) in updated where configurations[account] != nil { configurations[account] = value }
        lock.unlock()
        edits.unlock()
        NotificationCenter.default.post(name: Self.profileReloaded, object: self)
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

    /// An explicit number-change action edits the active profile, never a pending login.
    public func toggleForNumberChange(accountPeerId: Int64) {
        guard accountPeerId != 0, beginEdit() else { return }
        lock.lock()
        let registered = registrations[accountPeerId] != nil
        lock.unlock()
        guard registered else {
            endEdit()
            return
        }
        let scope = Scope(accountPeerId, defaults: defaults)
        let stored = readStored(scope, reuseSharedPeers: true)
        defer { finish(scope, original: stored, reuseSharedPeers: true) }
        guard stored.valid else { return }
        if !stored.masterEnabled && stored.flags.isEmpty && (scope.shared || stored.overrides.isEmpty) {
            for flag in Self.numberChangeFlags {
                guard scope.current(defaults) else { return }
                defaults.set(true, forKey: scope.settings + flag.rawValue)
            }
            let actual = readStored(scope, reuseSharedPeers: true)
            guard actual.valid, Self.numberChangeFlags.allSatisfy({ actual.flags[$0] == true }) else {
                // No child values existed on entry. A failed initialization
                // must not make a subsequent retry look like a saved preset.
                for flag in Self.numberChangeFlags where actual.flags[flag] == true {
                    guard scope.current(defaults) else { return }
                    defaults.removeObject(forKey: scope.settings + flag.rawValue)
                }
                return
            }
        }
        guard scope.current(defaults) else { return }
        defaults.set(!stored.masterEnabled, forKey: scope.master)
    }

    private func applyLoginSelection(_ login: Login, to scope: Scope, stored: Configuration) -> Configuration {
        guard scope.account != 0, pendingSelection(login) == true else { return stored }
        // Once the account is known, bind retries to the actual peer before
        // committing any flag. A pre-existing subset of ON flags is not
        // evidence of an interrupted login.
        let applying = "applying1/\(login.identifier)/\(scope.account)"
        let pending = defaults.string(forKey: Self.pendingKey)
        let resuming = pending == applying
        guard resuming || pending == login.identifier else { return stored }
        // A staged login is not permission to change every account's master
        // or to change the personal preset restored when sharing ends.
        if scope.shared {
            defaults.removeObject(forKey: Self.pendingKey)
            return stored
        }
        let master = scope.master
        let flags = Self.loginFlags
        guard stored.valid, defaults.object(forKey: master) == nil,
              defaults.object(forKey: scope.exceptions) == nil,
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
            guard scope.current(defaults) else { return stored }
            defaults.set(true, forKey: scope.settings + flag.rawValue)
        }
        guard scope.current(defaults), flags.allSatisfy({ flag in
            defaults.object(forKey: scope.settings + flag.rawValue).flatMap(boolean) == true
        }) else { return readStored(scope) }
        defaults.set(true, forKey: master)
        let actual = readStored(scope)
        if actual.valid && actual.masterEnabled && flags.allSatisfy({ actual.flags[$0] == true }) {
            defaults.removeObject(forKey: Self.pendingKey)
        }
        return actual
    }

    public func retain(accountPeerId: Int64, login: Login? = nil) -> Registration {
        edits.lock()
        let outermost = !editing
        editing = true
        let scope = Scope(accountPeerId, defaults: defaults)
        var configuration = readStored(scope)
        if outermost, let login, login.testingEnvironment == (accountPeerId < 0) {
            configuration = applyLoginSelection(login, to: scope, stored: configuration)
        }
        if !scope.current(defaults) { configuration = readStored(Scope(accountPeerId, defaults: defaults)) }
        cache(configuration, for: accountPeerId, register: true)
        if outermost { endEdit() } else { edits.unlock() }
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
        edits.lock()
        defer { edits.unlock() }
        cache(readStored(Scope(accountPeerId, defaults: defaults)), for: accountPeerId)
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

    private func finish(_ scope: Scope, original: Configuration, reuseSharedPeers: Bool = false) {
        let current = Scope(scope.account, defaults: defaults)
        let actual = readStored(current, reuseSharedPeers: reuseSharedPeers && scope.shared)
        let changed = scope.shared && scope.settings == current.settings &&
            (original.masterEnabled != actual.masterEnabled || original.flags != actual.flags)
        cache(actual, for: scope.account, shareControls: changed && actual.valid)
        endEdit(publish: changed)
    }

    /// Only an explicit personal exception edit can split the owner's legacy
    /// peer map in shared mode. The frozen personal value comes from that
    /// owner's read setting. A shared control edit freezes only shared flags.
    private func splitStories(_ stored: Configuration, in scope: Scope, personal: Bool) -> Bool {
        guard stored.valid, scope.current(defaults) else { return false }
        guard stored.flags[.anonymousStories] == nil else { return true }
        if personal {
            let prior = stored.includingLegacyStories
            if prior.overrides != stored.overrides {
                writeOverrides(prior.overrides, in: scope)
                let actual = readStored(scope, personal: true)
                guard actual.valid, actual.overrides == prior.overrides else { return false }
            }
        }
        let value = stored.flags[.readMessages] ?? false
        let key = (personal ? scope.personal : scope.settings) + JerkgramGhostFlag.anonymousStories.rawValue
        guard scope.current(defaults), defaults.object(forKey: key) == nil else { return false }
        defaults.set(value, forKey: key)
        return defaults.object(forKey: key).flatMap(boolean) == value
    }

    /// One serialized account batch. Missing fields retain their stored values.
    /// .inherit removes that flag; an empty peer entry is removed.
    /// Presence/scheduledSend peer entries are ignored and never persisted.
    public func update(
        accountPeerId: Int64,
        masterEnabled: Bool? = nil,
        flags: [JerkgramGhostFlag: Bool] = [:],
        peerOverrides: [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]] = [:]
    ) {
        guard beginEdit() else { return }
        let scope = Scope(accountPeerId, defaults: defaults)
        let original = readStored(scope, reuseSharedPeers: peerOverrides.isEmpty)
        defer { finish(scope, original: original, reuseSharedPeers: peerOverrides.isEmpty) }
        guard original.valid else { return }
        let changingGlobal = flags[.readMessages] != nil || flags[.anonymousStories] != nil
        let changingPeers = peerOverrides.values.contains { $0[.readMessages] != nil || $0[.anonymousStories] != nil }
        let splitPersonal = changingPeers || (changingGlobal && !scope.shared)
        let initial = splitPersonal ? original.includingLegacyStories.overrides : original.overrides
        var overrides = initial
        for (peerId, values) in peerOverrides {
            for (flag, value) in values where flag.supportsPeerOverride {
                switch value {
                case .inherit: overrides[peerId]?.removeValue(forKey: flag)
                case .suppress, .allow: overrides[peerId, default: [:]][flag] = value
                }
            }
            if overrides[peerId]?.isEmpty == true { overrides.removeValue(forKey: peerId) }
        }
        let edited = !peerOverrides.isEmpty && overrides != initial
        if splitPersonal && (!scope.shared || edited) {
            let stored = scope.shared ? readStored(scope, personal: true) : original
            guard splitStories(stored, in: scope, personal: true) else { return }
        }
        if scope.shared && changingGlobal {
            guard splitStories(original, in: scope, personal: false) else { return }
        }
        if let enabled = masterEnabled {
            guard scope.current(defaults) else { return }
            defaults.set(enabled, forKey: scope.master)
        }
        for (flag, enabled) in flags {
            guard scope.current(defaults) else { return }
            defaults.set(enabled, forKey: scope.settings + flag.rawValue)
        }
        if edited && scope.current(defaults) { writeOverrides(overrides, in: scope) }
    }

    @discardableResult
    public func removePeerOverride(accountPeerId: Int64, peerId: Int64) -> Bool {
        guard beginEdit() else { return false }
        let scope = Scope(accountPeerId, defaults: defaults)
        let original = readStored(scope)
        defer { finish(scope, original: original) }
        guard original.valid, scope.current(defaults) else { return false }
        var overrides = original.overrides
        overrides.removeValue(forKey: peerId)
        writeOverrides(overrides, in: scope)
        let actual = readStored(scope)
        return scope.current(defaults) && actual.valid && actual.overrides == overrides
    }

    private func writeOverrides(
        _ overrides: [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]], in scope: Scope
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
        if scope.current(defaults) { defaults.set(stored, forKey: scope.exceptions) }
    }
}
