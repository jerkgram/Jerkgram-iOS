import Foundation

public enum JerkgramGhostFlag: String, CaseIterable {
    case readMessages = "jerkgram.GhostMode.ReadMessages"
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

    private struct Configuration {
        var masterEnabled = true
        var flags: [JerkgramGhostFlag: Bool] = [:]
        var overrides: [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]] = [:]
        var valid = true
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
        guard let object = defaults.object(forKey: key(accountPeerId, "jerkgram.GhostMode.Exceptions")) else {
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
        configurations[accountPeerId] = configuration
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

    public func retain(accountPeerId: Int64) -> Registration {
        lock.lock()
        registrations[accountPeerId, default: 0] += 1
        cache(readStored(accountPeerId), for: accountPeerId)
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
        touch(accountPeerId)
        guard config.valid, config.masterEnabled else { return false }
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
        if let enabled = masterEnabled {
            defaults.set(enabled, forKey: key(accountPeerId, "jerkgram.GhostMode.Enabled"))
        }
        for (flag, enabled) in flags {
            defaults.set(enabled, forKey: key(accountPeerId, flag.rawValue))
        }
        if !peerOverrides.isEmpty {
            var overrides = readStored(accountPeerId).overrides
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

    public func removePeerOverride(accountPeerId: Int64, peerId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        var overrides = readStored(accountPeerId).overrides
        overrides.removeValue(forKey: peerId)
        writeOverrides(overrides, accountPeerId: accountPeerId)
        cache(readStored(accountPeerId), for: accountPeerId)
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
        defaults.set(stored, forKey: key(accountPeerId, "jerkgram.GhostMode.Exceptions"))
    }
}
