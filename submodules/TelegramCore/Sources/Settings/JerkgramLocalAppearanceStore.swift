import Foundation
import Postbox
import SwiftSignalKit

public struct JerkgramLocalAppearanceRenderToken: Equatable {
    public let revision: Int64
    public let generation: Int64
    public let expiredAt: Int32
}

public struct JerkgramLocalAppearanceSnapshot: Equatable {
    public var settings: JerkgramLocalAppearanceSettings
    public var ownUser: TelegramUser?
    public var masterEnabled = false
    public var emojiUnlocked: Bool { eligible && masterEnabled && settings.emojiEnabled }
    public var colorsUnlocked: Bool { eligible && masterEnabled && settings.colorsEnabled }
    public var active: Bool
    public var storageReadable: Bool = false
    public var activityGeneration: Int64 = 0
    public var expiredAt: Int32 = 0
    public var appearanceUser: TelegramUser?
    public var appearanceUserWithoutEmoji: TelegramUser?
    public var eligible: Bool { active && storageReadable && ownUser?.id.toInt64() == settings.peer && ownUser?.botInfo == nil && ownUser != nil }
    public var renderToken: JerkgramLocalAppearanceRenderToken? {
        guard eligible, masterEnabled, settings.emojiEnabled || settings.colorsEnabled else { return nil }
        return JerkgramLocalAppearanceRenderToken(revision: settings.revision, generation: activityGeneration, expiredAt: expiredAt)
    }
}

// One store per AccountContext. Personal values always come from this account's
// Postbox. A shared profile only projects its switch values on that snapshot.
public final class JerkgramLocalAppearanceStore {
    private typealias Switches = JerkgramSettingsProfile.Appearance
    private let preferenceId: Int64
    private var profileObservation: JerkgramSettingsProfile.Observation?
    private var personal = Switches(emoji: false, colors: false)
    private var profilePrefix: String?
    private let postbox: Postbox
    private let owner: Int64
    private let peerId: PeerId
    private let testing: Bool
    private let clock: () -> Double
    private let value: Atomic<JerkgramLocalAppearanceSnapshot>
    private let promise: ValuePromise<JerkgramLocalAppearanceSnapshot>
    private let observation = MetaDisposable()
    private let master = MetaDisposable()
    private var expiry: SwiftSignalKit.Timer?
    // 0x4a470004 was used independently by the original appearance store
    // and early Foundation import receipts. Never replace a legacy value.
    static let legacyKey = storageKey(0x4a470004)
    static let key = storageKey(0x4a470005)
    static let receiptKey = storageKey(0x4a470006)

    private static func storageKey(_ id: Int32) -> ValueBoxKey {
        let key = ValueBoxKey(length: 4)
        key.setInt32(0, value: id)
        return key
    }

    static func decode(_ entry: PreferencesEntry, owner: Int64, peer: Int64, testing: Bool) -> JerkgramLocalAppearanceSettings? {
        guard let value = entry.get(JerkgramLocalAppearanceSettings.self), value.isValid,
              value.owner == owner, value.peer == peer, value.testing == testing,
              PreferencesEntry(value) == entry else { return nil }
        return value
    }

    static func read(current: PreferencesEntry?, legacy: PreferencesEntry?, owner: Int64, peer: Int64, testing: Bool) -> JerkgramLocalAppearanceSettings? {
        if let current { return decode(current, owner: owner, peer: peer, testing: testing) }
        if let legacy {
            if let value = decode(legacy, owner: owner, peer: peer, testing: testing) { return value }
            guard case .committed = PersonalImportReceipt.read(legacy, recordId: owner, peer: peer) else { return nil }
        }
        return JerkgramLocalAppearanceSettings(owner: owner, peer: peer, testing: testing)
    }

    public var snapshot: JerkgramLocalAppearanceSnapshot { value.with { $0 } }
    public var updates: Signal<JerkgramLocalAppearanceSnapshot, NoError> { promise.get() }

    public init(account: Account, clock: @escaping () -> Double = { Date().timeIntervalSince1970 }) {
        self.preferenceId = account.jerkgramOptions.accountId
        self.clock = clock
        self.postbox = account.postbox; self.owner = account.id.int64
        self.peerId = account.peerId; self.testing = account.testingEnvironment
        let initial = JerkgramLocalAppearanceSnapshot(settings: JerkgramLocalAppearanceSettings(owner: account.id.int64, peer: account.peerId.toInt64(), testing: account.testingEnvironment), ownUser: nil, active: false)
        self.value = Atomic(value: initial); self.promise = ValuePromise(initial, ignoreRepeated: true)
        if self.preferenceId > 0 {
            self.profileObservation = JerkgramSettingsProfile.observe(.appearance) { [weak self] in
                guard let self else { return }
                var next = self.snapshot
                self.projectSwitches(&next)
                if next != self.snapshot { self.publish(next) }
            }
        }
        self.master.set((account.jerkgramOptions.changes
        |> map { $0.contains(.localPremium) }
        |> distinctUntilChanged
        |> deliverOnMainQueue).start(next: { [weak self] enabled in
            guard let self else { return }
            var next = self.snapshot
            guard next.masterEnabled != enabled else { return }
            next.masterEnabled = enabled
            guard next.activityGeneration < Int64.max else { return }
            next.activityGeneration += 1
            self.publish(next)
        }))
        self.observation.set((combineLatest(
            account.postbox.preferencesView(keys: [Self.key, Self.legacyKey]),
            TelegramEngine(account: account).data.subscribe(TelegramEngine.EngineData.Item.Peer.Peer(id: account.peerId))
        ) |> deliverOnMainQueue).start(next: { [weak self] preferences, peer in
            guard let self else { return }
            var next = self.snapshot
            let stored = Self.read(current: preferences.values[Self.key], legacy: preferences.values[Self.legacyKey],
                owner: self.owner, peer: self.peerId.toInt64(), testing: self.testing)
            next.storageReadable = stored != nil
            if let stored {
                self.personal = Switches(emoji: stored.emojiEnabled, colors: stored.colorsEnabled)
                next.settings = stored
                self.projectSwitches(&next)
            }
            if case let .user(user)? = peer { next.ownUser = user } else { next.ownUser = nil }
            self.publish(next)
        }))
    }

    private func projectSwitches(_ next: inout JerkgramLocalAppearanceSnapshot) {
        let current = self.snapshot
        let prefix = JerkgramSettingsProfile.sharedPrefix(accountId: self.preferenceId)
        let flags: Switches
        if let prefix {
            flags = Switches.read(prefix) ?? Switches(emoji: false, colors: false)
        } else {
            flags = self.personal
        }
        if prefix != self.profilePrefix || current.settings.emojiEnabled != flags.emoji || current.settings.colorsEnabled != flags.colors {
            guard next.activityGeneration < Int64.max else { next.active = false; return }
            next.activityGeneration += 1
        }
        self.profilePrefix = prefix
        next.settings.emojiEnabled = flags.emoji
        next.settings.colorsEnabled = flags.colors
    }

    public func setActive(_ active: Bool) {
        precondition(Thread.isMainThread)
        var next = snapshot
        guard next.active != active else { return }
        next.active = active
        if next.activityGeneration < Int64.max { next.activityGeneration += 1 } else { next.active = false }
        publish(next)
    }

    private func publish(_ update: JerkgramLocalAppearanceSnapshot) {
        precondition(Thread.isMainThread)
        var next = update
        if next.eligible != snapshot.eligible, next.activityGeneration == snapshot.activityGeneration {
            if next.activityGeneration < Int64.max { next.activityGeneration += 1 } else { next.active = false }
        }
        next.appearanceUser = nil; next.appearanceUserWithoutEmoji = nil
        if next.eligible, next.masterEnabled, var user = next.ownUser {
            if next.settings.colorsEnabled {
                if let color = next.settings.nameColor.map({ PeerNameColor(rawValue: $0) }) { user = user.withUpdatedNameColor(.preset(color)) }
                user = user.withUpdatedProfileColor(next.settings.profileColor.map({ PeerNameColor(rawValue: $0) }))
                user = user.withUpdatedBackgroundEmojiId(next.settings.replyEmoji)
                user = user.withUpdatedProfileBackgroundEmojiId(next.settings.profileEmoji)
            }
            next.appearanceUserWithoutEmoji = user
            if next.settings.emojiEnabled, let fileId = next.settings.emojiFileId {
                user = user.withUpdatedEmojiStatus(PeerEmojiStatus(content: .emoji(fileId: fileId), expirationDate: next.settings.emojiExpiration))
            }
            next.appearanceUser = user
        }
        let _ = value.modify { _ in next }; promise.set(next)
        expiry?.invalidate(); expiry = nil
        if next.eligible, next.masterEnabled, next.settings.emojiEnabled,
            let expiration = next.settings.emojiExpiration,
            Double(expiration) > clock() {
            let timer = SwiftSignalKit.Timer(timeout: max(0.01, Double(expiration) - clock()), repeat: false, completion: { [weak self] in
                guard let self else { return }
                // Expiry is presentation-only; retain the user's other choices.
                var next = self.snapshot
                guard next.eligible, next.settings.emojiExpiration == expiration else { return }
                next.expiredAt = expiration
                self.publish(next)
            }, queue: Queue.mainQueue())
            expiry = timer; timer.start()
        }
    }

    // Capture UI values on main. Apply only changed fields against the
    // latest authorized row on the Postbox queue. A view is published after
    // checked commit, so a failed write cannot appear saved.
    public func update(expectedGeneration: Int64? = nil, completion: ((Bool) -> Void)? = nil,
                       _ transform: (inout JerkgramLocalAppearanceSettings) -> Void) {
        precondition(Thread.isMainThread)
        let state = self.snapshot
        guard state.eligible, state.masterEnabled, expectedGeneration.map({ $0 == state.activityGeneration }) ?? true else {
            completion?(false)
            return
        }
        var copy = state.settings
        transform(&copy)
        let shared = self.profilePrefix
        let before = Switches(emoji: state.settings.emojiEnabled, colors: state.settings.colorsEnabled)
        let after = Switches(emoji: copy.emojiEnabled, colors: copy.colorsEnabled)
        let updatingSwitches = shared != nil && before != after
        if updatingSwitches {
            copy.emojiEnabled = before.emoji
            copy.colorsEnabled = before.colors
            // A single action must never partially commit across two stores.
            guard copy == state.settings else { completion?(false); return }
        }
        let target = copy
        let owner = self.owner
        let peer = self.peerId
        let testing = self.testing
        let allowed: () -> Bool = { [weak self] in
            guard let current = self?.snapshot, current.eligible, current.masterEnabled else { return false }
            return current.activityGeneration == state.activityGeneration
        }
        let result = self.postbox.personalImport(allowed: allowed) { transaction -> Bool? in
            guard let auth = transaction.getState() as? AuthorizedAccountState, auth.peerId == peer,
                  auth.isTestingEnvironment == testing, let user = transaction.getPeer(peer) as? TelegramUser,
                  user.botInfo == nil, let stored = Self.read(current: transaction.getPreferencesEntry(key: Self.key),
                    legacy: transaction.getPreferencesEntry(key: Self.legacyKey), owner: owner, peer: peer.toInt64(), testing: testing),
                  let changed = stored.applying(target, replacing: state.settings),
                  let entry = PreferencesEntry(changed) else { return nil }
            if stored != changed {
                transaction.setPreferencesEntry(key: Self.key, value: entry)
                guard transaction.getPreferencesEntry(key: Self.key) == entry else { return nil }
            }
            return true
        }
        let _ = (result |> deliverOnMainQueue).startStandalone(next: { value in
            guard value == true else { completion?(false); return }
            if updatingSwitches, let shared {
                let saved = allowed() && after.replace(before, prefix: shared)
                completion?(saved)
            } else {
                completion?(true)
            }
        })
    }

    public func project(_ peer: EnginePeer?, snapshot state: JerkgramLocalAppearanceSnapshot? = nil, now: Int32? = nil) -> EnginePeer? {
        guard case let .user(user)? = peer else { return peer }
        let current = snapshot
        let state = state ?? current
        guard current.eligible, state.activityGeneration == current.activityGeneration,
            state.settings.revision == current.settings.revision else { return peer }
        guard state.renderToken != nil else { return peer }
        guard state.settings.permits(recordId: owner, ownPeerId: peerId.toInt64(), testing: testing,
            active: state.active, ownIsBot: state.ownUser.map { $0.botInfo != nil }, displayedPeerId: user.id.toInt64(), displayedIsBot: user.botInfo != nil) else { return peer }
        let timestamp = now ?? Int32(clamping: Int64(clock()))
        guard let result = state.settings.currentEmoji(at: timestamp) == nil ? current.appearanceUserWithoutEmoji : current.appearanceUser else { return peer }
        return .user(result)
    }

    public func projectPeer(_ peer: Peer?) -> Peer? {
        guard let peer, peer.id == peerId else { return peer }
        return project(EnginePeer(peer))?._asPeer()
    }

    public func projectMessage(_ message: EngineRawMessage) -> EngineRawMessage {
        let state = snapshot
        guard state.renderToken != nil,
            let user = (message.peers[peerId] as? TelegramUser) ?? (message.author as? TelegramUser),
            case let .user(projected)? = project(.user(user), snapshot: state), projected != user else { return message }
        var peers = message.peers
        peers[peerId] = projected
        let result = message.withUpdatedPeers(peers)
        return message.author?.id == peerId ? result.withUpdatedAuthor(projected) : result
    }

    deinit {
        expiry?.invalidate()
        observation.dispose()
        master.dispose()
    }
}
