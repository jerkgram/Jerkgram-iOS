import Foundation

public enum JerkgramHistoryDuration: String, Codable, CaseIterable {
    case disabled
    case days7
    case days30
    case days90
    case forever

    public var durationMs: Int64? {
        switch self {
        case .disabled:
            return 0
        case .days7:
            return 7 * 86_400_000
        case .days30:
            return 30 * 86_400_000
        case .days90:
            return 90 * 86_400_000
        case .forever:
            return nil
        }
    }
}

public enum JerkgramMediaByteLimit: String, Codable, CaseIterable {
    case disabled
    case megabytes250
    case megabytes500
    case gigabytes1
    case gigabytes2
    case gigabytes5
    case unlimited

    public var byteCount: Int64? {
        switch self {
        case .disabled:
            return 0
        case .megabytes250:
            return 250 * 1_048_576
        case .megabytes500:
            return 500 * 1_048_576
        case .gigabytes1:
            return 1_073_741_824
        case .gigabytes2:
            return 2 * 1_073_741_824
        case .gigabytes5:
            return 5 * 1_073_741_824
        case .unlimited:
            return nil
        }
    }
}

public struct JerkgramRetentionPolicy: Codable, Equatable {
    public var historyDuration: JerkgramHistoryDuration
    public var mediaByteLimit: JerkgramMediaByteLimit
    public var archiveSecretChats: Bool
    public var retainExcludedChats: Bool

    public init(historyDuration: JerkgramHistoryDuration = .days30, mediaByteLimit: JerkgramMediaByteLimit = .gigabytes1, archiveSecretChats: Bool = false, retainExcludedChats: Bool = false) {
        self.historyDuration = historyDuration
        self.mediaByteLimit = mediaByteLimit
        self.archiveSecretChats = archiveSecretChats
        self.retainExcludedChats = retainExcludedChats
    }

    private enum CodingKeys: String, CodingKey {
        case historyDuration, mediaByteLimit, archiveSecretChats, retainExcludedChats
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.historyDuration = try values.decode(JerkgramHistoryDuration.self, forKey: .historyDuration)
        self.mediaByteLimit = try values.decode(JerkgramMediaByteLimit.self, forKey: .mediaByteLimit)
        self.archiveSecretChats = try values.decode(Bool.self, forKey: .archiveSecretChats)
        self.retainExcludedChats = try values.decodeIfPresent(Bool.self, forKey: .retainExcludedChats) ?? false
    }
}

public struct JerkgramChatRetentionOverride: Codable, Equatable {
    public let chatPeerId: Int64
    public var captureEnabled: Bool?
    public var historyDuration: JerkgramHistoryDuration?
    public var mediaByteLimit: JerkgramMediaByteLimit?
    public var archiveSecretChats: Bool?

    public init(
        chatPeerId: Int64,
        captureEnabled: Bool? = nil,
        historyDuration: JerkgramHistoryDuration? = nil,
        mediaByteLimit: JerkgramMediaByteLimit? = nil,
        archiveSecretChats: Bool? = nil
    ) {
        self.chatPeerId = chatPeerId
        self.captureEnabled = captureEnabled
        self.historyDuration = historyDuration
        self.mediaByteLimit = mediaByteLimit
        self.archiveSecretChats = archiveSecretChats
    }
}

public struct JerkgramRetentionConfiguration: Codable, Equatable {
    public let schemaVersion: Int
    public let accountPeerId: Int64
    public var accountPolicy: JerkgramRetentionPolicy
    public var chatOverrides: [JerkgramChatRetentionOverride]

    public init(
        accountPeerId: Int64,
        accountPolicy: JerkgramRetentionPolicy = JerkgramRetentionPolicy(
            historyDuration: .days30,
            mediaByteLimit: .gigabytes1,
            archiveSecretChats: false
        ),
        chatOverrides: [JerkgramChatRetentionOverride] = []
    ) {
        self.schemaVersion = 1
        self.accountPeerId = accountPeerId
        self.accountPolicy = accountPolicy
        self.chatOverrides = chatOverrides
    }

    public func effectivePolicy(chatPeerId: Int64) -> (Bool, JerkgramRetentionPolicy) {
        guard let override = self.chatOverrides.first(where: { $0.chatPeerId == chatPeerId }) else {
            return (true, self.accountPolicy)
        }
        return (
            override.captureEnabled ?? true,
            JerkgramRetentionPolicy(
                historyDuration: override.historyDuration ?? self.accountPolicy.historyDuration,
                mediaByteLimit: override.mediaByteLimit ?? self.accountPolicy.mediaByteLimit,
                archiveSecretChats: override.archiveSecretChats ?? self.accountPolicy.archiveSecretChats,
                retainExcludedChats: self.accountPolicy.retainExcludedChats
            )
        )
    }
}

public final class JerkgramRetentionStore {
    private let rootURL: URL
    private let lock = NSLock()

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func load(accountPeerId: Int64) throws -> JerkgramRetentionConfiguration {
        self.lock.lock()
        defer { self.lock.unlock() }
        let url = self.url(accountPeerId: accountPeerId)
        guard try JerkgramPrivateStorage.fileSize(url) != nil else {
            return JerkgramRetentionConfiguration(accountPeerId: accountPeerId)
        }
        try JerkgramPrivateStorage.directory(self.rootURL)
        try JerkgramPrivateStorage.directory(url.deletingLastPathComponent().deletingLastPathComponent())
        try JerkgramPrivateStorage.directory(url.deletingLastPathComponent())
        try JerkgramPrivateStorage.protect(url)
        let value = try JSONDecoder().decode(
            JerkgramRetentionConfiguration.self,
            from: Data(contentsOf: url)
        )
        guard value.schemaVersion == 1 else {
            throw JerkgramCoreError.unsupportedSchemaVersion(value.schemaVersion)
        }
        guard value.accountPeerId == accountPeerId else {
            throw JerkgramCoreError.accountScopeMismatch(expected: accountPeerId, actual: value.accountPeerId)
        }
        return value
    }

    public func save(_ value: JerkgramRetentionConfiguration) throws {
        self.lock.lock()
        defer { self.lock.unlock() }
        let url = self.url(accountPeerId: value.accountPeerId)
        try JerkgramPrivateStorage.directory(self.rootURL)
        try JerkgramPrivateStorage.directory(url.deletingLastPathComponent().deletingLastPathComponent())
        try JerkgramPrivateStorage.directory(url.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try JerkgramPrivateStorage.write(encoder.encode(value), to: url)
    }

    private func url(accountPeerId: Int64) -> URL {
        return self.rootURL.appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(String(accountPeerId), isDirectory: true)
            .appendingPathComponent("retention.json", isDirectory: false)
    }
}

/// Small synchronous bridge used by TelegramCore at the exact delete/edit
/// transaction boundary. Values are keyed by the real Telegram account peer
/// id and chat peer id; there is deliberately no "current account" fallback.
/// A persisted, production-account-confirmed history policy. Old peer-only
/// defaults or automatically migrated global values are never destructive
/// authorization; media policies have their own storage owners.
struct JerkgramHistoryMaintenanceAuthorization: Codable, Equatable {
    let accountPeerId: Int64
    let duration: JerkgramHistoryDuration
    let chats: [String: JerkgramHistoryDuration]

    init(_ configuration: JerkgramRetentionConfiguration) {
        self.accountPeerId = configuration.accountPeerId
        self.duration = configuration.accountPolicy.historyDuration
        var chats: [String: JerkgramHistoryDuration] = [:]
        for override in configuration.chatOverrides {
            if let history = override.historyDuration { chats[String(override.chatPeerId)] = history }
        }
        self.chats = chats
    }
    var needsSweep: Bool {
        return ([self.duration] + Array(self.chats.values)).contains { $0 != .disabled && $0 != .forever }
    }
}

struct JerkgramMediaMaintenanceAuthorization: Codable, Equatable {
    let accountPeerId: Int64
    let limit: JerkgramMediaByteLimit
    let chats: [String: JerkgramMediaByteLimit]

    init(_ configuration: JerkgramRetentionConfiguration) {
        self.accountPeerId = configuration.accountPeerId
        self.limit = configuration.accountPolicy.mediaByteLimit
        var chats: [String: JerkgramMediaByteLimit] = [:]
        for override in configuration.chatOverrides {
            if let limit = override.mediaByteLimit { chats[String(override.chatPeerId)] = limit }
        }
        self.chats = chats
    }
}

public struct JerkgramNativeMediaMaintenancePolicy {
    public let configuration: JerkgramRetentionConfiguration
    public let accountPolicy: JerkgramNativeMediaRetentionPolicy
    fileprivate let rawPolicy: Data
    fileprivate let rawHistoryAuthorization: Data?
    fileprivate let rawMediaAuthorization: Data?
}

public struct JerkgramHistoryMaintenancePolicy: Equatable {
    public let configuration: JerkgramRetentionConfiguration
    let rawPolicy: Data
    let rawAuthorization: Data
}

public enum JerkgramRetentionRuntime {
    private struct Snapshot {
        let configuration: JerkgramRetentionConfiguration
        let chatOverridesByPeerId: [Int64: JerkgramChatRetentionOverride]

        init(configuration: JerkgramRetentionConfiguration) {
            self.configuration = configuration
            var chatOverridesByPeerId: [Int64: JerkgramChatRetentionOverride] = [:]
            for override in configuration.chatOverrides {
                chatOverridesByPeerId[override.chatPeerId] = override
            }
            self.chatOverridesByPeerId = chatOverridesByPeerId
        }

        func effectivePolicy(chatPeerId: Int64) -> (Bool, JerkgramRetentionPolicy) {
            guard let override = self.chatOverridesByPeerId[chatPeerId] else {
                return (true, self.configuration.accountPolicy)
            }
            return (
                override.captureEnabled ?? true,
                JerkgramRetentionPolicy(
                    historyDuration: override.historyDuration ?? self.configuration.accountPolicy.historyDuration,
                    mediaByteLimit: override.mediaByteLimit ?? self.configuration.accountPolicy.mediaByteLimit,
                    archiveSecretChats: override.archiveSecretChats ?? self.configuration.accountPolicy.archiveSecretChats,
                retainExcludedChats: self.configuration.accountPolicy.retainExcludedChats
                )
            )
        }
    }

    private static let lock = NSLock()
    private static var snapshots: [Int64: Snapshot] = [:]

    public static func save(
        _ configuration: JerkgramRetentionConfiguration,
        userDefaults: UserDefaults = .standard,
        authorizeAutomaticHistoryRetention: Bool = false,
        authorizeAutomaticMediaRetention: Bool = false
    ) throws {
        guard configuration.schemaVersion == 1,
              Set(configuration.chatOverrides.map(\.chatPeerId)).count == configuration.chatOverrides.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(configuration)
        let authorization: Data?
        if authorizeAutomaticHistoryRetention || authorizeAutomaticMediaRetention {
            if userDefaults === UserDefaults.standard,
               !JerkgramArchiveOwnerRegistry.shared.allowsAccess(accountPeerId: configuration.accountPeerId) {
                throw JerkgramCoreError.archiveOwnerUnavailable
            }
            authorization = authorizeAutomaticHistoryRetention
                ? try encoder.encode(JerkgramHistoryMaintenanceAuthorization(configuration)) : nil
        } else {
            authorization = nil
        }
        let mediaAuthorization = authorizeAutomaticMediaRetention
            ? try encoder.encode(JerkgramMediaMaintenanceAuthorization(configuration)) : nil
        self.lock.lock()
        // Keep exact legacy limits across unrelated flag saves. A changed
        // duration or byte-limit selection makes the account policy authoritative.
        if let compatibility = userDefaults.dictionary(forKey: self.nativeMediaCompatibilityKey(configuration.accountPeerId)),
           compatibility["historyDuration"] as? String != configuration.accountPolicy.historyDuration.rawValue
            || compatibility["mediaByteLimit"] as? String != configuration.accountPolicy.mediaByteLimit.rawValue {
            userDefaults.removeObject(forKey: self.nativeMediaCompatibilityKey(configuration.accountPeerId))
        }
        userDefaults.set(data, forKey: self.accountKey(configuration.accountPeerId))
        if let authorization {
            userDefaults.set(authorization, forKey: self.maintenanceKey(configuration.accountPeerId))
        }
        if let mediaAuthorization {
            userDefaults.set(mediaAuthorization, forKey: self.mediaMaintenanceKey(configuration.accountPeerId))
        }
        self.snapshots[configuration.accountPeerId] = Snapshot(configuration: configuration)
        self.lock.unlock()
        if userDefaults === UserDefaults.standard {
            JerkgramCaptureRecorder.requestRetentionMaintenance(accountPeerId: configuration.accountPeerId)
        }
    }

    private static func maintenanceKey(_ accountPeerId: Int64) -> String {
        return "jerkgram.retention.maintenance.production.\(accountPeerId)"
    }

    private static func mediaMaintenanceKey(_ accountPeerId: Int64) -> String {
        return "jerkgram.retention.media-maintenance.production.\(accountPeerId)"
    }

    public static func historyConfirmationNeeded(accountPeerId: Int64, userDefaults: UserDefaults = .standard) -> Bool {
        let configuration = self.configuration(accountPeerId: accountPeerId, userDefaults: userDefaults)
        return JerkgramHistoryMaintenanceAuthorization(configuration).needsSweep
            && self.maintenancePolicy(accountPeerId: accountPeerId, userDefaults: userDefaults) == nil
    }

    public static func mediaConfirmationNeeded(accountPeerId: Int64, userDefaults: UserDefaults = .standard) -> Bool {
        let configuration = self.configuration(accountPeerId: accountPeerId, userDefaults: userDefaults)
        let limits = [configuration.accountPolicy.mediaByteLimit] + configuration.chatOverrides.compactMap(\.mediaByteLimit)
        guard limits.contains(where: { $0 != .disabled && $0 != .unlimited }) else { return false }
        self.lock.lock()
        defer { self.lock.unlock() }
        let raw = userDefaults.data(forKey: self.mediaMaintenanceKey(accountPeerId))
        return raw.flatMap { try? JSONDecoder().decode(JerkgramMediaMaintenanceAuthorization.self, from: $0) }
            != JerkgramMediaMaintenanceAuthorization(configuration)
    }

    public static func nativeMediaMaintenancePolicy(accountPeerId: Int64, userDefaults: UserDefaults = .standard) -> JerkgramNativeMediaMaintenancePolicy? {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let raw = userDefaults.data(forKey: self.accountKey(accountPeerId)),
              let persisted = try? JSONDecoder().decode(JerkgramRetentionConfiguration.self, from: raw),
              persisted.schemaVersion == 1, persisted.accountPeerId == accountPeerId,
              Set(persisted.chatOverrides.map(\.chatPeerId)).count == persisted.chatOverrides.count else { return nil }
        let rawHistory = userDefaults.data(forKey: self.maintenanceKey(accountPeerId))
        let rawMedia = userDefaults.data(forKey: self.mediaMaintenanceKey(accountPeerId))
        let historyAuthorized = rawHistory.flatMap { try? JSONDecoder().decode(JerkgramHistoryMaintenanceAuthorization.self, from: $0) }
            == JerkgramHistoryMaintenanceAuthorization(persisted)
        let mediaAuthorized = rawMedia.flatMap { try? JSONDecoder().decode(JerkgramMediaMaintenanceAuthorization.self, from: $0) }
            == JerkgramMediaMaintenanceAuthorization(persisted)
        guard historyAuthorized || mediaAuthorized else { return nil }
        var configuration = persisted
        // Disabled stops new capture; old files are only erased on explicit
        // clear, never by interpreting it as "age zero" or "budget zero".
        if !historyAuthorized || configuration.accountPolicy.historyDuration == .disabled { configuration.accountPolicy.historyDuration = .forever }
        if !mediaAuthorized || configuration.accountPolicy.mediaByteLimit == .disabled { configuration.accountPolicy.mediaByteLimit = .unlimited }
        for i in configuration.chatOverrides.indices {
            if !historyAuthorized || configuration.chatOverrides[i].historyDuration == .disabled {
                configuration.chatOverrides[i].historyDuration = .forever
            }
            if !mediaAuthorized || configuration.chatOverrides[i].mediaByteLimit == .disabled {
                configuration.chatOverrides[i].mediaByteLimit = .unlimited
            }
        }
        if configuration.accountPolicy.historyDuration == .forever, configuration.accountPolicy.mediaByteLimit == .unlimited,
           !configuration.chatOverrides.contains(where: {
               ($0.historyDuration != nil && $0.historyDuration != .forever)
                || ($0.mediaByteLimit != nil && $0.mediaByteLimit != .unlimited)
           }) { return nil }
        return JerkgramNativeMediaMaintenancePolicy(configuration: configuration,
            accountPolicy: JerkgramNativeMediaRetentionPolicy(policy: configuration.accountPolicy),
            rawPolicy: raw, rawHistoryAuthorization: rawHistory, rawMediaAuthorization: rawMedia)
    }

    /// Verify immediately before each native file unlink. Settings save and
    /// explicit import/clear use the same per-account operation lease.
    public static func publishNativeMediaMaintenance(_ policy: JerkgramNativeMediaMaintenancePolicy,
                                                     userDefaults: UserDefaults = .standard, _ commit: () throws -> Void) throws {
        self.lock.lock()
        defer { self.lock.unlock() }
        let account = policy.configuration.accountPeerId
        guard userDefaults.data(forKey: self.accountKey(account)) == policy.rawPolicy,
              userDefaults.data(forKey: self.maintenanceKey(account)) == policy.rawHistoryAuthorization,
              userDefaults.data(forKey: self.mediaMaintenanceKey(account)) == policy.rawMediaAuthorization else {
            throw JerkgramCoreError.retentionPolicyChanged
        }
        try commit()
    }

    /// Absence/corruption/ambiguous historical scoping never means default TTL
    /// for existing data. Return nil unless this exact history policy has been
    /// explicitly confirmed for a production owner.
    public static func maintenancePolicy(accountPeerId: Int64, userDefaults: UserDefaults = .standard) -> JerkgramHistoryMaintenancePolicy? {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let rawPolicy = userDefaults.data(forKey: self.accountKey(accountPeerId)),
              let rawAuthorization = userDefaults.data(forKey: self.maintenanceKey(accountPeerId)),
              let value = try? JSONDecoder().decode(JerkgramRetentionConfiguration.self, from: rawPolicy),
              let authorization = try? JSONDecoder().decode(JerkgramHistoryMaintenanceAuthorization.self, from: rawAuthorization),
              value.schemaVersion == 1, value.accountPeerId == accountPeerId,
              Set(value.chatOverrides.map(\.chatPeerId)).count == value.chatOverrides.count,
              authorization == JerkgramHistoryMaintenanceAuthorization(value), authorization.needsSweep else { return nil }
        return JerkgramHistoryMaintenancePolicy(configuration: value, rawPolicy: rawPolicy, rawAuthorization: rawAuthorization)
    }

    public static func isCurrentHistoryMaintenancePolicy(_ policy: JerkgramHistoryMaintenancePolicy,
                                                         userDefaults: UserDefaults = .standard) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        let account = policy.configuration.accountPeerId
        return userDefaults.data(forKey: self.accountKey(account)) == policy.rawPolicy
            && userDefaults.data(forKey: self.maintenanceKey(account)) == policy.rawAuthorization
    }

    /// Hold this lock for the metadata-only publish step, never a full archive
    /// read/encode/fsync. A concurrent save invalidates the staged replacement.
    static func publishMaintenance(_ policy: JerkgramHistoryMaintenancePolicy,
                                   userDefaults: UserDefaults = .standard,
                                   _ commit: () throws -> Void) throws {
        self.lock.lock()
        defer { self.lock.unlock() }
        let account = policy.configuration.accountPeerId
        guard userDefaults.data(forKey: self.accountKey(account)) == policy.rawPolicy,
              userDefaults.data(forKey: self.maintenanceKey(account)) == policy.rawAuthorization else {
            throw JerkgramCoreError.retentionPolicyChanged
        }
        try commit()
    }

    static func retireSnapshot(accountPeerId: Int64) {
        self.lock.lock()
        self.snapshots.removeValue(forKey: accountPeerId)
        self.lock.unlock()
    }

    public static func configuration(
        accountPeerId: Int64,
        userDefaults: UserDefaults = .standard
    ) -> JerkgramRetentionConfiguration {
        self.lock.lock()
        defer { self.lock.unlock() }
        if let snapshot = self.snapshots[accountPeerId] {
            return snapshot.configuration
        }
        let configuration: JerkgramRetentionConfiguration
        guard let data = userDefaults.data(forKey: self.accountKey(accountPeerId)),
              let value = try? JSONDecoder().decode(JerkgramRetentionConfiguration.self, from: data),
              value.accountPeerId == accountPeerId else {
            configuration = self.migrateNativeMediaPolicy(accountPeerId: accountPeerId, userDefaults: userDefaults)
            self.snapshots[accountPeerId] = Snapshot(configuration: configuration)
            return configuration
        }
        configuration = value
        self.snapshots[accountPeerId] = Snapshot(configuration: configuration)
        return configuration
    }

    private static func nativeMediaCompatibilityKey(_ accountPeerId: Int64) -> String {
        return "jerkgram.nativeMedia.compatibility.account.\(accountPeerId)"
    }

    // Called under the runtime lock, only when no valid stored configuration
    // exists. Global legacy values belong to one historical account, never all.
    private static func migrateNativeMediaPolicy(accountPeerId: Int64, userDefaults: UserDefaults) -> JerkgramRetentionConfiguration {
        var configuration = JerkgramRetentionConfiguration(accountPeerId: accountPeerId)
        guard userDefaults.object(forKey: self.accountKey(accountPeerId)) == nil else { return configuration }
        if let compatibility = userDefaults.dictionary(forKey: self.nativeMediaCompatibilityKey(accountPeerId)),
           let duration = compatibility["historyDuration"] as? String,
           let durationValue = JerkgramHistoryDuration(rawValue: duration),
           let limit = compatibility["mediaByteLimit"] as? String,
           let limitValue = JerkgramMediaByteLimit(rawValue: limit) {
            configuration.accountPolicy.historyDuration = durationValue
            configuration.accountPolicy.mediaByteLimit = limitValue
            return configuration
        }
        let ownerKey = "jerkgram.nativeMedia.compatibilityOwner"
        let owner = (userDefaults.object(forKey: ownerKey) as? NSNumber)?.int64Value
        let projected = (userDefaults.object(forKey: "jerkgram.Settings.ActiveProjectionAccount.V176") as? NSNumber)?.int64Value
        guard owner == nil || owner == accountPeerId,
              owner != nil || projected == nil || projected == accountPeerId else { return configuration }
        let days = userDefaults.object(forKey: "jerkgram.Messages.DeletedMediaRetentionDays") as? NSNumber
        let bytes = userDefaults.object(forKey: "jerkgram.Messages.DeletedMediaCacheLimit") as? NSNumber
        guard days != nil || bytes != nil else { return configuration }
        if let days {
            if days.int64Value < 0 {
                configuration.accountPolicy.historyDuration = .forever
            } else if let duration = JerkgramHistoryDuration.allCases.first(where: { $0.durationMs == days.int64Value.multipliedReportingOverflow(by: 86_400_000).partialValue }),
                      !days.int64Value.multipliedReportingOverflow(by: 86_400_000).overflow {
                configuration.accountPolicy.historyDuration = duration
            }
        }
        if let bytes {
            if bytes.int64Value < 0 {
                configuration.accountPolicy.mediaByteLimit = .unlimited
            } else if let limit = JerkgramMediaByteLimit.allCases.first(where: { $0.byteCount == bytes.int64Value }) {
                configuration.accountPolicy.mediaByteLimit = limit
            }
        }
        var compatibility: [String: Any] = [
            "historyDuration": configuration.accountPolicy.historyDuration.rawValue,
            "mediaByteLimit": configuration.accountPolicy.mediaByteLimit.rawValue
        ]
        if let days { compatibility["days"] = days }
        if let bytes { compatibility["bytes"] = bytes }
        userDefaults.set(accountPeerId, forKey: ownerKey)
        userDefaults.set(compatibility, forKey: self.nativeMediaCompatibilityKey(accountPeerId))
        return configuration
    }

    public static func nativeMediaAccountPolicy(accountPeerId: Int64, userDefaults: UserDefaults = .standard) -> JerkgramNativeMediaRetentionPolicy {
        let configuration = self.configuration(accountPeerId: accountPeerId, userDefaults: userDefaults)
        var policy = JerkgramNativeMediaRetentionPolicy(policy: configuration.accountPolicy)
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let compatibility = userDefaults.dictionary(forKey: self.nativeMediaCompatibilityKey(accountPeerId)),
              compatibility["historyDuration"] as? String == configuration.accountPolicy.historyDuration.rawValue,
              compatibility["mediaByteLimit"] as? String == configuration.accountPolicy.mediaByteLimit.rawValue else { return policy }
        if let days = compatibility["days"] as? NSNumber {
            let duration = days.int64Value.multipliedReportingOverflow(by: 86_400_000)
            policy.historyDurationMs = days.int64Value < 0 || duration.overflow ? nil : duration.partialValue
        }
        if let bytes = compatibility["bytes"] as? NSNumber {
            policy.mediaByteLimit = bytes.int64Value < 0 ? nil : bytes.int64Value
        }
        return policy
    }

    public static func shouldRetainExcludedHistory(accountPeerId: Int64, chatPeerId: Int64, userDefaults: UserDefaults = .standard) -> Bool {
        self.lock.lock()
        let cached = self.snapshots[accountPeerId]
        self.lock.unlock()
        let snapshot = cached ?? Snapshot(configuration: self.configuration(accountPeerId: accountPeerId, userDefaults: userDefaults))
        let (enabled, policy) = snapshot.effectivePolicy(chatPeerId: chatPeerId)
        return enabled && policy.retainExcludedChats
    }

    public static func shouldCapture(
        accountPeerId: Int64,
        chatPeerId: Int64,
        isSecretChat: Bool,
        legacyToggleKey: String,
        userDefaults: UserDefaults = .standard
    ) -> Bool {
        self.lock.lock()
        let cachedSnapshot = self.snapshots[accountPeerId]
        self.lock.unlock()
        let snapshot: Snapshot
        if let cachedSnapshot {
            snapshot = cachedSnapshot
        } else {
            let configuration = self.configuration(
                accountPeerId: accountPeerId,
                userDefaults: userDefaults
            )
            self.lock.lock()
            snapshot = self.snapshots[accountPeerId] ?? Snapshot(configuration: configuration)
            self.lock.unlock()
        }
        let (captureEnabled, policy) = snapshot.effectivePolicy(chatPeerId: chatPeerId)
        guard JerkgramRetentionEngine.shouldCapture(
            captureEnabled: captureEnabled,
            policy: policy,
            isSecretChat: isSecretChat
        ) else {
            return false
        }
        let key = self.settingKey(
            accountPeerId: accountPeerId,
            legacyToggleKey: legacyToggleKey
        )
        if let scoped = userDefaults.object(forKey: key) as? Bool {
            return scoped
        }
        // One-time compatibility migration is immediately written under the
        // concrete account id. Subsequent accounts and imports never share it.
        let migrated = (userDefaults.object(forKey: legacyToggleKey) as? Bool) ?? true
        userDefaults.set(migrated, forKey: key)
        return migrated
    }

    private static func accountKey(_ accountPeerId: Int64) -> String {
        return "jerkgram.retention.account.\(accountPeerId)"
    }

    private static func settingKey(
        accountPeerId: Int64,
        legacyToggleKey: String
    ) -> String {
        return "jerkgram.account.\(accountPeerId).setting.\(legacyToggleKey)"
    }
}

public struct JerkgramCleanupPlan: Equatable {
    public let retainedEvents: [JerkgramCanonicalEvent]
    public let expiredEventIds: [JerkgramEventId]
    public let mediaEventIdsToRemove: [JerkgramEventId]
    public let mediaBytesToRemove: Int64
}

public enum JerkgramRetentionEngine {
    /// Finite history policy for canonical message-history rows only, not
    /// native tombstones, independently retained media, or profile/watcher
    /// owners which have separate lifecycle contracts.
    public static func automaticHistoryRetention(events: [JerkgramCanonicalEvent],
                                                 configuration: JerkgramRetentionConfiguration,
                                                 nowMs: Int64) throws -> [JerkgramCanonicalEvent] {
        guard configuration.schemaVersion == 1, nowMs > 0 else { throw CocoaError(.fileReadCorruptFile) }
        var result: [JerkgramCanonicalEvent] = []
        for event in events {
            guard event.accountPeerId == configuration.accountPeerId else {
                throw JerkgramCoreError.accountScopeMismatch(expected: configuration.accountPeerId, actual: event.accountPeerId)
            }
            switch event.kind {
            case .deletedMessage, .editedMessage, .deletedReply:
                let duration = configuration.effectivePolicy(chatPeerId: event.chatPeerId).1.historyDuration
                if duration != .disabled, let limit = duration.durationMs, event.observedAtMs > 0 {
                    let cutoff = nowMs.subtractingReportingOverflow(limit)
                    if !cutoff.overflow, event.observedAtMs < cutoff.partialValue {
                        // Preserve an independently retained media reference
                        // without its expired text/history payload.
                        result += try JerkgramSelectiveCleanup.retainedEvents([event], accountPeerId: configuration.accountPeerId, categories: [.messages])
                        continue
                    }
                }
            default: break
            }
            result.append(event)
        }
        return result
    }

    public static func shouldCapture(
        captureEnabled: Bool,
        policy: JerkgramRetentionPolicy,
        isSecretChat: Bool
    ) -> Bool {
        guard captureEnabled, policy.historyDuration != .disabled else { return false }
        if isSecretChat && !policy.archiveSecretChats { return false }
        return true
    }

    public static func cleanupPlan(
        events: [JerkgramCanonicalEvent],
        policy: JerkgramRetentionPolicy,
        nowMs: Int64
    ) -> JerkgramCleanupPlan {
        let retainedEvents: [JerkgramCanonicalEvent]
        let expired: [JerkgramCanonicalEvent]
        if let durationMs = policy.historyDuration.durationMs {
            let cutoff = nowMs - durationMs
            retainedEvents = events.filter { $0.observedAtMs <= 0 || $0.observedAtMs >= cutoff }
            expired = events.filter { $0.observedAtMs > 0 && $0.observedAtMs < cutoff }
        } else {
            retainedEvents = events
            expired = []
        }

        guard let budget = policy.mediaByteLimit.byteCount else {
            return JerkgramCleanupPlan(
                retainedEvents: retainedEvents,
                expiredEventIds: expired.map(\.eventId),
                mediaEventIdsToRemove: [],
                mediaBytesToRemove: 0
            )
        }
        let media = retainedEvents.compactMap { event -> (JerkgramCanonicalEvent, Int64)? in
            guard event.payload.mediaRelativePath != nil,
                  let count = event.payload.mediaByteCount,
                  count > 0 else {
                return nil
            }
            return (event, count)
        }.sorted { lhs, rhs in
            if lhs.0.observedAtMs != rhs.0.observedAtMs {
                return lhs.0.observedAtMs < rhs.0.observedAtMs
            }
            return lhs.0.eventId < rhs.0.eventId
        }
        var total = media.reduce(Int64(0)) { $0 + $1.1 }
        var removeIds: [JerkgramEventId] = []
        var removeBytes: Int64 = 0
        for (event, count) in media where total > budget {
            removeIds.append(event.eventId)
            removeBytes += count
            total -= count
        }
        return JerkgramCleanupPlan(
            retainedEvents: retainedEvents,
            expiredEventIds: expired.map(\.eventId),
            mediaEventIdsToRemove: removeIds,
            mediaBytesToRemove: removeBytes
        )
    }

    /// Canonical history uses the effective chat duration before media budgeting.
    public static func cleanupPlan(
        events: [JerkgramCanonicalEvent],
        configuration: JerkgramRetentionConfiguration,
        nowMs: Int64
    ) -> JerkgramCleanupPlan {
        var retained: [JerkgramCanonicalEvent] = []
        var expired: [JerkgramEventId] = []
        for event in events {
            let policy = configuration.effectivePolicy(chatPeerId: event.chatPeerId).1
            if let duration = policy.historyDuration.durationMs, event.observedAtMs > 0,
               event.observedAtMs < nowMs - duration {
                expired.append(event.eventId)
            } else {
                retained.append(event)
            }
        }
        // Event identities keep independent canonical references distinct even
        // when several events refer to the same physical media file.
        let files = retained.compactMap { event -> JerkgramNativeMediaFile? in
            guard event.payload.mediaRelativePath != nil,
                  let bytes = event.payload.mediaByteCount, bytes > 0 else { return nil }
            return JerkgramNativeMediaFile(
                relativePath: event.eventId.rawValue,
                chatPeerId: event.chatPeerId,
                bytes: bytes,
                modifiedAtMs: event.observedAtMs
            )
        }
        let removed = JerkgramNativeMediaRetentionEngine.cleanupPaths(
            files: files,
            configuration: configuration,
            accountPolicy: JerkgramNativeMediaRetentionPolicy(policy: configuration.accountPolicy),
            nowMs: nowMs
        )
        let mediaEvents = retained.filter { removed.contains($0.eventId.rawValue) }
        let removedBytes = mediaEvents.reduce(Int64(0)) { total, event in
            let (sum, overflow) = total.addingReportingOverflow(max(0, event.payload.mediaByteCount ?? 0))
            return overflow ? Int64.max : sum
        }
        return JerkgramCleanupPlan(
            retainedEvents: retained,
            expiredEventIds: expired,
            mediaEventIdsToRemove: mediaEvents.map(\.eventId),
            mediaBytesToRemove: removedBytes
        )
    }

    public static func applyCleanup(
        accountPeerId: Int64,
        originalEvents: [JerkgramCanonicalEvent],
        plan: JerkgramCleanupPlan,
        mediaRootURL: URL,
        eventStore: JerkgramEventStore
    ) throws {
        // Reject foreign accounts before touching either canonical data or media.
        for event in originalEvents + plan.retainedEvents where event.accountPeerId != accountPeerId {
            throw JerkgramCoreError.accountScopeMismatch(expected: accountPeerId, actual: event.accountPeerId)
        }
        let removeMediaIds = Set(plan.mediaEventIdsToRemove)
        let expiredIds = Set(plan.expiredEventIds)
        let retained = plan.retainedEvents.map { event -> JerkgramCanonicalEvent in
            guard removeMediaIds.contains(event.eventId) else { return event }
            var payload = event.payload
            payload.mediaRelativePath = nil
            payload.mediaByteCount = nil
            return JerkgramCanonicalEvent(
                accountPeerId: event.accountPeerId,
                chatPeerId: event.chatPeerId,
                eventId: event.eventId,
                sequence: event.sequence,
                kind: event.kind,
                senderPeerId: event.senderPeerId,
                messageNamespace: event.messageNamespace,
                messageId: event.messageId,
                observedAtMs: event.observedAtMs,
                payload: payload
            )
        }
        // Preserve shared media until the last retained reference is removed.
        let retainedMediaPaths = Set(retained.compactMap { $0.payload.mediaRelativePath })
        // A failed canonical commit must leave all original media intact.
        try eventStore.replaceAtomically(accountPeerId: accountPeerId, events: retained)
        for event in originalEvents where removeMediaIds.contains(event.eventId) || expiredIds.contains(event.eventId) {
            guard let relativePath = event.payload.mediaRelativePath,
                  !retainedMediaPaths.contains(relativePath),
                  !relativePath.hasPrefix("/"),
                  !relativePath.split(separator: "/").contains("..") else {
                continue
            }
            try? FileManager.default.removeItem(
                at: mediaRootURL.appendingPathComponent(relativePath, isDirectory: false)
            )
        }
    }
}

// JG170 retained chat policy begin
public enum JerkgramRetainedChatPolicy {
    public static func keep(excluded: Bool, wasMember: Bool, wasRetained: Bool, enabled: Bool) -> Bool {
        return excluded && (wasRetained || (wasMember && enabled))
    }
}
// JG170 retained chat policy end


/// Actual retained-file limits. Nil means Forever / Unlimited.
public struct JerkgramNativeMediaRetentionPolicy: Equatable {
    public var historyDurationMs: Int64?
    public var mediaByteLimit: Int64?

    public init(policy: JerkgramRetentionPolicy) {
        self.historyDurationMs = policy.historyDuration.durationMs
        self.mediaByteLimit = policy.mediaByteLimit.byteCount
    }
}

public struct JerkgramNativeMediaFile {
    public let relativePath: String
    public let chatPeerId: Int64
    public let bytes: Int64
    public let modifiedAtMs: Int64

    public init(relativePath: String, chatPeerId: Int64, bytes: Int64, modifiedAtMs: Int64) {
        self.relativePath = relativePath
        self.chatPeerId = chatPeerId
        self.bytes = bytes
        self.modifiedAtMs = modifiedAtMs
    }
}

/// Pure planning; enumeration and deletion stay on the existing media utility queue.
public enum JerkgramNativeMediaRetentionEngine {
    public static func cleanupPaths(files: [JerkgramNativeMediaFile], configuration: JerkgramRetentionConfiguration, accountPolicy: JerkgramNativeMediaRetentionPolicy, nowMs: Int64) -> Set<String> {
        var overrides: [Int64: JerkgramChatRetentionOverride] = [:]
        for value in configuration.chatOverrides { overrides[value.chatPeerId] = value }
        let ordered = files.sorted {
            if $0.modifiedAtMs != $1.modifiedAtMs { return $0.modifiedAtMs < $1.modifiedAtMs }
            return $0.relativePath < $1.relativePath
        }
        var removed = Set<String>()
        for file in ordered {
            let duration: Int64?
            if let override = overrides[file.chatPeerId]?.historyDuration {
                duration = override.durationMs
            } else {
                duration = accountPolicy.historyDurationMs
            }
            if let duration, file.modifiedAtMs < nowMs - duration {
                removed.insert(file.relativePath)
            }
        }
        // Explicit finite per-chat budgets apply before the account budget.
        for (chatPeerId, override) in overrides {
            guard let limit = override.mediaByteLimit?.byteCount else { continue }
            let group = ordered.filter { $0.chatPeerId == chatPeerId && !removed.contains($0.relativePath) }
            var bytes = group.reduce(0.0) { $0 + Double(max(0, $1.bytes)) }
            for file in group where bytes > Double(limit) {
                removed.insert(file.relativePath)
                bytes -= Double(max(0, file.bytes))
            }
        }
        if let limit = accountPolicy.mediaByteLimit {
            let remaining = ordered.filter { !removed.contains($0.relativePath) }
            var bytes = remaining.reduce(0.0) { $0 + Double(max(0, $1.bytes)) }
            for file in remaining where bytes > Double(limit) {
                // A restrictive account budget must not silently override an
                // explicit Forever/Unlimited chat. Protected bytes may exceed it.
                if let override = overrides[file.chatPeerId],
                   override.historyDuration == .forever || override.mediaByteLimit == .unlimited { continue }
                removed.insert(file.relativePath)
                bytes -= Double(max(0, file.bytes))
            }
        }
        return removed
    }
}
