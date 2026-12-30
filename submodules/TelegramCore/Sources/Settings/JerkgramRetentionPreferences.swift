import Foundation
import SwiftSignalKit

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

    public mutating func updateChat(_ chat: Int64, change: (inout JerkgramChatRetentionOverride) -> Void) {
        if let index = self.chatOverrides.firstIndex(where: { $0.chatPeerId == chat }) {
            change(&self.chatOverrides[index])
        } else {
            var rule = JerkgramChatRetentionOverride(chatPeerId: chat)
            change(&rule)
            self.chatOverrides.append(rule)
        }
    }

    func permitsHistory(chat: Int64) -> Bool {
        let (enabled, policy) = self.effectivePolicy(chatPeerId: chat)
        return enabled && policy.historyDuration != .disabled
    }

    var hasFiniteHistory: Bool {
        if let duration = self.accountPolicy.historyDuration.durationMs, duration > 0 { return true }
        return self.chatOverrides.contains { ($0.historyDuration?.durationMs ?? 0) > 0 }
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

/// An editor selection can have the same value as the default. Keep the two
/// independent Build203 confirmations in the published snapshot as well.
struct JerkgramRetentionState: Equatable {
    let policy: JerkgramRetentionConfiguration
    private let rules: [Int64: JerkgramChatRetentionOverride]
    let historyConfirmed: Bool
    let mediaConfirmed: Bool
    let rawPolicy: Data?
    let historyProof: Data?
    let mediaProof: Data?

    init(policy: JerkgramRetentionConfiguration, defaults: UserDefaults, raw: Data?) {
        self.policy = policy
        self.rules = Dictionary(uniqueKeysWithValues: policy.chatOverrides.map { ($0.chatPeerId, $0) })
        self.rawPolicy = raw
        let history = defaults.data(forKey: JerkgramRetentionPreferences.historyKey(policy.accountPeerId))
        let media = defaults.data(forKey: JerkgramRetentionPreferences.mediaKey(policy.accountPeerId))
        self.historyProof = history
        self.mediaProof = media
        self.historyConfirmed = raw != nil && history.flatMap {
            jerkgramEditableObservation(JerkgramHistoryMaintenanceAuthorization.self, from: $0)
        } == JerkgramHistoryMaintenanceAuthorization(policy)
        self.mediaConfirmed = raw != nil && media.flatMap {
            jerkgramEditableObservation(JerkgramMediaMaintenanceAuthorization.self, from: $0)
        } == JerkgramMediaMaintenanceAuthorization(policy)
    }

    var confirmationNeeded: Bool {
        if !self.historyConfirmed && self.policy.hasFiniteHistory { return true }
        if !self.mediaConfirmed {
            func finite(_ limit: JerkgramMediaByteLimit) -> Bool { limit != .disabled && limit != .unlimited }
            if finite(self.policy.accountPolicy.mediaByteLimit) { return true }
            return self.rules.values.contains { $0.mediaByteLimit.map(finite) ?? false }
        }
        return false
    }

    func retainsExcluded(chat: Int64) -> Bool {
        self.policy.accountPolicy.retainExcludedChats && self.rules[chat]?.captureEnabled != false
    }

    func permitsMedia(chat: Int64) -> Bool {
        self.permitsHistory(chat: chat) && (self.rules[chat]?.mediaByteLimit ?? self.policy.accountPolicy.mediaByteLimit) != .disabled
    }

    func duration(_ chat: Int64) -> JerkgramHistoryDuration {
        self.rules[chat]?.historyDuration ?? self.policy.accountPolicy.historyDuration
    }

    func permitsHistory(chat: Int64) -> Bool {
        self.rules[chat]?.captureEnabled != false && self.duration(chat) != .disabled
    }
}

/// Build203 stores the entire policy as one JSON value. A newer schema, an
/// unrecognised field, or a duplicate chat must never be erased by one switch.
public final class JerkgramRetentionPreferences {
    private let defaults: UserDefaults
    private let key: String
    private let accountId: Int64
    private let snapshot: Atomic<JerkgramRetentionState?>
    private let values: ValuePromise<JerkgramRetentionState?>

    public enum Confirmation { case history, media }

    fileprivate static func historyKey(_ id: Int64) -> String {
        return "jerkgram.retention.maintenance.production.\(id)"
    }

    fileprivate static func mediaKey(_ id: Int64) -> String {
        return "jerkgram.retention.media-maintenance.production.\(id)"
    }

    private static func state(_ defaults: UserDefaults, key: String, account: Int64) -> JerkgramRetentionState? {
        let raw = defaults.object(forKey: key)
        guard let config = Self.read(raw, accountId: account) else { return nil }
        return JerkgramRetentionState(policy: config, defaults: defaults, raw: raw as? Data)
    }

    init(accountId: Int64, defaults: UserDefaults) {
        let key = Self.storageKey(accountId)
        self.defaults = defaults
        self.key = key
        self.accountId = accountId
        let config = Self.state(defaults, key: key, account: accountId)
        self.snapshot = Atomic(value: config)
        self.values = ValuePromise(config, ignoreRepeated: true)
    }

    public static let importKey = "jerkgram.retention.policies"

    public static func storageKey(_ account: Int64) -> String {
        return "jerkgram.retention.account.\(account)"
    }

    /// The archive, recovery and editor must all admit the same schema.
    public static func archived(_ bytes: Data, account: Int64) -> JerkgramRetentionConfiguration? {
        return Self.read(bytes, accountId: account)
    }

    public static func recoveryValue(_ policy: JerkgramRetentionConfiguration) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(policy) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    public static func recover(_ value: String, account: Int64) -> JerkgramRetentionConfiguration? {
        guard let policy = Self.archived(Data(value.utf8), account: account),
              let canonical = Self.recoveryValue(policy), canonical.utf8.elementsEqual(value.utf8) else { return nil }
        return policy
    }

    private static func read(_ object: Any?, accountId: Int64) -> JerkgramRetentionConfiguration? {
        guard let object else { return JerkgramRetentionConfiguration(accountPeerId: accountId) }
        guard let bytes = object as? Data,
              let policy = try? JSONDecoder().decode(JerkgramRetentionConfiguration.self, from: bytes),
              policy.schemaVersion == 1, policy.accountPeerId == accountId,
              Set(policy.chatOverrides.map(\.chatPeerId)).count == policy.chatOverrides.count,
              let stored = try? JSONSerialization.jsonObject(with: bytes) as? NSDictionary,
              let encoded = try? JSONEncoder().encode(policy),
              let current = try? JSONSerialization.jsonObject(with: encoded) as? NSDictionary else { return nil }
        // The only historical optional non-nil default is retainExcludedChats.
        var fields = stored as? [String: Any] ?? [:]
        if var account = fields["accountPolicy"] as? [String: Any], account["retainExcludedChats"] == nil {
            account["retainExcludedChats"] = false
            fields["accountPolicy"] = account
        }
        guard current.isEqual(to: fields) else { return nil }
        return policy
    }

    var state: JerkgramRetentionState? { self.snapshot.with { $0 } }
    public var current: JerkgramRetentionConfiguration? { self.state?.policy }
    public var changes: Signal<JerkgramRetentionConfiguration?, NoError> { self.values.get() |> map { $0?.policy } }
    public var confirmationNeeded: Bool { self.state?.confirmationNeeded ?? false }

    func stillAuthorized(_ state: JerkgramRetentionState) -> Bool {
        guard state.historyConfirmed || state.mediaConfirmed,
              let raw = state.rawPolicy, self.defaults.data(forKey: self.key) == raw else { return false }
        if self.defaults.data(forKey: Self.historyKey(self.accountId)) != state.historyProof { return false }
        if self.defaults.data(forKey: Self.mediaKey(self.accountId)) != state.mediaProof { return false }
        return self.state == state
    }

    var authorizedHistory: Signal<JerkgramRetentionConfiguration?, NoError> {
        self.values.get() |> map { state in
            guard let state, state.historyConfirmed, state.policy.hasFiniteHistory else { return nil }
            return state.policy
        }
    }

    /// Check once for each bounded Postbox page. An import can replace the policy
    /// before the main queue publishes a refresh to observers.
    func authorizedState(_ policy: JerkgramRetentionConfiguration) -> JerkgramRetentionState? {
        guard let state = self.state, state.historyConfirmed, state.policy == policy,
              let raw = state.rawPolicy, let proof = state.historyProof,
              self.defaults.data(forKey: self.key) == raw,
              self.defaults.data(forKey: Self.historyKey(self.accountId)) == proof else { return nil }
        return state
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        let state = Self.state(self.defaults, key: self.key, account: self.accountId)
        _ = self.snapshot.swap(state)
        self.values.set(state)
    }

    @discardableResult
    public func update(confirming selection: Confirmation? = nil, _ change: (inout JerkgramRetentionConfiguration) -> Void) -> Bool {
        precondition(Thread.isMainThread)
        guard var config = Self.read(self.defaults.object(forKey: self.key), accountId: self.accountId),
              config == self.current else {
            self.refresh()
            return false
        }
        change(&config)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(config), Self.read(bytes, accountId: self.accountId) == config else { return false }
        var proof: (key: String, bytes: Data)?
        switch selection {
        case .history:
            let key = Self.historyKey(self.accountId)
            if let stored = self.defaults.object(forKey: key) {
                guard let raw = stored as? Data,
                      let previous = jerkgramEditableObservation(JerkgramHistoryMaintenanceAuthorization.self, from: raw),
                      previous.accountPeerId == self.accountId else { return false }
            }
            guard let value = try? encoder.encode(JerkgramHistoryMaintenanceAuthorization(config)) else { return false }
            proof = (key, value)
        case .media:
            let key = Self.mediaKey(self.accountId)
            if let stored = self.defaults.object(forKey: key) {
                guard let raw = stored as? Data,
                      let previous = jerkgramEditableObservation(JerkgramMediaMaintenanceAuthorization.self, from: raw),
                      previous.accountPeerId == self.accountId else { return false }
            }
            guard let value = try? encoder.encode(JerkgramMediaMaintenanceAuthorization(config)) else { return false }
            proof = (key, value)
        case nil:
            break
        }
        self.defaults.set(bytes, forKey: self.key)
        guard self.defaults.data(forKey: self.key) == bytes else {
            self.refresh()
            return false
        }
        if let proof { self.defaults.set(proof.bytes, forKey: proof.key) }
        self.refresh()
        guard self.current == config else { return false }
        switch selection {
        case .history: return self.state?.historyConfirmed == true
        case .media: return self.state?.mediaConfirmed == true
        case nil: return true
        }
    }

    public func setRetainedChats(_ enabled: Bool) {
        self.update { $0.accountPolicy.retainExcludedChats = enabled }
    }
}

public enum JerkgramRetainedChatPolicy {
    public static func keep(excluded: Bool, wasMember: Bool, wasRetained: Bool, enabled: Bool) -> Bool {
        return excluded && (wasRetained || (wasMember && enabled))
    }
}
