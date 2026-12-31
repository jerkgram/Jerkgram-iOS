import Foundation
import Postbox

/// Reading mentions marks them pending until the server confirms (`ManagedConsumePersonalMessagesActions`); a pending
/// mention is no unseen one any more (`messageCounterKinds`), so it stops counting at the read.
func markMentionsSeenInteractively(transaction: Transaction, ids: [MessageId]) {
    for id in ids {
        if let message = transaction.getMessage(id) {
            var consume = false
            inner: for attribute in message.attributes {
                if let attribute = attribute as? ConsumablePersonalMentionMessageAttribute, !attribute.consumed, !attribute.pending {
                    consume = true
                    break inner
                }
            }
            if consume {
                transaction.updateMessage(id, update: { currentMessage in
                    var attributes = currentMessage.attributes
                    loop: for j in 0 ..< attributes.count {
                        if let attribute = attributes[j] as? ConsumablePersonalMentionMessageAttribute {
                            attributes[j] = ConsumablePersonalMentionMessageAttribute(consumed: attribute.consumed, pending: true)
                            break loop
                        }
                    }
                    return .update(StoreMessage(id: currentMessage.id, customStableId: nil, globallyUniqueId: currentMessage.globallyUniqueId, groupingKey: currentMessage.groupingKey, threadId: currentMessage.threadId, timestamp: currentMessage.timestamp, flags: StoreMessageFlags(currentMessage.flags), tags: currentMessage.tags, globalTags: currentMessage.globalTags, localTags: currentMessage.localTags, forwardInfo: currentMessage.forwardInfo.flatMap(StoreMessageForwardInfo.init), authorId: currentMessage.author?.id, text: currentMessage.text, attributes: attributes, media: currentMessage.media))
                })

                transaction.setPendingMessageAction(type: .consumeUnseenPersonalMessage, id: id, action: ConsumePersonalMessageAction())
            }
        }
    }
}

/// A local read-all of `kind` in a chat (`threadId` nil) or a thread: its key is zero, unconfirmed until the server
/// acknowledges the read (`confirmMessageCounterReadAll`, with the version returned, which the queued operation
/// carries; read it after every other counter change of the transaction). A chat's read-all reads its threads' too; a
/// thread's moves the chat's count by an amount only the server knows, so the chat's key is unconfirmed. Nil when the
/// chat or thread keeps no key of the kind.
func zeroMessageCounterForReadAll(transaction: Transaction, peerId: PeerId, threadId: Int64?, kind: MessageCounterKind) -> Int32? {
    if threadId != nil && serverMessageCounterKinds(transaction: transaction, peerId: peerId, threadId: nil).contains(kind) {
        // Any thread's read-all (an ordinary reply thread's too, whose own key does not exist) moves the chat's count.
        transaction.setMessageCounterConfirmed(MessageCounterKey(peerId: peerId, threadId: nil, kind: kind), confirmed: false)
    }
    guard serverMessageCounterKinds(transaction: transaction, peerId: peerId, threadId: threadId).contains(kind) else {
        return nil
    }
    let key = MessageCounterKey(peerId: peerId, threadId: threadId, kind: kind)
    zeroMessageCounter(transaction: transaction, key: key)
    if threadId == nil {
        for other in transaction.getMessageCounterKeys(peerId: peerId) where other.kind == kind && other.threadId != nil {
            zeroMessageCounter(transaction: transaction, key: other)
        }
    }
    return transaction.getMessageCounterVersion(key)
}

/// Zero and unconfirmed. A key already so is left as it is: a repeated read-all keeps the version the queued one
/// carries (a reset moves it even when nothing changes).
private func zeroMessageCounter(transaction: Transaction, key: MessageCounterKey) {
    if transaction.getMessageCounterStats(key) == MessageCounterStats(count: 0, knownMembers: 0, lowest: nil, confirmed: false) && transaction.getMessageCounterHoles(key).isEmpty {
        return
    }
    transaction.resetMessageCounter(key, holeUpperBound: 0, count: 0, confirmed: false, answerMessageIds: [])
}

/// Whether a read-all of `kind` goes to the server, decided before it reads or zeroes anything: the key counted some, or was
/// unconfirmed (it may count some), or no answer has set it (nothing is known). A kind the chat or thread keeps no key of
/// is not sent (secret chats, an ordinary reply thread). It was sent only while the tag summary counted, so a chat whose
/// every unseen message was stored never sent it.
private func messageCounterReadAllIsSent(transaction: Transaction, peerId: PeerId, threadId: Int64?, kind: MessageCounterKind) -> Bool {
    guard serverMessageCounterKinds(transaction: transaction, peerId: peerId, threadId: threadId).contains(kind) else {
        return false
    }
    guard let stats = transaction.getMessageCounterStats(MessageCounterKey(peerId: peerId, threadId: threadId, kind: kind)) else {
        return true
    }
    return stats.count > 0 || !stats.confirmed
}

/// The stored messages a read-all of `kind` reads here, decided before it reads anything: the key's known members (a
/// topic's own key; an ordinary reply thread's from the chat's, by thread). A member the key does not know yet (inside a
/// hole) keeps its unseen attribute until the chat shows it, which reads it as any other.
private func messageCounterReadAllStoredIds(transaction: Transaction, peerId: PeerId, threadId: Int64?, kind: MessageCounterKind) -> Set<MessageId> {
    let key: MessageCounterKey
    var threadFilter: Int64?
    if let threadId, serverMessageCounterKinds(transaction: transaction, peerId: peerId, threadId: threadId).contains(kind) {
        key = MessageCounterKey(peerId: peerId, threadId: threadId, kind: kind)
    } else {
        key = MessageCounterKey(peerId: peerId, threadId: nil, kind: kind)
        threadFilter = threadId
    }
    var result = Set<MessageId>()
    for id in transaction.getMessageCounterMembers(key, from: Int32.min, limit: 0) {
        let messageId = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: id)
        guard let message = transaction.getMessage(messageId) else {
            continue
        }
        if let threadFilter, message.threadId != threadFilter {
            continue
        }
        result.insert(messageId)
    }
    return result
}

/// The `maxId` a queued read-all carries: the chat's newest stored cloud message (a later read-all with a newer one
/// replaces it).
private func messageCounterReadAllMaxId(transaction: Transaction, peerId: PeerId) -> MessageId.Id {
    return transaction.getTopPeerMessageIndex(peerId: peerId, namespace: Namespaces.Message.Cloud)?.id.id ?? 0
}

/// The server acknowledged a read-all: its key is confirmed if nothing moved it since (its version is the one the
/// read left). An operation queued before counters carries no version and confirms nothing.
/// A read of `id` here acknowledged by the server (`readMessageContents`): the keys of its chat and of its thread move
/// their version (`touchMessageCounter`), of every kind, as a read of contents clears the message's mentions, reactions
/// and votes alike on the server; so an answer the server gave before it had the read, written after the
/// acknowledgement ended the pending-read guard, takes nothing and the key is asked again (unread counters plan 3: a
/// race the counters world found).
/// The clear's window is noted too (`messageCounterClearWindow`).
func acknowledgeMessageCounterRead(transaction: Transaction, id: MessageId) {
    let threadId = transaction.getMessage(id)?.threadId
    let now = messageCounterClearClock()
    for key in transaction.getMessageCounterKeys(peerId: id.peerId) where key.threadId == nil || key.threadId == threadId {
        transaction.touchMessageCounter(key)
        transaction.noteMessageCounterClear(key, at: now)
    }
}

func confirmMessageCounterReadAll(transaction: Transaction, key: MessageCounterKey, version: Int32?) {
    if let version, transaction.getMessageCounterVersion(key) == version {
        transaction.setMessageCounterConfirmed(key, confirmed: true)
    }
    // As a message's read acknowledged: an answer taken before the server read all is raced, of this key and of the keys
    // its local read moved (`zeroMessageCounterForReadAll`): a thread's read-all left the chat's key unconfirmed, a
    // chat's zeroed its threads' keys. Otherwise the chat's equal pre-read count confirmed it (plan 3's final review).
    // Each is a clear (`messageCounterClearWindow`).
    let now = messageCounterClearClock()
    transaction.touchMessageCounter(key)
    transaction.noteMessageCounterClear(key, at: now)
    for other in transaction.getMessageCounterKeys(peerId: key.peerId) where other != key && other.kind == key.kind && (key.threadId == nil || other.threadId == nil) {
        transaction.touchMessageCounter(other)
        transaction.noteMessageCounterClear(other, at: now)
    }
}

/// How long after a clear (a read-all's commit, a read's acknowledgement: the server changed the key without an update the
/// client will see) a change of the key cannot be told from one made before the clear: an update made before it and
/// delivered after counts again. A key moved within the window is forgotten instead (`forgetMessageCountersMovedAfterClears`;
/// unread counters, "confirmed means exact", D5 and D6 at clears; the owner, 2026-11-14: 30 s).
let messageCounterClearWindow: Double = 30.0

/// The clear window's clock: the system uptime, monotonic. Tests replace it.
nonisolated(unsafe) var messageCounterClearClock: () -> Double = { ProcessInfo.processInfo.systemUptime }

/// The keys cleared within the window that a replay moved are forgotten (asked again) instead of left confirmed.
func forgetMessageCountersMovedAfterClears(transaction: Transaction) {
    let since = messageCounterClearClock() - messageCounterClearWindow
    for key in transaction.takeMessageCounterKeysMovedAfterClear(since: since) {
        forgetMessageCounter(transaction: transaction, key: key, reason: .afterClear)
    }
}

/// Owned by one refresh. Both snapshots and reads between them are confined
/// to the Postbox queue. A counter or ACK alone cannot tell which events
/// in a mixed response the user actually saw.
final class ReactionRefreshSnapshot: MessageReactionReadObserver {
    typealias Event = ReactionsMessageAttribute.RecentPeer
    let mark: Int64
    let inspectedRows: Bool
    let reactionMessageIds: Set<MessageId>
    private(set) var recent: [MessageId: [Event]] = [:]
    private var pendingViews = Set<MessageId>()
    private let readThrough: [Int64?: Int32]
    private(set) var observed: [MessageId: Set<Event>] = [:]
    private(set) var deferred = Set<MessageId>()

    init(transaction: Transaction, peerId: PeerId, messageIds: [MessageId]) {
        self.mark = transaction.messageCounterChangeMark()
        self.reactionMessageIds = Set(messageIds)
        let chat = MessageCounterKey(peerId: peerId, threadId: nil, kind: .reaction)
        let hasViews = (transaction.getPendingMessageActionsSummary(peerId: peerId, type: .readReactionOrPollVote, namespace: Namespaces.Message.Cloud) ?? 0) > 0
        // A pending operation may have been acknowledged by the time the
        // answer arrives. Keep its exact scope, including the upper bound.
        var limits: [Int64?: Int32] = [:]
        transaction.operationLogEnumerateEntries(peerId: peerId, tag: OperationLogTags.SynchronizeMarkAllUnseenReactions, { entry in
            if let read = entry.contents as? SynchronizeMarkAllUnseenReactionsOperation {
                limits[read.threadId] = max(limits[read.threadId] ?? Int32.min, read.maxId)
            }
            return true
        })
        self.readThrough = limits
        let stats = transaction.getMessageCounterStats(chat)
        self.inspectedRows = hasViews || !limits.isEmpty || stats?.confirmed != true || stats?.count != 0
        transaction.observeReactionReads(self)
        guard self.inspectedRows else { return }
        for id in self.reactionMessageIds where id.peerId == peerId && id.namespace == Namespaces.Message.Cloud {
            let view = hasViews ? transaction.getPendingMessageAction(type: .readReactionOrPollVote, id: id) : nil
            let overlap = limits.isEmpty ? nil : transaction.overlappingReactionView(id: id)
            if let action = (view ?? overlap) as? ReadReactionAction {
                self.pendingViews.insert(id)
                if action.exceededLimit {
                    self.deferred.insert(id)
                    continue
                }
                if !action.readEvents.isEmpty { self.observed[id] = Set(action.readEvents) }
            }
            guard let attributes = transaction.storedMessageAttributes(id) else { continue }
            for case let reactions as ReactionsMessageAttribute in attributes where !reactions.isTags && !reactions.recentPeers.isEmpty {
                self.recent[id] = reactions.recentPeers
                break
            }
        }
    }

    func hadPendingReadAll(_ id: MessageId, threadId: Int64?) -> Bool {
        // A pending view has its own evidence. Its row can contain a
        // newer event kept temporarily seen *after* a chat-wide read.
        if self.pendingViews.contains(id) { return false }
        return id.id <= (self.readThrough[nil] ?? Int32.min)
            || id.id <= (self.readThrough[threadId] ?? Int32.min)
    }

    func didReadReactions(id: MessageId, attribute: MessageAttribute) {
        guard !self.deferred.contains(id),
              let reactions = attribute as? ReactionsMessageAttribute, !reactions.isTags else { return }
        for event in reactions.recentPeers where event.isUnseen && (event.timestamp ?? 0) > 0 {
            if self.observed[id, default: []].insert(event).inserted, (self.observed[id]?.count ?? 0) > ReadReactionAction.eventLimit {
                // An unusually long request on a busy row must not retain
                // unbounded history. Only defer this row until the next RPC.
                self.observed[id] = nil
                self.deferred.insert(id)
                return
            }
        }
    }
}

private func enumerateCoveringReactionReads(transaction: Transaction, id: MessageId, threadId: @autoclosure () -> Int64?, visit: (Int32) -> Bool) {
    var topic: Int64??
    transaction.operationLogEnumerateEntries(peerId: id.peerId, tag: OperationLogTags.SynchronizeMarkAllUnseenReactions, { entry in
        guard let read = entry.contents as? SynchronizeMarkAllUnseenReactionsOperation, id.id <= read.maxId else { return true }
        if let scope = read.threadId {
            if topic == nil { topic = .some(threadId()) }
            guard topic == .some(scope) else { return true }
        }
        return visit(entry.tagLocalIndex)
    })
}

private func queuedReactionReadCovers(transaction: Transaction, id: MessageId, threadId: @autoclosure () -> Int64?) -> Bool {
    var pending = false
    enumerateCoveringReactionReads(transaction: transaction, id: id, threadId: threadId()) { _ in
        pending = true
        return false
    }
    return pending
}

/// During a pending single view the storage layer temporarily marks all
/// incoming siblings seen. If the single ACK arrives first, a queued read-all
/// must not take these bits as evidence that the user read every sibling.
func finishReactionView(transaction: Transaction, id: MessageId) {
    var indices: [Int32] = []
    enumerateCoveringReactionReads(transaction: transaction, id: id, threadId: transaction.getMessage(id)?.threadId) { index in
        indices.append(index)
        return true
    }
    if !indices.isEmpty, let action = transaction.getPendingMessageAction(type: .readReactionOrPollVote, id: id) as? ReadReactionAction {
        transaction.keepReactionView(id: id, action: action, tag: OperationLogTags.SynchronizeMarkAllUnseenReactions, indices: indices)
    }
    transaction.setPendingMessageAction(type: .readReactionOrPollVote, id: id, action: nil)
}

/// Both interactive hooks can process the same input batch. The second
/// sees an already-read row. It and a poll-only read must not replace the
/// actual events captured by the first hook or restart a duplicate action.
func enqueueReactionRead(transaction: Transaction, id: MessageId, reading attribute: ReactionsMessageAttribute?) {
    let pending = transaction.getPendingMessageAction(type: .readReactionOrPollVote, id: id) as? ReadReactionAction
    if let pending, pending.exceededLimit || attribute?.hasUnseen != true { return }
    // When read-all came first, keep the already-seen events from that
    // scope too. Once this view is queued the row is no longer evidence.
    let evidence = pending ?? (transaction.overlappingReactionView(id: id) as? ReadReactionAction)
    let afterReadAll = evidence == nil && attribute?.recentPeers.contains(where: { !$0.isUnseen }) == true
        && queuedReactionReadCovers(transaction: transaction, id: id, threadId: transaction.getMessage(id)?.threadId)
    let action = ReadReactionAction(reading: attribute, merging: evidence, afterReadAll: afterReadAll)
    if let pending, action.isEqual(to: pending) { return }
    transaction.setPendingMessageAction(type: .readReactionOrPollVote, id: id, action: action)
}

/// A refresh may have left before a read, or arrive while a read-all is
/// queued. Keep only the reads of those exact events. A fresh reaction on
/// the same message must still move the counter, even in the same response.
func reactionsAfterLocalRead(transaction: Transaction, id: MessageId, threadId: Int64?, previous: ReactionsMessageAttribute, updated: ReactionsMessageAttribute, refresh: ReactionRefreshSnapshot? = nil) -> ReactionsMessageAttribute {
    guard !previous.isTags, !updated.isTags else { return updated }
    let original = refresh?.recent[id]
    let observed = refresh?.observed[id]
    guard !previous.recentPeers.isEmpty || original != nil || observed != nil else { return updated }
    let hasUnread = updated.hasUnseen
    guard hasUnread || (refresh != nil && previous.hasUnseen) else { return updated }
    let raced: Bool
    if previous.hasUnseen, let refresh, !refresh.inspectedRows, transaction.messageCounterChangeMark() != refresh.mark {
        let chat = MessageCounterKey(peerId: id.peerId, threadId: nil, kind: .reaction)
        let topic = MessageCounterKey(peerId: id.peerId, threadId: threadId, kind: .reaction)
        let key = threadId != nil && transaction.getMessageCounterStats(topic) != nil ? topic : chat
        raced = transaction.messageCounterChanged(key, since: refresh.mark)
    } else {
        raced = false
    }
    // The counter spans several messages. An ACK for a neighbour must
    // not block a real removal here. Conversely a push can replace an
    // unread event without changing the count. Protect only new events
    // in this row, including a tie or a stale empty refresh.
    var before: Set<ReactionsMessageAttribute.RecentPeer>?
    if (raced || refresh?.inspectedRows == true) && previous.hasUnseen && previous.recentPeers != original {
        before = Set(original ?? [])
        let incoming = Set(updated.recentPeers)
        let latest = incoming.lazy.filter(\.isUnseen).compactMap(\.timestamp).max() ?? 0
        for event in previous.recentPeers where event.isUnseen && before?.contains(event) != true && !incoming.contains(event) {
            if let date = event.timestamp, date > 0 && date >= latest { return previous }
        }
    }
    guard hasUnread else { return updated }
    let existing = Set(previous.recentPeers)
    var recent = updated.recentPeers
    var changed = false
    var superseded = false
    var pending: Bool?
    for i in recent.indices where recent[i].isUnseen {
        guard let date = recent[i].timestamp, date > 0, !existing.contains(recent[i]) else { continue }
        var read = recent[i]
        read.isUnseen = false
        let absent = !existing.contains(read)
        if let refresh {
            if before == nil, let original { before = Set(original) }
            // A push while a single read is pending temporarily clears
            // *all* unseen flags. Never infer a read of a new sibling from it.
            guard observed?.contains(recent[i]) == true || before?.contains(recent[i]) == true
                || (before?.contains(read) == true && refresh.hadPendingReadAll(id, threadId: threadId)) else { continue }
        } else {
            guard !absent else { continue }
            if pending == nil { pending = queuedReactionReadCovers(transaction: transaction, id: id, threadId: threadId) }
            guard pending == true else { continue }
            if let view = transaction.overlappingReactionView(id: id) as? ReadReactionAction,
               !view.readEvents.contains(recent[i]) { continue }
        }
        if absent { superseded = true }
        recent[i] = read
        changed = true
    }
    guard changed else { return updated }
    // A pure echo must not replace the live deletion or replacement. A
    // mixed response can still deliver a genuinely new event in this RPC.
    if superseded && !recent.contains(where: \.isUnseen) { return previous }
    return ReactionsMessageAttribute(canViewList: updated.canViewList, isTags: updated.isTags,
        reactions: updated.reactions, recentPeers: recent, topPeers: updated.topPeers)
}

/// "Mark all mentions read" in a chat (`threadId` nil) or a topic: its stored mentions consumed, its counter key zeroed,
/// and the server's read queued when the key had any to read (`messageCounterReadAllIsSent`). Returns the consumed ids.
func markAllMentionsSeenInteractively(transaction: Transaction, peerId: PeerId, threadId: Int64?) -> Set<MessageId> {
    // Decided before anything is read here: consuming the stored mentions below takes them out of the key.
    let sendsRead = messageCounterReadAllIsSent(transaction: transaction, peerId: peerId, threadId: threadId, kind: .mention)
    let ids = messageCounterReadAllStoredIds(transaction: transaction, peerId: peerId, threadId: threadId, kind: .mention)

    for id in ids {
        transaction.updateMessage(id, update: { currentMessage in
            let storeForwardInfo = currentMessage.forwardInfo.flatMap(StoreMessageForwardInfo.init)
            var attributes = currentMessage.attributes
            for i in 0 ..< attributes.count {
                if let attribute = attributes[i] as? ConsumablePersonalMentionMessageAttribute {
                    attributes[i] = ConsumablePersonalMentionMessageAttribute(consumed: true, pending: attribute.pending)
                    break
                }
            }
            return .update(StoreMessage(id: currentMessage.id, customStableId: nil, globallyUniqueId: currentMessage.globallyUniqueId, groupingKey: currentMessage.groupingKey, threadId: currentMessage.threadId, timestamp: currentMessage.timestamp, flags: StoreMessageFlags(currentMessage.flags), tags: currentMessage.tags, globalTags: currentMessage.globalTags, localTags: currentMessage.localTags, forwardInfo: storeForwardInfo, authorId: currentMessage.author?.id, text: currentMessage.text, attributes: attributes, media: currentMessage.media))
        })
    }

    let counterVersion = zeroMessageCounterForReadAll(transaction: transaction, peerId: peerId, threadId: threadId, kind: .mention)
    let maxId = messageCounterReadAllMaxId(transaction: transaction, peerId: peerId)
    if sendsRead {
        addSynchronizeMarkAllUnseenPersonalMessagesOperation(transaction: transaction, peerId: peerId, maxId: maxId, threadId: threadId, counterVersion: counterVersion)
    }

    return ids
}

/// "Mark all reactions and votes read" in a chat or a thread: the stored messages' unseen reactions and votes seen, both
/// counter keys zeroed, and the server's reads queued. Returns the updated ids.
func markAllReactionsAndPollVotesSeenInteractively(transaction: Transaction, peerId: PeerId, threadId: Int64?) -> Set<MessageId> {
    // Decided before anything is read here: the stored messages' reactions and votes seen below leave the keys.
    let sendsReactionsRead = messageCounterReadAllIsSent(transaction: transaction, peerId: peerId, threadId: threadId, kind: .reaction)
    let sendsPollVotesRead = messageCounterReadAllIsSent(transaction: transaction, peerId: peerId, threadId: threadId, kind: .pollVote)
    let reactionIds = messageCounterReadAllStoredIds(transaction: transaction, peerId: peerId, threadId: threadId, kind: .reaction)
    let pollVoteIds = messageCounterReadAllStoredIds(transaction: transaction, peerId: peerId, threadId: threadId, kind: .pollVote)

    let ids = reactionIds.union(pollVoteIds)
    var overlapping: [(id: MessageId, threadId: Int64?, view: ReadReactionAction)] = []

    for id in ids {
        transaction.updateMessage(id, update: { currentMessage in
            let storeForwardInfo = currentMessage.forwardInfo.flatMap(StoreMessageForwardInfo.init)
            var attributes = currentMessage.attributes
            for i in 0 ..< attributes.count {
                if let attribute = attributes[i] as? ReactionsMessageAttribute {
                    transaction.noteReactionRead(id: id, attribute: attribute)
                    // A second read-all can be for the chat or for its topic.
                    // Extend only the events this read actually cleared.
                    if attribute.hasUnseen, let prior = transaction.overlappingReactionView(id: id) as? ReadReactionAction {
                        overlapping.append((id, currentMessage.threadId, ReadReactionAction(reading: attribute, merging: prior)))
                    }
                    attributes[i] = attribute.withAllSeen()
                    break
                }
            }
            var media = currentMessage.media
            for i in 0 ..< media.count {
                if let poll = media[i] as? TelegramMediaPoll {
                    media[i] = poll.withoutUnreadResults()
                }
            }
            return .update(StoreMessage(id: currentMessage.id, customStableId: nil, globallyUniqueId: currentMessage.globallyUniqueId, groupingKey: currentMessage.groupingKey, threadId: currentMessage.threadId, timestamp: currentMessage.timestamp, flags: StoreMessageFlags(currentMessage.flags), tags: currentMessage.tags, globalTags: currentMessage.globalTags, localTags: currentMessage.localTags, forwardInfo: storeForwardInfo, authorId: currentMessage.author?.id, text: currentMessage.text, attributes: attributes, media: media))
        })
    }

    let reactionVersion = zeroMessageCounterForReadAll(transaction: transaction, peerId: peerId, threadId: threadId, kind: .reaction)
    let pollVoteVersion = zeroMessageCounterForReadAll(transaction: transaction, peerId: peerId, threadId: threadId, kind: .pollVote)
    let maxId = messageCounterReadAllMaxId(transaction: transaction, peerId: peerId)
    if sendsReactionsRead {
        addSynchronizeMarkAllUnseenReactionsOperation(transaction: transaction, peerId: peerId, maxId: maxId, threadId: threadId, counterVersion: reactionVersion)
    }
    if !overlapping.isEmpty {
        // Enqueueing may have replaced one of the log entries. Bind the
        // views to both surviving scopes in a single pass over the log.
        let tag = OperationLogTags.SynchronizeMarkAllUnseenReactions
        var indices: [MessageId: [Int32]] = [:]
        transaction.operationLogEnumerateEntries(peerId: peerId, tag: tag, { entry in
            if let read = entry.contents as? SynchronizeMarkAllUnseenReactionsOperation {
                for row in overlapping where row.id.id <= read.maxId && (read.threadId == nil || read.threadId == row.threadId) {
                    indices[row.id, default: []].append(entry.tagLocalIndex)
                }
            }
            return true
        })
        for row in overlapping {
            if let entries = indices[row.id] {
                transaction.keepReactionView(id: row.id, action: row.view, tag: tag, indices: entries)
            }
        }
    }
    if sendsPollVotesRead {
        addSynchronizeMarkAllUnseenPollVotesOperation(transaction: transaction, peerId: peerId, maxId: maxId, threadId: threadId, counterVersion: pollVoteVersion)
    }

    return ids
}
