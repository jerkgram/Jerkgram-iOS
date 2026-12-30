import Foundation
import Postbox
import SwiftSignalKit

public struct JerkgramAuthorRule: Hashable {
    public enum Action: String, Codable, Hashable {
        case mute
        case hide
    }

    public let authorId: PeerId
    public let chatId: PeerId?
    public let action: Action

    public init(authorId: PeerId, chatId: PeerId?, action: Action) {
        self.authorId = authorId
        self.chatId = chatId
        self.action = action
    }

    fileprivate func isValid(owner: PeerId) -> Bool {
        guard authorId.namespace == Namespaces.Peer.CloudUser, authorId != owner,
              authorId.id._internalGetInt64Value() > 0 else { return false }
        if let chatId {
            return JerkgramAuthorRules.supports(chatId) && chatId.id._internalGetInt64Value() > 0
        }
        return true
    }
}

public enum JerkgramAuthorRules {
    private static let key = applicationSpecificPreferencesKey(0x4a4c)

    public static func supports(_ chatId: PeerId) -> Bool {
        return chatId.namespace == Namespaces.Peer.CloudUser
            || chatId.namespace == Namespaces.Peer.CloudGroup
            || chatId.namespace == Namespaces.Peer.CloudChannel
    }

    // Only the actual sender is eligible. A forward attribution and a signature
    // are not evidence of who posted the message.
    public struct Snapshot: Equatable {
        private var global = Set<PeerId>()
        private var scoped = [PeerId: Set<PeerId>]()

        init(_ rules: Set<JerkgramAuthorRule>, action: JerkgramAuthorRule.Action) {
            for rule in rules where rule.action == action {
                if let chatId = rule.chatId {
                    scoped[chatId, default: []].insert(rule.authorId)
                } else {
                    global.insert(rule.authorId)
                }
            }
        }

        public func authors(in chatId: PeerId) -> Set<PeerId> {
            guard JerkgramAuthorRules.supports(chatId) else { return [] }
            guard let local = scoped[chatId] else { return global }
            return global.union(local)
        }

        public var isEmpty: Bool { return global.isEmpty && scoped.isEmpty }

        public func applies(to chatId: PeerId) -> Bool {
            return JerkgramAuthorRules.supports(chatId) && (!global.isEmpty || scoped[chatId] != nil)
        }

        public func matches(authorId: PeerId?, chatId: PeerId) -> Bool {
            guard let authorId, JerkgramAuthorRules.supports(chatId) else { return false }
            return global.contains(authorId) || scoped[chatId]?.contains(authorId) == true
        }
    }

    // One observer per Account, activated by the first list or chat. A new
    // subscriber waits for the real first read, never a placeholder empty set.
    static func hidden(postbox: Postbox, owner: PeerId) -> Signal<Snapshot, NoError> {
        return postbox.preferencesView(keys: [key])
        |> map { view in Snapshot(decode(view.values[key], owner: owner) ?? [], action: .hide) }
        |> distinctUntilChanged
    }

    public static func hidden(account: Account) -> Signal<Snapshot, NoError> {
        return account.jerkgramHiddenAuthors.get()
    }

    public static func hidden(account: Account, chatId: PeerId) -> Signal<Set<PeerId>, NoError> {
        guard supports(chatId) else { return .single([]) }
        return hidden(account: account) |> map { $0.authors(in: chatId) } |> distinctUntilChanged
    }

    // Explicit, required scope: a malformed/truncated entry must never silently
    // promote a chat exception to all chats. Zero is reserved for all chats.
    private struct Row: Codable {
        let author: Int64
        let scope: Int64
        let action: JerkgramAuthorRule.Action
        // Optional for existing v1 records. Only a new hide from chat gets a revision.
        let revision: UUID?
    }
    private struct Storage: Codable {
        let version: Int
        let owner: Int64
        let rows: [Row]
    }

    private static func unpack(_ raw: Int64) -> PeerId? {
        guard raw > 0, raw < (Int64(1) << 59), ((raw >> 32) & 7) <= 2 else { return nil }
        return PeerId(raw)
    }

    private static func decode(_ entry: PreferencesEntry?, owner: PeerId, onRevision: ((JerkgramAuthorRule, UUID) -> Void)? = nil) -> Set<JerkgramAuthorRule>? {
        guard let entry else { return [] }
        guard let storage = try? JSONDecoder().decode(Storage.self, from: entry.data),
              storage.version == 1, storage.owner == owner.toInt64() else { return nil }
        var result = Set<JerkgramAuthorRule>()
        for row in storage.rows {
            guard let author = unpack(row.author) else { return nil }
            let chatId = unpack(row.scope)
            guard row.scope == 0 || chatId != nil else { return nil }
            let rule = JerkgramAuthorRule(authorId: author, chatId: chatId, action: row.action)
            guard rule.isValid(owner: owner) else { return nil }
            guard result.insert(rule).inserted else { return nil }
            if let revision = row.revision { onRevision?(rule, revision) }
        }
        return result
    }

    public static func rules(account: Account) -> Signal<Set<JerkgramAuthorRule>, NoError> {
        let owner = account.peerId
        return account.postbox.preferencesView(keys: [key])
        |> map { view -> Set<JerkgramAuthorRule> in
            return decode(view.values[key], owner: owner) ?? []
        }
        |> distinctUntilChanged
    }

    public final class HideUndo {
        fileprivate weak var account: Account?
        fileprivate let chatId: PeerId
        fileprivate let rule: JerkgramAuthorRule
        fileprivate let revision = UUID()

        fileprivate init(account: Account, chatId: PeerId, rule: JerkgramAuthorRule) {
            self.account = account
            self.chatId = chatId
            self.rule = rule
        }
    }

    public enum Change {
        case failed
        case changedSinceHide
        case saved
        case stillApplies
        case hidden(HideUndo)
    }

    public static func update(account: Account, add: Set<JerkgramAuthorRule> = [], remove: Set<JerkgramAuthorRule> = []) -> Signal<Bool, NoError> {
        return apply(account: account, add: add, remove: remove)
        |> map { result in
            if case .saved = result { return true }
            return false
        }
    }

    public static func update(account: Account, rule: JerkgramAuthorRule, remove: Bool, in chatId: PeerId) -> Signal<Change, NoError> {
        guard supports(chatId), rule.chatId == nil || rule.chatId == chatId else { return .single(.failed) }
        return apply(account: account, add: remove ? [] : [rule], remove: remove ? [rule] : [], chatId: chatId)
    }

    public static func undo(account: Account, hide: HideUndo, in chatId: PeerId) -> Signal<Change, NoError> {
        guard hide.account === account, hide.chatId == chatId else { return .single(.failed) }
        return apply(account: account, add: [], remove: [hide.rule], chatId: chatId, undo: hide)
    }

    private static func apply(account: Account, add: Set<JerkgramAuthorRule>, remove: Set<JerkgramAuthorRule>, chatId: PeerId? = nil, undo: HideUndo? = nil) -> Signal<Change, NoError> {
        let owner = account.peerId
        let testing = account.testingEnvironment
        // Speculative writes must not escape through a preferences view on a failed commit.
        return account.postbox.personalImport(allowed: { true }) { transaction -> Change? in
            var revisions: [JerkgramAuthorRule: UUID] = [:]
            guard let state = transaction.getState() as? AuthorizedAccountState, state.peerId == owner,
                  state.isTestingEnvironment == testing,
                  add.isDisjoint(with: remove), add.allSatisfy({ $0.isValid(owner: owner) }),
                  remove.allSatisfy({ $0.isValid(owner: owner) }),
                  let current = decode(transaction.getPreferencesEntry(key: key), owner: owner, onRevision: { revisions[$0] = $1 }) else { return nil }
            // Check and remove in the same transaction. Re-adding an identical rule
            // must invalidate the previous Undo even if the set looks unchanged.
            if let undo, revisions[undo.rule] != undo.revision { return .changedSinceHide }
            let updated = current.subtracting(remove).union(add)
            var result = Change.saved
            if let chatId, let removed = remove.first, updated.contains(JerkgramAuthorRule(authorId: removed.authorId, chatId: removed.chatId == nil ? chatId : nil, action: removed.action)) {
                result = .stillApplies
            }
            if updated == current { return result }
            if let chatId, let rule = add.first, rule.action == .hide {
                let hide = HideUndo(account: account, chatId: chatId, rule: rule)
                revisions[rule] = hide.revision
                result = .hidden(hide)
            }
            let rows = updated.map { Row(author: $0.authorId.toInt64(), scope: $0.chatId?.toInt64() ?? 0, action: $0.action, revision: revisions[$0]) }
            guard let data = try? JSONEncoder().encode(Storage(version: 1, owner: owner.toInt64(), rows: rows)) else { return nil }
            let entry = PreferencesEntry(data: data)
            guard decode(entry, owner: owner) == updated else { return nil }
            transaction.setPreferencesEntry(key: key, value: entry)
            return result
        }
        |> map { $0 ?? .failed }
    }

    public static func snapshot(transaction: Transaction, owner: PeerId, action: JerkgramAuthorRule.Action) -> Snapshot {
        return Snapshot(decode(transaction.getPreferencesEntry(key: key), owner: owner) ?? [], action: action)
    }
}
