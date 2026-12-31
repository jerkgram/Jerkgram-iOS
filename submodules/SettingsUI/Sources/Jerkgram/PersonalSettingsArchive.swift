import Foundation
import CoreFoundation
import CryptoKit
import TelegramCore
import AccountContext
import LegacyMediaPickerUI
import ZipArchive

/// Portable subset of Build 203 v2, scoped to a single production account.
/// Only explicit choices are portable. Missing fields are never reset instructions.
struct PersonalSettingsArchive: Codable, Equatable {
    let accountPeerId: Int64
    let toggles: [String: Bool]
    let stringValues: [String: String]
    let integerValues: [String: Int64]

    // 203 stores the two local Premium choices in a separate dictionary.
    // Bring them into the explicitly selected account only. Never change
    // app-wide defaults while restoring a single account.
    private static let legacySharedKeys: Set<String> = [JerkgramOption.localPremium.rawValue, JerkgramOption.icons.rawValue]
    private(set) var hasLegacySharedChoices = false
    private(set) var globalToggles: [String: Bool]? = nil
    var localChatFolders: PersonalFolderTransfer?
    var localSavedTags: PersonalSavedTags?
    // Build203 embeds JSON bytes as base64. This is Postbox state, separate
    // from the manifest preference count and from the defaults recovery list.
    var winterV1: Data? = nil
    var tabOptions: [String]? = nil
    fileprivate static let tabKey = "jerkgram.tabs.v1"
    var localAppearance: Data?
    var appearance: JerkgramLocalAppearanceBackup? {
        guard let localAppearance else { return nil }
        return try? JerkgramLocalAppearanceBackup.decode(localAppearance, accountPeerId: self.accountPeerId, testing: false)
    }
    var hasOrganization: Bool {
        self.localChatFolders != nil || self.localSavedTags != nil || self.localAppearance != nil
    }
    var ghostExceptions: JerkgramGhostExceptionsSnapshot?
    private(set) var ghostSettingsVersion: Int? = 1
    // Build203 serializes this in a separate account payload, never inside settings.json.
    private(set) var retention: JerkgramRetentionConfiguration? = nil
    private(set) var unreadableSettings = false

    // Confirmation-only count. Never serialize skipped keys or their values.
    private(set) var omittedPreferences = 0
    private enum CodingKeys: String, CodingKey {
        case accountPeerId, winterV1, tabOptions, toggles, stringValues, integerValues, globalToggles, localChatFolders, localSavedTags, localAppearance, ghostExceptions, ghostSettingsVersion
    }

    private static let switches = Set([
        // The 203 runtime explicitly disables the feature, but retains this
        // choice across exports. Do not change the native tabs or their order.
        "jerkgram.UnlockDefaultChatFolder",
        "jerkgram.Glass.Enabled", "jerkgram.Settings.Translucency",
        "jerkgram.ProfileBlur.Avatar", "jerkgram.ProfileBlur.Animated",
        "jerkgram.ProfileBlur.Tint", "jerkgram.ProfileBlur.Reduced",
        "jerkgram.Appearance.ShowRamUnderClock", "jerkgram.Appearance.MessageSeconds",
        "jerkgram.Appearance.HideOwnPhone",
        "jerkgram.Messages.HideBlockedMessages", "jerkgram.Messages.HideBlockedReactions",
        "jerkgram.GhostMode.Enabled", JerkgramLocalStarsBalance.enabledKey, JerkgramLocalGramBalance.enabledKey
    ]).union(JerkgramOption.allCases.map(\.rawValue)).union(JerkgramGhostFlag.allCases.map(\.rawValue))
    // An interrupted import from an older build must still verify the
    // original receipt. New backups and imports use only active switches.
    private static let receiptSwitches = switches.union(["jerkgram.RoundVideo.HighQuality"])
    private static let style = "jerkgram.Messages.SendTextStyle"
    private static let boost = "jerkgram.DownloadBoost.Mode"
    // These are scoped compatibility fields from a 203 archive. Preserve
    // them verbatim on transfer. Only the separately confirmed retention
    // configuration can authorize cleanup, never a legacy integer.
    private static let starsBase = "jerkgram.Stars.LocalBalance.BaseAmount"
    private static let integers: Set<String> = [
        "jerkgram.Messages.DeletedMediaCacheLimit", "jerkgram.Messages.DeletedMediaRetentionDays"
    ]
    private static let texts: Set<String> = [style, boost, starsBase, JerkgramLocalStarsBalance.amountKey, JerkgramLocalGramBalance.amountKey]

    private static func valid(_ text: String, key: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 64 else { return false }
        switch key {
        case style: return JerkgramSendStyle(rawValue: text) != nil
        case boost: return JerkgramDownloadBoostMode(rawValue: text) != nil
        case starsBase, JerkgramLocalStarsBalance.amountKey: return JerkgramLocalStarsBalance.savedAmount(text) != nil
        case JerkgramLocalGramBalance.amountKey: return JerkgramLocalGramBalance.savedAmount(text) != nil
        default: return false
        }
    }

    // Build203 keeps nested exceptions outside the manifest's scalar count.
    private var scalarCount: Int { self.toggles.count + self.stringValues.count + self.integerValues.count }
    var settingsCount: Int { self.scalarCount + (self.winterV1 == nil ? 0 : 1) + (self.tabOptions == nil ? 0 : 1) + (self.ghostExceptions == nil ? 0 : 1) + (self.retention == nil ? 0 : 1) }
    var count: Int { self.settingsCount + (self.localChatFolders?.count ?? 0) + (self.localSavedTags?.count ?? 0) + (self.localAppearance == nil ? 0 : 1) }

    static func path(_ id: Int64) -> String { "accounts/\(id)/settings.json" }

    static func retentionPath(_ id: Int64) -> String { "accounts/\(id)/retention.json" }

    private static func storageKey(_ key: String, account: Int64) -> String {
        if key == JerkgramRetentionPreferences.importKey { return JerkgramRetentionPreferences.storageKey(account) }
        return "jerkgram.account.\(account).setting." + key
    }

    private static func scalars(_ id: Int64, defaults: UserDefaults) -> Self {
        let prefix = "jerkgram.account.\(id).setting."
        var unreadable = false
        var switches: [String: Bool] = [:]
        for key in Self.switches where key != JerkgramLocalGramBalance.enabledKey && key != JerkgramLocalStarsBalance.enabledKey {
            switch StoredValue.read(defaults, key: prefix + key) {
            case let .flag(value): switches[key] = value
            case .absent: break
            default: unreadable = true
            }
        }
        var values: [String: String] = [:]
        for key in Self.texts where key != JerkgramLocalGramBalance.amountKey && key != JerkgramLocalStarsBalance.amountKey {
            guard let stored = defaults.object(forKey: prefix + key) else { continue }
            guard let value = stored as? String, Self.valid(value, key: key) else {
                unreadable = true
                continue
            }
            values[key] = value
        }
        // Never seed a profile or export a mixture of two editor revisions.
        func balance(_ pair: (enabled: Bool?, amount: String?)?, _ enabledKey: String, _ amountKey: String) {
            guard let pair, pair.amount.map({ Self.valid($0, key: amountKey) }) ?? true else {
                unreadable = true
                return
            }
            switches[enabledKey] = pair.enabled
            values[amountKey] = pair.amount
        }
        balance(JerkgramLocalGramBalance.personalValues(accountPeerId: id, defaults: defaults),
                JerkgramLocalGramBalance.enabledKey, JerkgramLocalGramBalance.amountKey)
        balance(JerkgramLocalStarsBalance.personalValues(accountPeerId: id, defaults: defaults),
                JerkgramLocalStarsBalance.enabledKey, JerkgramLocalStarsBalance.amountKey)
        var integers: [String: Int64] = [:]
        for key in Self.integers {
            switch StoredValue.read(defaults, key: prefix + key) {
            case let .integer(value): integers[key] = value
            case .absent: break
            default: unreadable = true
            }
        }
        var snapshot = Self(accountPeerId: id, toggles: switches, stringValues: values, integerValues: integers)
        snapshot.unreadableSettings = unreadable
        return snapshot
    }

    // The portable scalar allow-list is also the boundary for a new shared
    // profile. Do not copy a defaults domain, imported receipts or exceptions.
    static func sharedSeed(accountId: Int64, record: Int64, winter: String, defaults: UserDefaults = .standard,
                           reusing preferences: JerkgramRetentionPreferences? = nil,
                           appearance: JerkgramSettingsProfile.Appearance = .init(emoji: false, colors: false)) -> [String: Any]? {
        guard accountId > 0 else { return nil }
        let personal = self.scalars(accountId, defaults: defaults)
        let tabs = defaults.object(forKey: JerkgramTabs.key(record)) ?? [String]()
        guard !personal.unreadableSettings, let keys = tabs as? [String], let options = JerkgramTabs(portable: keys),
              let retention = JerkgramRetentionPreferences.sharedSeed(accountId: accountId, defaults: defaults, reusing: preferences) else { return nil }
        var result: [String: Any] = ["retention": retention, "tabs": options.keys.sorted(), "winter.owner": winter]
        result[JerkgramSettingsProfile.Appearance.key] = appearance.stored
        for (key, value) in personal.toggles where JerkgramOption(rawValue: key)?.usesSharedSettings != false {
            result["setting." + key] = value
        }
        for (key, value) in personal.stringValues { result["setting." + key] = value }
        let forward = "jerkgram.Messages.ForwardWithoutAuthor"
        switch StoredValue.read(defaults, key: storageKey(forward, account: accountId)) {
        case let .flag(value): result["setting." + forward] = value
        case .absent: break
        default: return nil
        }
        return result
    }

    static func capture(_ id: Int64, record: Int64? = nil, defaults: UserDefaults = .standard) -> Self {
        var snapshot = self.scalars(id, defaults: defaults)
        let prefix = "jerkgram.account.\(id).setting."
        if let stored = defaults.object(forKey: prefix + JerkgramGhostExceptionsSnapshot.key) {
            snapshot.ghostExceptions = JerkgramGhostExceptionsSnapshot(stored: stored)
            if snapshot.ghostExceptions == nil { snapshot.unreadableSettings = true }
        }
        if let stored = defaults.object(forKey: JerkgramRetentionPreferences.storageKey(id)) {
            snapshot.retention = (stored as? Data).flatMap { JerkgramRetentionPreferences.archived($0, account: id) }
            if snapshot.retention == nil { snapshot.unreadableSettings = true }
        }
        if let record {
            snapshot.winterV1 = WinterSettings.persistence.sync { WinterSettings.captured(record: record, defaults: defaults) }
            let key = JerkgramTabs.key(record)
            let raw = defaults.object(forKey: key) ?? [String]()
            if let options = raw as? [String], let tabs = JerkgramTabs(portable: options) {
                snapshot.tabOptions = tabs.keys.sorted()
            } else {
                snapshot.unreadableSettings = true
            }
            if snapshot.winterV1 == nil { snapshot.unreadableSettings = true }
        }
        return snapshot
    }

    static func admitted(_ data: Data, account: Int64, recordCount: Int? = nil,
                         retention: (data: Data, records: Int)? = nil) -> Self? {
        guard let decoded = try? JSONDecoder().decode(Self.self, from: data), decoded.accountPeerId == account else { return nil }
        if let version = decoded.ghostSettingsVersion {
            guard version == 1 else { return nil }
        }
        if let exceptions = decoded.ghostExceptions {
            guard decoded.ghostSettingsVersion == 1, exceptions.valid,
                  let wire = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let nested = wire["ghostExceptions"] as? [String: Any],
                  Set(nested.keys) == ["version", "peers"] else { return nil }
        } else if decoded.toggles["jerkgram.GhostMode.Enabled"] != nil && decoded.ghostSettingsVersion == nil {
            // A legacy archive without the discriminator cannot authorize a change to the master.
            return nil
        }
        let wireCount = decoded.scalarCount + (decoded.globalToggles?.count ?? 0)
        if let recordCount {
            // Build 203 counts all preference keys before allowlisting, but
            // never includes the nested folder/tag counts in this descriptor.
            guard recordCount == wireCount else { return nil }
        }
        var values: [String: String] = [:]
        for (key, value) in decoded.stringValues where Self.texts.contains(key) {
            guard Self.valid(value, key: key) else { return nil }
            values[key] = value
        }
        if let tags = decoded.localSavedTags, tags.owner != account { return nil }
        var switches = decoded.toggles.filter { Self.switches.contains($0.key) }
        var importedShared = false
        for (key, value) in decoded.globalToggles ?? [:] where Self.legacySharedKeys.contains(key) {
            guard switches[key] == nil else { return nil }
            switches[key] = value
            importedShared = true
        }
        var result = Self(accountPeerId: account, toggles: switches, stringValues: values,
            integerValues: decoded.integerValues.filter { Self.integers.contains($0.key) },
            localChatFolders: decoded.localChatFolders, localSavedTags: decoded.localSavedTags)
        result.hasLegacySharedChoices = importedShared
        if let retention {
            guard let policy = JerkgramRetentionPreferences.archived(retention.data, account: account),
                  policy.chatOverrides.count + 1 == retention.records else { return nil }
            result.retention = policy
        }
        if let bytes = decoded.localAppearance {
            guard decoded.appearance != nil else { return nil }
            result.localAppearance = bytes
        }
        if let data = decoded.winterV1 {
            guard (try? WinterSettings.decodePortable(data)) != nil else { return nil }
            result.winterV1 = data
        }
        if let options = decoded.tabOptions {
            guard JerkgramTabs(portable: options) != nil else { return nil }
            result.tabOptions = options
        }
        result.ghostExceptions = decoded.ghostExceptions
        result.omittedPreferences = wireCount - result.scalarCount
        return result.count == 0 ? nil : result
    }

    // Only compare keys that will be written. Swift String equality normalizes
    // Unicode, NSNumber can bridge 0/1 to Bool. Neither is exact enough here.
    fileprivate enum StoredValue: Equatable {
        case absent
        case flag(Bool)
        case integer(Int64)
        case text(Data)
        case exceptions(JerkgramGhostExceptionsSnapshot)
        case policy(Data)
        case winter(Data)
        case tabs([String])

        static func read(_ defaults: UserDefaults, key: String, record: Int64? = nil) -> Self? {
            if key == WinterSettings.key, let record {
                return WinterSettings.captured(record: record, defaults: defaults).map(Self.winter)
            }
            if let record, key == JerkgramTabs.key(record) {
                let raw = defaults.object(forKey: key) ?? [String]()
                guard let flags = raw as? [String], let options = JerkgramTabs(portable: flags) else { return nil }
                return .tabs(options.keys.sorted())
            }
            guard let value = defaults.object(forKey: key) else { return .absent }
            if key.hasPrefix("jerkgram.retention.account.") {
                guard let account = Int64(key.dropFirst("jerkgram.retention.account.".count)),
                      let bytes = value as? Data, JerkgramRetentionPreferences.archived(bytes, account: account) != nil else { return nil }
                return .policy(bytes)
            }
            if key.hasSuffix("." + JerkgramGhostExceptionsSnapshot.key) {
                return JerkgramGhostExceptionsSnapshot(stored: value).map(Self.exceptions)
            }
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .flag(number.boolValue)
            }
            if let number = value as? NSNumber, let exact = Int64(number.stringValue),
               number == NSNumber(value: exact) {
                return .integer(exact)
            }
            if let text = value as? String { return .text(Data(text.utf8)) }
            return nil
        }
    }

    struct ImportPreview {
        fileprivate let owner: Int64
        private(set) var record: Int64? = nil
        fileprivate let before: [String: StoredValue]
        fileprivate let target: [String: StoredValue]
        var keys: [String] { self.target.keys.sorted() }
        var replacesUnknownStyle: Bool {
            guard case let .text(bytes) = self.before[PersonalSettingsArchive.style] else { return false }
            return JerkgramSendStyle(rawValue: String(decoding: bytes, as: UTF8.self)) == nil
        }

        private func storageKey(_ key: String) -> String {
            if key == WinterSettings.key { return key }
            if key == PersonalSettingsArchive.tabKey, let record { return JerkgramTabs.key(record) }
            return PersonalSettingsArchive.storageKey(key, account: self.owner)
        }

        func current(defaults: UserDefaults = .standard) -> Bool {
            self.before.allSatisfy { StoredValue.read(defaults, key: self.storageKey($0.key), record: self.record) == $0.value }
        }

        // A single update to the existing defaults domain, never a read/replace of
        // unrelated preferences. The account receipt survives a non-durable write.
        func install(committed: Bool, account: Int64, suiteName: String? = nil, allowed: () -> Bool) -> Bool {
            precondition(Thread.isMainThread)
            guard committed, self.owner == account, allowed() else { return false }
            let defaults: UserDefaults
            let application: CFString
            if let suiteName {
                guard !suiteName.isEmpty, let suite = UserDefaults(suiteName: suiteName) else { return false }
                defaults = suite
                application = suiteName as CFString
            } else {
                defaults = .standard
                application = kCFPreferencesCurrentApplication
            }
            // Drain the writer before rechecking this account. Main owns subsequent commands.
            if self.target[WinterSettings.key] != nil { WinterSettings.persistence.sync {} }
            var batch: [String: Any] = [:]
            for key in self.keys where self.before[key] != self.target[key] {
                guard allowed() else { return false }
                switch self.target[key] {
                case let .flag(value): batch[self.storageKey(key)] = value
                case let .integer(value): batch[self.storageKey(key)] = NSNumber(value: value)
                case let .exceptions(value): batch[self.storageKey(key)] = value.peers
                case let .tabs(flags): batch[self.storageKey(key)] = flags
                case let .winter(bytes):
                    guard let record = self.record,
                          let merged = WinterSettings.merging(bytes, record: record, defaults: defaults),
                          let encoded = try? JSONEncoder().encode(merged) else { return false }
                    batch[WinterSettings.key] = encoded
                case let .policy(bytes): batch[self.storageKey(key)] = bytes
                case let .text(bytes): batch[self.storageKey(key)] = String(decoding: bytes, as: UTF8.self)
                default: return false
                }
            }
            guard allowed(), self.current(defaults: defaults) else { return false }
            if !batch.isEmpty {
                CFPreferencesSetMultiple(batch as CFDictionary, nil, application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            return allowed() && self.target.allSatisfy { StoredValue.read(defaults, key: self.storageKey($0.key), record: self.record) == $0.value }
        }

        var recoveryValues: [String] {
            self.keys.map { key in
                switch self.target[key] {
                case let .flag(value): return value ? "1" : "0"
                case let .integer(value): return String(value)
                case let .exceptions(value): return value.recoveryValue ?? ""
                case let .tabs(flags): return "[" + flags.joined(separator: ",") + "]"
                case let .winter(bytes): return String(decoding: bytes, as: UTF8.self)
                case let .policy(bytes): return String(decoding: bytes, as: UTF8.self)
                case let .text(bytes): return String(decoding: bytes, as: UTF8.self)
                default: preconditionFailure("An import must never remove a preference")
                }
            }
        }

        static func recovery(_ receipt: PersonalImportReceipt, recordId: Int64, account: Int64, defaults: UserDefaults = .standard) -> Self? {
            guard let operation = UUID(uuidString: receipt.operationId),
                  receipt.matches(recordId: recordId, peer: account, operation: operation, manifestSHA256: receipt.manifestSHA256),
                  let values = receipt.settingsValues, values.count == receipt.keys.count else { return nil }
            var toggles: [String: Bool] = [:]
            var strings: [String: String] = [:]
            var integers: [String: Int64] = [:]
            var exceptions: JerkgramGhostExceptionsSnapshot?
            var winter: Data?
            var tabs: [String]?
            var policy: JerkgramRetentionConfiguration?
            for (key, value) in zip(receipt.keys, values) {
                if key == JerkgramGhostExceptionsSnapshot.key {
                    guard let restored = JerkgramGhostExceptionsSnapshot.recover(value) else { return nil }
                    exceptions = restored
                } else if key == WinterSettings.key {
                    winter = Data(value.utf8)
                } else if key == PersonalSettingsArchive.tabKey {
                    guard value.first == "[", value.last == "]" else { return nil }
                    tabs = value.dropFirst().dropLast().split(separator: ",").map(String.init)
                    guard value == "[" + (tabs ?? []).joined(separator: ",") + "]" else { return nil }
                } else if key == JerkgramRetentionPreferences.importKey {
                    guard let restored = JerkgramRetentionPreferences.recover(value, account: account) else { return nil }
                    policy = restored
                } else if PersonalSettingsArchive.integers.contains(key) {
                    guard let number = Int64(value), String(number) == value else { return nil }
                    integers[key] = number
                } else if PersonalSettingsArchive.texts.contains(key) {
                    strings[key] = value
                } else {
                    guard value == "0" || value == "1" else { return nil }
                    toggles[key] = value == "1"
                }
            }
            var payload = PersonalSettingsArchive(accountPeerId: account, toggles: toggles, stringValues: strings, integerValues: integers, ghostExceptions: exceptions)
            payload.retention = policy
            payload.winterV1 = winter
            payload.tabOptions = tabs
            guard let preview = payload.review(record: recordId, defaults: defaults, restoringReceipt: true), preview.keys == receipt.keys,
                  preview.digest(operation: operation) == receipt.settingsDigest else { return nil }
            return preview
        }

        func digest(operation: UUID) -> Data? {
            return Self.digest(account: self.owner, operation: operation, keys: self.keys, read: { self.target[$0] })
        }

        private static func digest(account: Int64, operation: UUID, keys: [String], read: (String) -> StoredValue?) -> Data? {
            var bytes = Data("\(operation.uuidString)/\(account)/".utf8)
            for key in keys {
                bytes.append(contentsOf: key.utf8)
                bytes.append(0)
                switch read(key) {
                case let .flag(value): bytes.append(value ? 1 : 0)
                case let .integer(value):
                    bytes.append(5)
                    bytes.append(contentsOf: String(value).utf8)
                case let .exceptions(value):
                    guard let canonical = value.recoveryValue else { return nil }
                    bytes.append(3)
                    bytes.append(contentsOf: canonical.utf8)
                case let .tabs(flags):
                    bytes.append(6)
                    bytes.append(contentsOf: flags.joined(separator: ",").utf8)
                case let .winter(value):
                    bytes.append(7)
                    bytes.append(value)
                case let .policy(value):
                    bytes.append(4)
                    bytes.append(value)
                case let .text(value):
                    bytes.append(2)
                    bytes.append(value)
                default: return nil
                }
                bytes.append(0)
            }
            return Data(SHA256.hash(data: bytes))
        }

        static func verified(account: Int64, record: Int64? = nil, operation: UUID, keys: [String], digest: Data, defaults: UserDefaults = .standard) -> Bool {
            guard keys == Set(keys).sorted(), keys.allSatisfy({ (record != nil && ($0 == WinterSettings.key || $0 == PersonalSettingsArchive.tabKey)) || PersonalSettingsArchive.receiptSwitches.contains($0) || PersonalSettingsArchive.texts.contains($0) || PersonalSettingsArchive.integers.contains($0) || $0 == JerkgramGhostExceptionsSnapshot.key || $0 == JerkgramRetentionPreferences.importKey }) else { return false }
            return Self.digest(account: account, operation: operation, keys: keys, read: { key in
                if key == WinterSettings.key { return StoredValue.read(defaults, key: key, record: record) }
                if key == PersonalSettingsArchive.tabKey, let record {
                    return StoredValue.read(defaults, key: JerkgramTabs.key(record), record: record)
                }
                return StoredValue.read(defaults, key: PersonalSettingsArchive.storageKey(key, account: account))
            }) == digest
        }
    }

    func review(record: Int64? = nil, defaults: UserDefaults = .standard, restoringReceipt: Bool = false) -> ImportPreview? {
        let allowedSwitches = restoringReceipt ? Self.receiptSwitches : Self.switches
        guard self.accountPeerId > 0, self.count > 0, Set(self.integerValues.keys).isSubset(of: Self.integers), self.globalToggles == nil,
              Set(self.toggles.keys).isSubset(of: allowedSwitches),
              self.stringValues.allSatisfy({ Self.valid($0.value, key: $0.key) }) else { return nil }
        guard !self.unreadableSettings, self.localAppearance == nil || self.appearance != nil else { return nil }
        var target = self.toggles.mapValues(StoredValue.flag)
        let stories = JerkgramGhostFlag.anonymousStories.rawValue
        let messages = JerkgramGhostFlag.readMessages.rawValue
        let peers = JerkgramGhostExceptionsSnapshot.key
        if let exceptions = self.ghostExceptions {
            guard self.ghostSettingsVersion == 1, exceptions.valid else { return nil }
            target[peers] = .exceptions(exceptions)
        }
        // Sparse old archives carry one switch for both activities. Expand
        // inside the reviewed batch, never in the wire count or a pre-existing
        // receipt whose exact keys and digest must survive an interrupted import.
        if !restoringReceipt, target[stories] != nil || target[messages] != nil || target[peers] != nil {
            let legacySource = target[stories] == nil
            let legacyDestination = defaults.object(forKey: Self.storageKey(stories, account: self.accountPeerId)) == nil
            if legacySource { target[stories] = target[messages] }
            var expand: JerkgramGhostExceptionsSnapshot?
            if let incoming = self.ghostExceptions {
                if legacySource && (target[stories] != nil || !legacyDestination) { expand = incoming }
            } else if legacyDestination, target[stories] != nil,
                      let raw = defaults.object(forKey: Self.storageKey(peers, account: self.accountPeerId)) {
                guard let current = JerkgramGhostExceptionsSnapshot(stored: raw) else { return nil }
                expand = current
            }
            if let expand {
                var rules = expand.peers
                for (id, flags) in expand.peers where flags[stories] == nil {
                    if let legacy = flags[messages] { rules[id]?[stories] = legacy }
                }
                if rules != expand.peers {
                    guard let migrated = JerkgramGhostExceptionsSnapshot(stored: rules) else { return nil }
                    target[peers] = .exceptions(migrated)
                }
            }
        }
        for (key, value) in self.stringValues { target[key] = .text(Data(value.utf8)) }
        for (key, value) in self.integerValues { target[key] = .integer(value) }
        if let retention = self.retention {
            guard retention.accountPeerId == self.accountPeerId,
                  let canonical = JerkgramRetentionPreferences.recoveryValue(retention) else { return nil }
            target[JerkgramRetentionPreferences.importKey] = .policy(Data(canonical.utf8))
        }
        if let bytes = self.winterV1 {
            guard let record, let incoming = try? WinterSettings.decodePortable(bytes) else { return nil }
            var normalized = WinterSettings()
            normalized.apply(.importAccount(record, incoming))
            guard let canonical = try? normalized.archiveBytes(record: record) else { return nil }
            target[WinterSettings.key] = .winter(canonical)
        }
        if let flags = self.tabOptions {
            guard record != nil, let tabs = JerkgramTabs(portable: flags) else { return nil }
            target[Self.tabKey] = .tabs(tabs.keys.sorted())
        }
        var before: [String: StoredValue] = [:]
        for key in target.keys {
            let storage: String
            if key == WinterSettings.key { storage = key }
            else if key == Self.tabKey, let record { storage = JerkgramTabs.key(record) }
            else { storage = Self.storageKey(key, account: self.accountPeerId) }
            guard let value = StoredValue.read(defaults, key: storage, record: record) else { return nil }
            switch value {
            case .absent: break
            case .winter: guard key == WinterSettings.key else { return nil }
            case .tabs: guard key == Self.tabKey else { return nil }
            case .exceptions: guard key == JerkgramGhostExceptionsSnapshot.key else { return nil }
            case .policy: guard key == JerkgramRetentionPreferences.importKey else { return nil }
            case .flag: guard allowedSwitches.contains(key) else { return nil }
            case .integer: guard Self.integers.contains(key) else { return nil }
            case let .text(bytes):
                guard Self.texts.contains(key) else { return nil }
                // A legacy unknown send style has its own confirmation in the UI.
                if key != Self.style, !Self.valid(String(decoding: bytes, as: UTF8.self), key: key) { return nil }
            }
            before[key] = value
        }
        return ImportPreview(owner: self.accountPeerId, record: record, before: before, target: target)
    }

    func encoded() throws -> (path: String, data: Data, manifest: Data, retention: Data?) {
        guard !self.unreadableSettings, self.localAppearance == nil || self.appearance != nil, self.ghostExceptions?.valid != false,
              self.winterV1.map({ (try? WinterSettings.decodePortable($0)) != nil }) != false,
              self.tabOptions.map({ JerkgramTabs(portable: $0) != nil }) != false else { throw CocoaError(.fileReadCorruptFile) }
        let path = Self.path(self.accountPeerId)
        let data = try JSONEncoder().encode(self)
        let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        // Build 203 counts preference entries, not embedded folders or tags.
        let descriptor: [String: Any] = ["component": "settingsSnapshot", "relativePath": path,
                                        "uncompressedBytes": data.count, "sha256": checksum, "recordCount": self.scalarCount]
        var descriptors = [descriptor]
        var policyBytes: Data?
        if let retention = self.retention {
            let bytes = try JSONEncoder().encode(retention)
            policyBytes = bytes
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            descriptors.append(["component": "retentionPolicies", "relativePath": Self.retentionPath(self.accountPeerId),
                                "uncompressedBytes": bytes.count, "sha256": digest, "recordCount": retention.chatOverrides.count + 1])
        }
        let group: [String: Any] = ["accountPeerId": self.accountPeerId, "payloads": descriptors]
        let metadata: [String: Any] = ["schemaVersion": 2, "environment": "production", "createdAtMs": Int64(Date().timeIntervalSince1970 * 1000), "accounts": [group]]
        return (path, data, try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]), policyBytes)
    }

    /// A complete Build203 backup explicitly represents empty inventories.
    /// Keep capture() sparse for local comparisons and older additive imports.
    func forExport(_ organization: PersonalOrganizationExport) throws -> Self {
        guard !self.unreadableSettings, organization.tags.owner == self.accountPeerId else { throw CocoaError(.fileReadCorruptFile) }
        var result = self
        result.localChatFolders = organization.folders
        result.localSavedTags = organization.tags
        result.localAppearance = try organization.appearance.map { try JSONEncoder().encode($0) }
        if result.ghostExceptions == nil {
            guard let empty = JerkgramGhostExceptionsSnapshot(stored: [String: [String: Bool]]()) else { throw CocoaError(.fileWriteUnknown) }
            result.ghostExceptions = empty
        }
        result.includeRetentionForHistory()
        return result
    }

    // A v3 observer inventory always travels with the effective policy, even
    // when the user has not overridden the default.
    mutating func includeRetentionForHistory() {
        if self.retention == nil { self.retention = JerkgramRetentionConfiguration(accountPeerId: self.accountPeerId) }
    }

    // A native receipt and a detached import can describe the same file.
    // Coalesce only equal bytes. Neither path grants access to the other.
    private func stageAttachments(_ attachments: [JerkgramArchiveAttachment], restored: [DocumentArchiveMedia.Stored],
                                  history: DocumentMessageHistory? = nil, in directory: URL,
                                  cancelled: () -> Bool) throws -> [String: DocumentProfileHistory.Media] {
        guard !attachments.isEmpty || !restored.isEmpty || history?.legacyMedia.isEmpty == false else { return [:] }
        let prefix = "accounts/\(self.accountPeerId)/native-media/"
        var remaining = DocumentArchiveReader.byteLimit
        var result: [String: DocumentProfileHistory.Media] = [:]
        let manager = FileManager.default
        func stage(path: String, bytes: Int64, modified: Double, verifiedByStream: String? = nil,
                   stream: (_ consume: (Data) throws -> Void) throws -> Bool) throws {
            guard !cancelled(), bytes >= 0, bytes <= remaining, result.count < DocumentArchiveReader.fileLimit else {
                throw DocumentProfileHistory.Failure.invalid
            }
            let target = directory.appendingPathComponent(path)
            guard result[path] == nil else { throw DocumentProfileHistory.Failure.invalid }
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.complete])
            try Data().write(to: target, options: [.withoutOverwriting, .completeFileProtection])
            let output = try FileHandle(forWritingTo: target)
            var digest = CryptoKit.SHA256()
            var written: Int64 = 0
            do {
                guard try stream({ page in
                    guard page.count <= bytes - written else { throw DocumentProfileHistory.Failure.invalid }
                    try output.write(contentsOf: page)
                    if verifiedByStream == nil { digest.update(data: page) }
                    written += Int64(page.count)
                }), written == bytes, !cancelled() else { throw DocumentProfileHistory.Failure.invalid }
                try output.close()
            } catch {
                try? output.close()
                throw error
            }
            remaining -= written
            // Stored.stream already validates its entire receipt on this pass.
            let checksum = verifiedByStream ?? digest.finalize().map { String(format: "%02x", $0) }.joined()
            result[path] = .init(bytes: written, sha256: checksum, modified: modified)
        }
        for file in attachments {
            guard file.owner == self.accountPeerId else { throw DocumentProfileHistory.Failure.invalid }
            try stage(path: prefix + file.relativePath, bytes: file.bytes, modified: file.modified) { consume in
                try file.stream(cancelled: cancelled, consume: consume)
            }
        }
        for stored in restored {
            let file = stored.receipt.file
            guard file.owner == self.accountPeerId else { throw DocumentProfileHistory.Failure.invalid }
            try file.validate()
            if file.isCanonical {
                guard let history, history.canonicalMedia.contains(file.path),
                      history.mediaSizes[file.path].map({ $0 == file.bytes }) ?? true else { throw DocumentMessageHistory.Failure.conflict }
            }
            let path = try file.archivePath()
            if let prior = result[path] {
                guard prior.sha256 == file.sha256, prior.bytes == file.bytes else { throw DocumentMessageHistory.Failure.conflict }
                try stored.stream(allowed: { !cancelled() }, consume: { _ in })
                continue
            }
            try stage(path: path, bytes: file.bytes, modified: file.modified ?? Double(stored.receipt.modifiedSeconds),
                      verifiedByStream: file.sha256) { consume in
                try stored.stream(allowed: { !cancelled() }, consume: consume)
                return true
            }
        }
        if let history, !history.legacyMedia.isEmpty {
            guard history.owner == self.accountPeerId else { throw DocumentMessageHistory.Failure.invalid }
            for reference in history.legacyMedia.sorted() {
                guard let suffix = DocumentMessageHistory.canonicalSuffix(reference, owner: self.accountPeerId) else {
                    throw DocumentMessageHistory.Failure.invalid
                }
                let destination = "accounts/\(self.accountPeerId)/canonical-media/" + suffix
                try DocumentArchiveMedia.withLegacyFile(reference, history: history, allowed: { !cancelled() }) { fd, length, modified in
                    if let prior = result[destination] {
                        guard prior.bytes == length else { throw DocumentMessageHistory.Failure.conflict }
                        var digest = CryptoKit.SHA256()
                        _ = try DocumentHistoryStore.pages(fd, limit: Int(DocumentArchiveReader.byteLimit), allowed: { !cancelled() }) {
                            digest.update(data: $0)
                        }
                        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == prior.sha256 else {
                            throw DocumentMessageHistory.Failure.conflict
                        }
                    } else {
                        try stage(path: destination, bytes: length, modified: modified) { consume in
                            _ = try DocumentHistoryStore.pages(fd, limit: Int(DocumentArchiveReader.byteLimit),
                                allowed: { !cancelled() }, consume: consume)
                            return true
                        }
                    }
                }
            }
        }
        return result
    }

    // One fresh TempBox root owns the inputs, output and verification probes.
    // Reopen the result and match the actual content before sharing it.
    func verifiedArchive(in root: URL, profiles: JerkgramPortableProfiles? = nil, history: DocumentMessageHistory? = nil,
                         database: DocumentProfileHistory.Source? = nil,
                         attachments: [JerkgramArchiveAttachment] = [], restored: [DocumentArchiveMedia.Stored] = [],
                         recoveryCode: DocumentRecoveryCode? = nil, cancelled: @escaping () -> Bool) throws -> URL? {
        guard !cancelled(), self.count > 0, database == nil || profiles != nil else { return nil }
        let files = try self.encoded()
        try DocumentImportJournal.protectScratch(root)
        let input = root.appendingPathComponent("input", isDirectory: true)
        let settings = input.appendingPathComponent(files.path)
        let protectedOutput = root.appendingPathComponent("output", isDirectory: true)
        let output = protectedOutput.appendingPathComponent("archive.zip")
        let manager = FileManager.default
        // Protect the destination before ZipArchive creates the first
        // unencrypted byte, including an interrupted or rejected ZIP.
        try manager.createDirectory(at: protectedOutput, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        try manager.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var protectedFiles = [settings, input.appendingPathComponent("manifest.json"), output]
        try files.data.write(to: settings, options: [.completeFileProtection, .withoutOverwriting])
        if let policy = files.retention {
            let url = input.appendingPathComponent(Self.retentionPath(self.accountPeerId))
            try policy.write(to: url, options: [.completeFileProtection, .withoutOverwriting])
            protectedFiles.append(url)
        }
        let manifest: Data
        guard (attachments.isEmpty && restored.isEmpty) || (profiles != nil && history != nil) else { return nil }
        let media = try self.stageAttachments(attachments, restored: restored, history: history, in: input, cancelled: cancelled)
        for stored in restored where !stored.receipt.file.isCanonical { try history?.append(stored.receipt.file.event()) }
        if let profiles {
            manifest = try DocumentProfileHistory.expandedManifest(files.manifest, profiles: profiles, history: history,
                media: media, database: database, directory: input, cancelled: cancelled)
        } else {
            manifest = files.manifest
        }
        try manifest.write(to: input.appendingPathComponent("manifest.json"), options: [.completeFileProtection, .withoutOverwriting])
        guard !cancelled(), SSZipArchive.createZipFile(atPath: output.path, withContentsOfDirectory: input.path) else { return nil }
        try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: output.path)
        #if os(iOS) && !targetEnvironment(simulator)
        for url in protectedFiles {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard attributes[.protectionKey] as? FileProtectionType == .complete else { return nil }
        }
        #endif
        let reader = DocumentArchiveReader(settingsAccount: self.accountPeerId, stageMedia: false, verifying: profiles,
                                           verifyingDatabase: database != nil, cancelled: cancelled)
        // The database can contain older snapshots which cannot replace
        // live defaults. Check their entire generated inventory as written.
        let expectedManifest = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        func matches(_ result: DocumentArchiveInspection) -> Bool {
            guard case let .inventoryMatched(_, _, _, digest) = result, digest == expectedManifest,
                  reader.settings == self, reader.history?.matches(history) ?? (history == nil),
                  reader.matchesExportedMedia(media), attachments.allSatisfy(\.isCurrent), !cancelled() else { return false }
            if database != nil {
                // All expected live values were matched by the page reader.
                // A historic branch may not project into current Defaults.
                return reader.profiles?.owner == self.accountPeerId
            }
            return reader.profiles == profiles && !reader.skippedHistory
        }
        let probes = root.appendingPathComponent("probes", isDirectory: true)
        try manager.createDirectory(at: probes, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        if let recoveryCode {
            let envelope = protectedOutput.appendingPathComponent("protected.zip")
            guard !cancelled(), JerkgramCreateProtectedArchive(output.path, envelope.path, recoveryCode.value,
                    DocumentArchiveReader.envelopeLimit) == 0 else { return nil }
            try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: envelope.path)
            try manager.removeItem(at: output)
            guard matches(reader.inspectProtected(envelope, code: recoveryCode, scratchDirectory: probes)) else { return nil }
            return envelope
        }
        guard matches(reader.inspect(output, scratchDirectory: probes)) else { return nil }
        return output
    }

    enum ExportFailure: Error { case staging }

    func exportCopy(profiles: JerkgramPortableProfiles? = nil, history: DocumentMessageHistory? = nil,
                         database: DocumentProfileHistory.Source? = nil,
                         attachments: [JerkgramArchiveAttachment] = [], restored: [DocumentArchiveMedia.Stored] = [],
                         recoveryCode: DocumentRecoveryCode? = nil, cancelled: @escaping () -> Bool = { false }) throws -> PreparedDocumentExport? {
        guard !cancelled(), self.count > 0 else { return nil }
        let owner = EngineTempBox.shared
        guard let scratch = owner.protectedTempDirectory() else { throw ExportFailure.staging }
        defer { owner.dispose(scratch) }
        let root = URL(fileURLWithPath: scratch.path, isDirectory: true)
        let manager = FileManager.default
        guard let output = try self.verifiedArchive(in: root, profiles: profiles, history: history, database: database, attachments: attachments, restored: restored, recoveryCode: recoveryCode, cancelled: cancelled),
              let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        guard !cancelled(), let picker = owner.protectedTempDirectory() else { return nil }
        return PreparedDocumentExport(directory: URL(fileURLWithPath: picker.path, isDirectory: true), fileExtension: "jerkgram", expectedSize: Int64(size), releaseDirectory: {
            owner.dispose(picker)
        }, isCancelled: cancelled, write: { destination in
            do {
                try DocumentImportJournal.protectScratch(destination.deletingLastPathComponent())
                guard !cancelled() else { return false }
                try manager.moveItem(at: output, to: destination)
                #if os(iOS) && !targetEnvironment(simulator)
                let attributes = try manager.attributesOfItem(atPath: destination.path)
                guard attributes[.protectionKey] as? FileProtectionType == .complete else { return false }
                #endif
                return true
            } catch {
                return false
            }
        }, suggestedName: { _ in "Jerkgram-Archive" })
    }
}
