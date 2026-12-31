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
    let sharedRevision: JerkgramMaintenanceRevision?

    init(_ configuration: JerkgramRetentionConfiguration, sharedRevision: JerkgramMaintenanceRevision? = nil) {
        self.sharedRevision = sharedRevision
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
    let sharedRevision: JerkgramMaintenanceRevision?

    init(_ configuration: JerkgramRetentionConfiguration, sharedRevision: JerkgramMaintenanceRevision? = nil) {
        self.sharedRevision = sharedRevision
        self.accountPeerId = configuration.accountPeerId
        self.limit = configuration.accountPolicy.mediaByteLimit
        var chats: [String: JerkgramMediaByteLimit] = [:]
        for override in configuration.chatOverrides {
            if let limit = override.mediaByteLimit { chats[String(override.chatPeerId)] = limit }
        }
        self.chats = chats
    }
}

struct JerkgramMaintenanceRevision: Codable, Equatable {
    let profile: String
    let revision: UInt64
    let changeId: UUID?
}

/// No account identity, chat rules or approvals in the shared value. Separate
/// revisions prevent A's approval from reviving after B changes a limit back.
fileprivate struct JerkgramSharedRetention: Codable, Equatable {
    var accountPolicy: JerkgramRetentionPolicy
    var historyRevision: UInt64 = 0
    var mediaRevision: UInt64 = 0
    // A staged receipt may survive a process interruption or a refused
    // rollback. The same next revision from a later edit must not revive it.
    var historyChangeId: UUID?
    var mediaChangeId: UUID?

    mutating func replace(with policy: JerkgramRetentionPolicy) -> Bool {
        if self.accountPolicy.historyDuration != policy.historyDuration {
            guard self.historyRevision < .max else { return false }
            self.historyRevision += 1
            self.historyChangeId = UUID()
        }
        if self.accountPolicy.mediaByteLimit != policy.mediaByteLimit {
            guard self.mediaRevision < .max else { return false }
            self.mediaRevision += 1
            self.mediaChangeId = UUID()
        }
        self.accountPolicy = policy
        return true
    }
}

/// Keep both raw inputs. An absent personal document is valid even when a
/// shared policy is active, but replacing it with an unreadable value is not.
fileprivate struct JerkgramRetentionSource: Equatable {
    let account: Int64
    let prefix: String?
    var personal: Data?
    var shared: Data?

    var historyKey: String {
        (self.prefix ?? "") + JerkgramRetentionPreferences.historyKey(self.account)
    }
    var mediaKey: String {
        (self.prefix ?? "") + JerkgramRetentionPreferences.mediaKey(self.account)
    }

    func historyApproval(_ shared: JerkgramSharedRetention?) -> JerkgramMaintenanceRevision? {
        guard let prefix = self.prefix, let shared else { return nil }
        return JerkgramMaintenanceRevision(profile: prefix, revision: shared.historyRevision, changeId: shared.historyChangeId)
    }

    func mediaApproval(_ shared: JerkgramSharedRetention?) -> JerkgramMaintenanceRevision? {
        guard let prefix = self.prefix, let shared else { return nil }
        return JerkgramMaintenanceRevision(profile: prefix, revision: shared.mediaRevision, changeId: shared.mediaChangeId)
    }

    func matchesPersonal(_ raw: Any?, account: Int64) -> Bool {
        guard self.account == account else { return false }
        if let personal = self.personal { return raw as? Data == personal }
        return raw == nil
    }

    func isCurrent(in defaults: UserDefaults) -> Bool {
        guard JerkgramSettingsProfile.sharedPrefix(accountId: self.account, defaults: defaults) == self.prefix else { return false }
        if let prefix = self.prefix, defaults.data(forKey: prefix + "retention") != self.shared { return false }
        let key = JerkgramRetentionPreferences.storageKey(self.account)
        if let personal = self.personal { return defaults.data(forKey: key) == personal }
        return defaults.object(forKey: key) == nil
    }
}

/// An editor selection can have the same value as the default. Keep the two
/// independent Build203 confirmations in the published snapshot as well.
struct JerkgramRetentionState: Equatable {
    let policy: JerkgramRetentionConfiguration
    private let rules: [Int64: JerkgramChatRetentionOverride]
    let historyConfirmed: Bool
    let mediaConfirmed: Bool
    fileprivate let source: JerkgramRetentionSource
    fileprivate let personalPolicy: JerkgramRetentionPolicy
    fileprivate let shared: JerkgramSharedRetention?
    let historyProof: Data?
    let mediaProof: Data?

    fileprivate init(personal: JerkgramRetentionConfiguration, defaults: UserDefaults, source: JerkgramRetentionSource, shared: JerkgramSharedRetention?, reusing previous: Self?) {
        self.source = source
        self.personalPolicy = personal.accountPolicy
        self.shared = shared
        var policy = personal
        if let shared { policy.accountPolicy = shared.accountPolicy }
        self.policy = policy
        self.rules = previous?.rules ?? Dictionary(uniqueKeysWithValues: policy.chatOverrides.map { ($0.chatPeerId, $0) })
        let history = defaults.data(forKey: source.historyKey)
        let media = defaults.data(forKey: source.mediaKey)
        self.historyProof = history
        self.mediaProof = media
        let persisted = source.personal != nil || shared != nil
        let historyRevision = source.historyApproval(shared)
        let mediaRevision = source.mediaApproval(shared)
        if let previous, previous.historyProof == history, previous.policy.accountPolicy.historyDuration == policy.accountPolicy.historyDuration,
           previous.source.historyApproval(previous.shared) == historyRevision {
            self.historyConfirmed = previous.historyConfirmed
        } else if persisted, let history, let proof = jerkgramEditableObservation(JerkgramHistoryMaintenanceAuthorization.self, from: history) {
            self.historyConfirmed = proof == JerkgramHistoryMaintenanceAuthorization(policy, sharedRevision: historyRevision)
        } else {
            self.historyConfirmed = false
        }
        if let previous, previous.mediaProof == media, previous.policy.accountPolicy.mediaByteLimit == policy.accountPolicy.mediaByteLimit,
           previous.source.mediaApproval(previous.shared) == mediaRevision {
            self.mediaConfirmed = previous.mediaConfirmed
        } else if persisted, let media, let proof = jerkgramEditableObservation(JerkgramMediaMaintenanceAuthorization.self, from: media) {
            self.mediaConfirmed = proof == JerkgramMediaMaintenanceAuthorization(policy, sharedRevision: mediaRevision)
        } else {
            self.mediaConfirmed = false
        }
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

    fileprivate func isCurrent(in defaults: UserDefaults) -> Bool {
        self.source.isCurrent(in: defaults)
            && defaults.data(forKey: self.source.historyKey) == self.historyProof
            && defaults.data(forKey: self.source.mediaKey) == self.mediaProof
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

    private static func state(_ defaults: UserDefaults, key: String, account: Int64, reusing previous: JerkgramRetentionState? = nil) -> JerkgramRetentionState? {
        let raw = defaults.object(forKey: key)
        // Share the validated array and its index within this account only.
        // A missing value differs from a malformed value that fails a Data cast.
        let cached = previous?.source.matchesPersonal(raw, account: account) == true ? previous : nil
        let config: JerkgramRetentionConfiguration
        if let cached {
            config = JerkgramRetentionConfiguration(accountPeerId: account, accountPolicy: cached.personalPolicy, chatOverrides: cached.policy.chatOverrides)
        } else {
            guard let personal = Self.read(raw, accountId: account) else { return nil }
            config = personal
        }
        let prefix = JerkgramSettingsProfile.sharedPrefix(accountId: account, defaults: defaults)
        var source = JerkgramRetentionSource(account: account, prefix: prefix, personal: raw as? Data)
        var shared: JerkgramSharedRetention?
        if let prefix {
            guard let bytes = defaults.data(forKey: prefix + "retention"),
                  let value = jerkgramEditableObservation(JerkgramSharedRetention.self, from: bytes) else { return nil }
            source.shared = bytes
            shared = value
        }
        return JerkgramRetentionState(personal: config, defaults: defaults, source: source, shared: shared, reusing: cached)
    }

    public static func sharedSeed(accountId: Int64, defaults: UserDefaults, reusing preferences: JerkgramRetentionPreferences? = nil) -> Data? {
        guard accountId > 0 else { return nil }
        let raw = defaults.object(forKey: Self.storageKey(accountId))
        let policy: JerkgramRetentionPolicy
        if let preferences, preferences.defaults === defaults, let cached = preferences.state,
           cached.source.matchesPersonal(raw, account: accountId) {
            policy = cached.personalPolicy
        } else {
            guard let config = Self.read(raw, accountId: accountId) else { return nil }
            policy = config.accountPolicy
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(JerkgramSharedRetention(accountPolicy: policy))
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
        (state.historyConfirmed || state.mediaConfirmed) && state.source.account == self.accountId
            && state.isCurrent(in: self.defaults) && self.state == state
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
              state.source.isCurrent(in: self.defaults), let proof = state.historyProof,
              self.defaults.data(forKey: state.source.historyKey) == proof else { return nil }
        return state
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        // Most profile notifications concern other preferences. Do not decode
        // the complete personal chat map again on every unrelated switch.
        let previous = self.state
        if previous?.isCurrent(in: self.defaults) == true { return }
        let state = Self.state(self.defaults, key: self.key, account: self.accountId, reusing: previous)
        _ = self.snapshot.swap(state)
        self.values.set(state)
    }

    @discardableResult
    public func update(confirming selection: Confirmation? = nil, _ change: (inout JerkgramRetentionConfiguration) -> Void) -> Bool {
        precondition(Thread.isMainThread)
        guard let initial = self.state, initial.source.isCurrent(in: self.defaults) else {
            self.refresh()
            return false
        }
        var config = initial.policy
        change(&config)
        guard config.accountPeerId == self.accountId, config.schemaVersion == initial.policy.schemaVersion else { return false }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var target = initial.source
        var shared = initial.shared
        if var value = shared, value.accountPolicy != config.accountPolicy {
            guard value.replace(with: config.accountPolicy), let bytes = try? encoder.encode(value) else { return false }
            target.shared = bytes
            shared = value
        }
        // In shared mode edit only the owner's overrides. The personal
        // policy must reappear unchanged when the shared layer is removed.
        var personal = config
        if shared != nil { personal.accountPolicy = initial.personalPolicy }
        if shared == nil || config.chatOverrides != initial.policy.chatOverrides {
            guard let bytes = try? encoder.encode(personal), Self.read(bytes, accountId: self.accountId) == personal else { return false }
            target.personal = bytes
        }
        typealias Write = (key: String, previous: Data?, bytes: Data)
        var proof: Write?
        switch selection {
        case .history:
            let key = target.historyKey
            if let stored = self.defaults.object(forKey: key) {
                guard let raw = stored as? Data,
                      let previous = jerkgramEditableObservation(JerkgramHistoryMaintenanceAuthorization.self, from: raw),
                      previous.accountPeerId == self.accountId, previous.sharedRevision?.profile == target.prefix else { return false }
            }
            let authorization = JerkgramHistoryMaintenanceAuthorization(config, sharedRevision: target.historyApproval(shared))
            guard let value = try? encoder.encode(authorization) else { return false }
            proof = (key, initial.historyProof, value)
        case .media:
            let key = target.mediaKey
            if let stored = self.defaults.object(forKey: key) {
                guard let raw = stored as? Data,
                      let previous = jerkgramEditableObservation(JerkgramMediaMaintenanceAuthorization.self, from: raw),
                      previous.accountPeerId == self.accountId, previous.sharedRevision?.profile == target.prefix else { return false }
            }
            let authorization = JerkgramMediaMaintenanceAuthorization(config, sharedRevision: target.mediaApproval(shared))
            guard let value = try? encoder.encode(authorization) else { return false }
            proof = (key, initial.mediaProof, value)
        case nil:
            break
        }
        // Stage and verify the owner's receipt first. The shared policy is
        // the final write, so a refused receipt cannot change other accounts.
        guard initial == self.state, initial.isCurrent(in: self.defaults) else {
            self.refresh()
            return false
        }
        var written = initial.source
        var staged: [Write] = []
        func write(_ edit: Write) -> Bool {
            let current = self.defaults.object(forKey: edit.key)
            guard edit.previous.map({ (current as? Data) == $0 }) ?? (current == nil) else { return false }
            if edit.previous == edit.bytes { return true }
            self.defaults.set(edit.bytes, forKey: edit.key)
            staged.append(edit)
            return self.defaults.data(forKey: edit.key) == edit.bytes
        }
        func verified() -> Bool {
            written.isCurrent(in: self.defaults) && (proof.map { self.defaults.data(forKey: $0.key) == $0.bytes } ?? true)
        }
        func abort() -> Bool {
            // Synchronous defaults observers may have revoked an approval,
            // switched profiles or installed a different document mid-write.
            for edit in staged.reversed() where self.defaults.data(forKey: edit.key) == edit.bytes {
                if let previous = edit.previous {
                    self.defaults.set(previous, forKey: edit.key)
                } else {
                    self.defaults.removeObject(forKey: edit.key)
                }
            }
            self.refresh()
            return false
        }
        if let proof {
            guard write(proof), verified() else { return abort() }
        }
        if let bytes = target.personal, bytes != written.personal {
            guard write((self.key, written.personal, bytes)) else { return abort() }
            written.personal = bytes
            guard verified() else { return abort() }
        }
        if let prefix = target.prefix, let bytes = target.shared, bytes != written.shared {
            guard write((prefix + "retention", written.shared, bytes)) else { return abort() }
            written.shared = bytes
            guard verified() else { return abort() }
        }
        // The exact personal and shared bytes were just checked. Publish
        // their typed values without loading the complete document again.
        let committed = JerkgramRetentionState(personal: personal, defaults: self.defaults, source: target, shared: shared,
            reusing: target.personal == initial.source.personal ? initial : nil)
        switch selection {
        case .history: guard committed.historyConfirmed else { return abort() }
        case .media: guard committed.mediaConfirmed else { return abort() }
        case nil: break
        }
        _ = self.snapshot.swap(committed)
        self.values.set(committed)
        if let prefix = target.prefix, target.shared != initial.source.shared {
            // A synchronous local subscriber can revoke consent before the
            // other accounts are notified. Never undo a superseding policy.
            guard verified() else {
                if self.defaults.data(forKey: prefix + "retention") == target.shared { return abort() }
                self.refresh()
                return false
            }
            JerkgramSettingsProfile.didChange(defaults: self.defaults)
        }
        return committed.isCurrent(in: self.defaults) && self.state == committed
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
