import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit

// A reinsert starts at version zero again, even if it replaced the same
// cloud id. This pair lives only for the lifetime of the outstanding RPC.
struct StoredMessageRevision: Equatable {
    let stableId: UInt32
    let version: UInt32

    init(_ message: Message) {
        self.stableId = message.stableId
        self.version = message.stableVersion
    }
}

/// What the server said about stored Cloud messages a regular-chat history fill did not get back, which it
/// suspects are gone.
struct StoredMessageConfirmation {
    // Only by-id requests may infer absence from an omitted id, and only on
    // a complete answer. A messageEmpty placeholder can be present without
    // contributing to the server's count of real messages.
    static func completePage(flags: Int32, count: Int32, messages: [Api.Message]) -> Bool {
        guard (flags & (1 << 1)) == 0, count >= 0, Int(count) <= messages.count else { return false }
        var excess = messages.count - Int(count)
        if excess == 0 { return true }
        for message in messages {
            if case .messageEmpty = message {
                excess -= 1
                if excess == 0 { return true }
            }
        }
        // A count below the number of real answers cannot prove that
        // other ids were omitted. Keep the entire batch for revalidation.
        return false
    }

    /// Fresh copies of the candidates the server still has, each a real message of its own chat.
    var existing: [StoreMessage]
    /// The peers and users the answers carried, each chat merged with its stored copy when its answer was read
    /// (`AccumulatedPeers(transaction:chats:users:)`); `updatePeers` them before storing `existing`.
    var peers: AccumulatedPeers
    /// The candidates the server did not return as a real message of their own chat (`messageEmpty`, or
    /// left out of the answer: a left-out message is considered deleted, owner 2026-10-25).
    var missing: Set<MessageId>
}

extension StoredMessageConfirmation {
    /// How many ids `storedCloudMessagesAboveTopMessages` reads from one chat's id index at a time; a full page
    /// continues from its last id. 1000 in the app; tests lower it to reach the continuation.
    static var ghostTailPageLimit: Int = 1000
}

/// At most this many ids go into one `messages.getMessages`.
private let storedMessageConfirmationBatchLimit = 200

private func storedMessageConfirmationBatches(_ ids: [MessageId]) -> [[MessageId]] {
    var batches: [[MessageId]] = []
    var start = 0
    while start < ids.count {
        let end = min(start + storedMessageConfirmationBatchLimit, ids.count)
        batches.append(Array(ids[start ..< end]))
        start = end
    }
    return batches
}

/// A request of `confirmStoredMessages` that has failed this many times is logged once (State log), so one
/// that never succeeds can be told from a slow one. It is still retried.
private let storedMessageConfirmationFailureLogThreshold = 10

/// `request` with its failures counted across the retries that resubscribe it: the first failure past
/// `storedMessageConfirmationFailureLogThreshold` is logged with `method` and the error. The error itself is
/// passed on unchanged, so the retry policy after it decides as before.
private func countingStoredMessageConfirmationFailures<T>(_ request: Signal<T, MTRpcError>, method: String, idCount: Int) -> Signal<T, MTRpcError> {
    let failureCount = Atomic<Int>(value: 0)
    return request
    |> `catch` { error -> Signal<T, MTRpcError> in
        let count = failureCount.modify { $0 + 1 }
        if count == storedMessageConfirmationFailureLogThreshold + 1 {
            Logger.shared.log("State", "confirmStoredMessages: \(method) for \(idCount) ids has failed \(count) times, last with \(error.errorCode) \(error.errorDescription ?? ""); still retrying")
        }
        return .fail(error)
    }
}

/// One answer of `confirmStoredMessages`, for the ids its request carried. An id the server answered as a
/// real message of another chat is neither existing nor missing: it is logged and left untouched.
///
/// Read inside `transaction`, as a history fill reads its own answer: each chat is merged with its stored copy
/// (`mergeGroupOrChannel`), so a min copy (the source of a forward, say) updates only what it carries. Parsed on its
/// own, a min channel has no admin rights, banned rights or restriction info, and writing it would clear the stored
/// channel's. A live location's refetch (`_internal_refreshLiveLocationMessages`) reads its answer here too.
func parseStoredMessageConfirmation(transaction: Transaction, _ result: Api.messages.Messages, requested: [MessageId], accountPeerId: PeerId, knownForumPeerIds: Set<PeerId>) -> StoredMessageConfirmation {
    let apiMessages: [Api.Message]
    let apiChats: [Api.Chat]
    let apiUsers: [Api.User]
    switch result {
    case let .messages(messagesData):
        apiMessages = messagesData.messages
        apiChats = messagesData.chats
        apiUsers = messagesData.users
    case let .messagesSlice(messagesSliceData):
        apiMessages = messagesSliceData.messages
        apiChats = messagesSliceData.chats
        apiUsers = messagesSliceData.users
        guard StoredMessageConfirmation.completePage(flags: messagesSliceData.flags, count: messagesSliceData.count, messages: apiMessages) else {
            return StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: [])
        }
    case let .channelMessages(channelMessagesData):
        // Only `channels.getMessages` answers so: a live location's refetch in a channel. Read as any other answer.
        apiMessages = channelMessagesData.messages
        apiChats = channelMessagesData.chats
        apiUsers = channelMessagesData.users
        guard StoredMessageConfirmation.completePage(flags: channelMessagesData.flags, count: channelMessagesData.count, messages: apiMessages) else {
            return StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: [])
        }
    case .messagesNotModified:
        // Only a hashed request can get this, and these requests carry no hash. It confirms nothing, so it
        // deletes nothing.
        Logger.shared.log("State", "confirmStoredMessages: messages.messagesNotModified for \(requested.count) ids, confirming none of them")
        return StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: Set())
    }

    let requestedIds = Set(requested)
    if let channel = requestedIds.first(where: { $0.peerId.namespace == Namespaces.Peer.CloudChannel }),
       !requestedIds.allSatisfy({ $0.peerId == channel.peerId && $0.namespace == channel.namespace }) {
        return StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: [])
    }
    let peers = AccumulatedPeers(transaction: transaction, chats: apiChats, users: apiUsers)
    var requestedByNumber: [MessageId.Id: [MessageId]] = [:]
    for id in requestedIds {
        requestedByNumber[id.id, default: []].append(id)
    }

    var existing: [StoreMessage] = []
    var existingIds = Set<MessageId>()
    var unresolved = Set<MessageId>()
    var answered = Set<MessageId.Id>()
    for apiMessage in apiMessages {
        guard let candidates = requestedByNumber[apiMessage.rawId], answered.insert(apiMessage.rawId).inserted else {
            return StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: [])
        }
        if case .messageEmpty = apiMessage {
            if let peerId = apiMessage.peerId {
                guard candidates.contains(where: { $0.peerId == peerId }) else {
                    return StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: [])
                }
                unresolved.formUnion(candidates.filter { $0.peerId != peerId })
            } else if candidates.count > 1 {
                unresolved.formUnion(candidates)
            }
            continue
        }
        var peerIsForum = false
        if let peerId = apiMessage.peerId {
            if let peer = peers.get(peerId) {
                peerIsForum = peer.isForumOrMonoForum
            } else {
                peerIsForum = knownForumPeerIds.contains(peerId)
            }
        }
        // A malformed element undermines the omission proof for its siblings.
        // Regular dialogs share a numeric space, but channel ids are scoped.
        guard let storeMessage = StoreMessage(apiMessage: apiMessage, accountPeerId: accountPeerId, peerIsForum: peerIsForum),
              case let .Id(id) = storeMessage.id, id.id == apiMessage.rawId,
              requestedIds.contains(id) || (id.peerId.namespace != Namespaces.Peer.CloudChannel &&
                candidates.allSatisfy({ $0.peerId.namespace != Namespaces.Peer.CloudChannel })) else {
            return StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: [])
        }
        let otherChats = candidates.filter { $0 != id }
        if !otherChats.isEmpty {
            Logger.shared.log("State", "confirmStoredMessages: \(otherChats) answered as \(id), leaving them untouched")
            unresolved.formUnion(otherChats)
        }
        if requestedIds.contains(id) && !existingIds.contains(id) {
            existingIds.insert(id)
            existing.append(storeMessage)
        }
    }

    let missing = requestedIds.subtracting(existingIds).subtracting(unresolved)
    return StoredMessageConfirmation(existing: existing, peers: peers, missing: missing)
}

/// Asks the server which of `ids`, stored Cloud messages of private chats and basic groups, it still has.
///
/// The requests go through `source`, the source the history fill filled through, so a preload fill
/// (`.download`) confirms through its download session.
///
/// The ids go to `messages.getMessages`: they are account-global in private chats and basic groups, so one
/// request mixes chats. Ids are sorted ascending, at most 200 go into a request, and the requests run one after
/// another. Each answer is read in a transaction of its own (`parseStoredMessageConfirmation`). Whether a peer is a
/// forum (a bot's), which decides how its messages parse, is read from the answer, else from `knownPeers` (the peers
/// of the answer the caller just got), else from Postbox.
///
/// Every request retries every error until it succeeds (0.2 s more per attempt, at most 5 s), a definite answer
/// included (owner, 2026-10-24: "Keep the hole"), so an error, FLOOD_WAIT included, never makes a message look
/// missing and nothing ever gives up; a request that has failed more than 10 times is logged once, with its last
/// error, and retried on. Ids of another namespace or of another kind of peer, a channel's included, are skipped
/// and logged: a history fill reconciles only private chats and basic groups (`historyFillReconciles`).
func confirmStoredMessages(accountPeerId: PeerId, postbox: Postbox, source: FetchMessageHistoryHoleSource, ids: [MessageId], knownPeers: AccumulatedPeers = AccumulatedPeers()) -> Signal<StoredMessageConfirmation, NoError> {
    var regularIds: [MessageId] = []
    for id in Set(ids).sorted() {
        if id.namespace != Namespaces.Message.Cloud {
            Logger.shared.log("State", "confirmStoredMessages: skipping \(id), not a Cloud message")
        } else if id.peerId.namespace == Namespaces.Peer.CloudUser || id.peerId.namespace == Namespaces.Peer.CloudGroup {
            regularIds.append(id)
        } else {
            Logger.shared.log("State", "confirmStoredMessages: skipping \(id), not in a private chat or basic group")
        }
    }

    let emptyConfirmation = StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: Set())
    if regularIds.isEmpty {
        return .single(emptyConfirmation)
    }

    let batches = storedMessageConfirmationBatches(regularIds)
    let peerIds = Set(regularIds.map { $0.peerId })

    return postbox.transaction { transaction -> Set<PeerId> in
        var forumPeerIds = Set<PeerId>()
        for peerId in peerIds {
            if let peer = knownPeers.get(peerId) ?? transaction.getPeer(peerId), peer.isForumOrMonoForum {
                forumPeerIds.insert(peerId)
            }
        }
        return forumPeerIds
    }
    |> mapToSignal { forumPeerIds -> Signal<StoredMessageConfirmation, NoError> in
        // One request at a time: each starts when the one before it has answered.
        var signal: Signal<StoredMessageConfirmation, NoError> = .single(emptyConfirmation)
        for batch in batches {
            let answer = countingStoredMessageConfirmationFailures(source.request(Api.functions.messages.getMessages(id: batch.map { Api.InputMessage.inputMessageID(.init(id: $0.id)) })), method: "messages.getMessages", idCount: batch.count)
            |> retryRequest
            signal = signal
            |> mapToSignal { confirmation -> Signal<StoredMessageConfirmation, NoError> in
                return answer
                |> mapToSignal { result -> Signal<StoredMessageConfirmation, NoError> in
                    return postbox.transaction { transaction -> StoredMessageConfirmation in
                        let parsed = parseStoredMessageConfirmation(transaction: transaction, result, requested: batch, accountPeerId: accountPeerId, knownForumPeerIds: forumPeerIds)
                        var updated = confirmation
                        updated.existing.append(contentsOf: parsed.existing)
                        updated.peers = updated.peers.union(with: parsed.peers)
                        updated.missing.formUnion(parsed.missing)
                        return updated
                    }
                }
            }
        }
        return signal
    }
}

/// `confirmStoredMessages` as the core path's history machine sends it (M5 Task 7): the same requests and the same
/// reading, each request sent once; the first error ends it and is passed on, for the machine to classify (a transient
/// one backs the fill off, a definite one ends it without closing anything, H-c).
func confirmStoredMessagesOnce(accountPeerId: PeerId, postbox: Postbox, source: FetchMessageHistoryHoleSource, ids: [MessageId], knownPeers: AccumulatedPeers = AccumulatedPeers()) -> Signal<StoredMessageConfirmation, MTRpcError> {
    var regularIds: [MessageId] = []
    for id in Set(ids).sorted() {
        if id.namespace != Namespaces.Message.Cloud {
            Logger.shared.log("State", "confirmStoredMessages: skipping \(id), not a Cloud message")
        } else if id.peerId.namespace == Namespaces.Peer.CloudUser || id.peerId.namespace == Namespaces.Peer.CloudGroup {
            regularIds.append(id)
        } else {
            Logger.shared.log("State", "confirmStoredMessages: skipping \(id), not in a private chat or basic group")
        }
    }

    let emptyConfirmation = StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: Set())
    if regularIds.isEmpty {
        return .single(emptyConfirmation)
    }

    let batches = storedMessageConfirmationBatches(regularIds)
    let peerIds = Set(regularIds.map { $0.peerId })

    return postbox.transaction { transaction -> Set<PeerId> in
        var forumPeerIds = Set<PeerId>()
        for peerId in peerIds {
            if let peer = knownPeers.get(peerId) ?? transaction.getPeer(peerId), peer.isForumOrMonoForum {
                forumPeerIds.insert(peerId)
            }
        }
        return forumPeerIds
    }
    |> castError(MTRpcError.self)
    |> mapToSignal { forumPeerIds -> Signal<StoredMessageConfirmation, MTRpcError> in
        // One request at a time: each starts when the one before it has answered.
        var signal: Signal<StoredMessageConfirmation, MTRpcError> = .single(emptyConfirmation)
        for batch in batches {
            let answer = source.request(Api.functions.messages.getMessages(id: batch.map { Api.InputMessage.inputMessageID(.init(id: $0.id)) }))
            signal = signal
            |> mapToSignal { confirmation -> Signal<StoredMessageConfirmation, MTRpcError> in
                return answer
                |> mapToSignal { result -> Signal<StoredMessageConfirmation, MTRpcError> in
                    return postbox.transaction { transaction -> StoredMessageConfirmation in
                        let parsed = parseStoredMessageConfirmation(transaction: transaction, result, requested: batch, accountPeerId: accountPeerId, knownForumPeerIds: forumPeerIds)
                        var updated = confirmation
                        updated.existing.append(contentsOf: parsed.existing)
                        updated.peers = updated.peers.union(with: parsed.peers)
                        updated.missing.formUnion(parsed.missing)
                        return updated
                    }
                    |> castError(MTRpcError.self)
                }
            }
        }
        return signal
    }
}

// An explicit local copy is the user's primary history in this dialog.
// A cloud "missing" answer is expected for it, including after relaunch.
func jerkgramIsLocalHistoryCopy(_ row: Message) -> Bool {
    guard row.id.peerId.namespace == Namespaces.Peer.CloudUser, row.id.namespace == Namespaces.Message.Cloud else { return false }
    return row.attributes.contains { attribute in
        guard let marker = attribute as? JerkgramMessageAttribute else { return false }
        return marker.isDeleted && marker.isLocalHistoryCopy
    }
}

func jerkgramKeepsLocalHistoryCopy(_ transaction: Transaction, _ id: MessageId) -> Bool {
    guard id.peerId.namespace == Namespaces.Peer.CloudUser, id.namespace == Namespaces.Message.Cloud,
          let row = transaction.getMessage(id) else { return false }
    return jerkgramIsLocalHistoryCopy(row)
}


func jerkgramCanCopyFromUser(_ data: CachedPeerData?) -> Bool {
    guard let data = data as? CachedUserData else { return false }
    return !data.flags.contains(.copyProtectionEnabled) && !data.flags.contains(.myCopyProtectionEnabled)
}

func jerkgramCanCopyFromGroup(_ peer: Peer?) -> Bool {
    guard let peer, peer is TelegramGroup || peer is TelegramChannel else { return false }
    return !peer.isCopyProtectionEnabled
}

func jerkgramPermitsConversationCopy(transaction: Transaction, peer: PeerId, owner: PeerId) -> Bool {
    if peer.namespace == Namespaces.Peer.CloudUser {
        if peer != owner {
            return jerkgramCanCopyFromUser(transaction.getPeerCachedData(peerId: peer))
        }
    } else {
        guard peer.namespace == Namespaces.Peer.CloudGroup || peer.namespace == Namespaces.Peer.CloudChannel else { return false }
        return jerkgramCanCopyFromGroup(transaction.getPeer(peer))
    }
    return true
}

// This is admission to native capture only. A complete permanent copy
// has additional media, server, ownership and delivery checks.
func jerkgramPermitsNativeHistory(transaction: Transaction, row: Message, owner: PeerId) -> Bool {
    let peer = row.id.peerId
    guard row.id.namespace == Namespaces.Message.Cloud, row.id.id > 0 else { return false }
    guard jerkgramPermitsConversationCopy(transaction: transaction, peer: peer, owner: owner) else { return false }
    guard jerkgramConversationContentIssue(row, readingStoredCopy: true) == nil else { return false }
    // A reply attachment, poll or invoice can lose its own TTL when
    // rendered. Auto-capture has no wire proof for those nested slots.
    let full = jerkgramConversationInventory(row)
    if full.bindings.isEmpty { return true }
    let native = jerkgramConversationInventory(row, nativeCapture: true)
    return native.valid && full.bindings == native.bindings
}

// Only cloud reconciliation uses this predicate. A native deleted row
// does not prove a complete copy, authorize a revoke, or bypass expiry.
func jerkgramIsSavedHistoryDeletion(_ row: Message) -> Bool {
    guard row.id.namespace == Namespaces.Message.Cloud else { return false }
    let ns = row.id.peerId.namespace
    guard ns == Namespaces.Peer.CloudUser || ns == Namespaces.Peer.CloudGroup || ns == Namespaces.Peer.CloudChannel else { return false }
    return row.attributes.contains { ($0 as? JerkgramMessageAttribute)?.isDeleted == true }
}

func jerkgramKeepsSynchronizedHistory(_ transaction: Transaction, _ id: MessageId) -> Bool {
    guard id.namespace == Namespaces.Message.Cloud, let row = transaction.getMessage(id) else { return false }
    return jerkgramIsSavedHistoryDeletion(row)
}

// MinAvailableMessage affects even unseen ids. Preserve the native range
// bookkeeping and media callbacks for the gaps between saved rows.
func jerkgramDeleteSynchronizedRange(transaction: Transaction, peerId: PeerId, namespace: MessageId.Namespace,
                                     minId: Int32, maxId: Int32, forEachMedia: ((Media) -> Void)?) {
    guard minId > 0, minId <= maxId else { return }
    var low = minId
    var cursor = minId
    while true {
        let page = transaction.messageIdsInRange(peerId: peerId, namespace: namespace, range: cursor ... maxId, limit: 128)
        for id in page where jerkgramKeepsSynchronizedHistory(transaction, id) {
            if low < id.id {
                transaction.deleteMessagesInRange(peerId: peerId, namespace: namespace, minId: low, maxId: id.id - 1, forEachMedia: forEachMedia)
            }
            if id.id == maxId { return }
            low = id.id + 1
        }
        guard page.count == 128, let last = page.last, last.id < maxId else { break }
        cursor = last.id + 1
    }
    transaction.deleteMessagesInRange(peerId: peerId, namespace: namespace, minId: low, maxId: maxId, forEachMedia: forEachMedia)
}

/// Deletes `ids`, stored Cloud messages, inside a write transaction exactly as a received deletion deletes them: a
/// private-chat or basic-group message as `updateDeleteMessages` (`.DeleteMessagesWithGlobalIds`, whose case calls
/// `applyDeleteMessagesWithGlobalIds` in StateReplay+Messages.swift, cached media included), a channel message as
/// `updateDeleteChannelMessages` (`.DeleteMessages`, whose case calls `applyDeleteMessages` there,
/// `_internal_deleteMessages`). It fires the replay's deletion events too (owner decision D1): the ids reach
/// `messagesRemovedContext` (inside this transaction) and `deletedMessages` (once it has committed) of the account's
/// state manager, found by `mediaBox` (`StoredMessageConfirmationDeletionReporters`). With no manager registered for
/// `mediaBox`, only the storage changes. The account reset deletes its ghost tail with it, and
/// `applyStoredMessageConfirmation` what a history fill's confirmation or a live location's refetch found missing.
///
/// Returns the logical server deletions, including observations saved locally.
/// A reset's tail is not an exact confirmation and cannot create an observation.
@discardableResult
func deleteStoredMessagesAsReceivedDeletion(transaction: Transaction, mediaBox: MediaBox, ids: [MessageId], confirmedWith peers: AccumulatedPeers? = nil) -> [MessageId] {
    var regularIds: [MessageId] = []
    var channelIds: [MessageId] = []
    for id in ids where !jerkgramKeepsSynchronizedHistory(transaction, id) {
        if id.peerId.namespace == Namespaces.Peer.CloudChannel {
            channelIds.append(id)
        } else {
            regularIds.append(id)
        }
    }

    let deletedIds = regularIds + channelIds
    guard !deletedIds.isEmpty else { return [] }
    var retained = Set<MessageId>()
    var preserved = Set<MediaResourceId>()
    if let peers, let options = StoredMessageConfirmationDeletionReporters.shared.historyOptions(for: mediaBox),
       options.current.contains(.saveDeleted) {
        // Require both stored and freshly returned permissions. Do not
        // install a potentially stale peer to relax the stored restrictions.
        let eligible = deletedIds.filter { peers.get($0.peerId)?.isCopyProtectionEnabled != true }
        let history = JerkgramMessageHistory(transaction: transaction, historyOptions: options, mediaBox: mediaBox)
        retained = history.retainedMessageIds(eligible, preserving: { preserved.formUnion($0) })
    }
    let removeRegular = retained.isEmpty ? regularIds : regularIds.filter { !retained.contains($0) }
    let removeChannels = retained.isEmpty ? channelIds : channelIds.filter { !retained.contains($0) }
    if !removeRegular.isEmpty {
        var resourceIds: [MediaResourceId] = []
        transaction.deleteMessages(removeRegular, forEachMedia: { media in
            addMessageMediaResourceIdsToRemove(media: media, resourceIds: &resourceIds)
        })
        jerkgramRemoveSynchronizedMediaAfterCommit(transaction: transaction, mediaBox: mediaBox, resources: Set(resourceIds).subtracting(preserved), force: true)
    }
    if !removeChannels.isEmpty {
        _internal_deleteMessages(transaction: transaction, mediaBox: mediaBox, ids: removeChannels)
    }

    pruneDeletedSavedMessageLinks(transaction: transaction, ids: regularIds)
    // The received-deletion events (owner decision D1): reported inside this transaction, as the replay reports
    // its deletions inside its own; the deletedMessages pipe fires once it has committed.
    StoredMessageConfirmationDeletionReporters.shared.report(deletedIds, mediaBox: mediaBox, transaction: transaction)
    return deletedIds
}

/// Applies `confirmation` inside a write transaction. A candidate is touched only while it is still stored
/// with the `StoredMessageRevision` recorded in `versions` when it was read, so a write made while the
/// confirmation was in flight (an edit, a deletion, a fresh store) wins.
///
/// - A missing candidate is deleted exactly as a received deletion deletes it, deletion events included
///   (`deleteStoredMessagesAsReceivedDeletion`).
/// - An existing candidate is stored again from its fresh copy, after `updatePeers` with the answers'
///   peers. That fixes edits and recomputes its tags.
///
/// Returns the ids it deleted.
@discardableResult
func applyStoredMessageConfirmation(transaction: Transaction, accountPeerId: PeerId, mediaBox: MediaBox, confirmation: StoredMessageConfirmation, versions: [MessageId: StoredMessageRevision]) -> [MessageId] {
    func isUnchanged(_ id: MessageId) -> Bool {
        guard let version = versions[id], let message = transaction.getMessage(id) else {
            return false
        }
        return StoredMessageRevision(message) == version && !jerkgramIsSavedHistoryDeletion(message)
    }

    let missingIds = confirmation.missing.sorted().filter(isUnchanged)
    var refreshed: [StoreMessage] = []
    for message in confirmation.existing {
        if case let .Id(id) = message.id, isUnchanged(id) {
            refreshed.append(message)
        }
    }

    let deletedIds = deleteStoredMessagesAsReceivedDeletion(transaction: transaction, mediaBox: mediaBox, ids: missingIds, confirmedWith: confirmation.peers)
    if !refreshed.isEmpty {
        updatePeers(transaction: transaction, accountPeerId: accountPeerId, peers: confirmation.peers)
        let _ = transaction.addMessages(refreshed, location: .Random)
    }

    if !deletedIds.isEmpty || !refreshed.isEmpty {
        Logger.shared.log("State", "applyStoredMessageConfirmation: deleted \(deletedIds), refreshed \(refreshed.count)")
    }
    return deletedIds
}

/// Each chat's top on a fetched chat-list page: the higher of its dialog's `top_message` (`topMessageIds`) and the highest
/// Cloud id the page carries for it (`storeMessages`, `topicTopMessages`), before the filter of recent deletions. The
/// pinned chats' answer, merged over the root page's, can carry an older `top_message` than the message the root page
/// carries. A dialog with neither has no entry. The ghost tail and the account reset's anchors read a chat's top from it.
func fetchedChatTopMessageIds(_ fetchedChats: FetchedChatList) -> [PeerId: MessageId.Id] {
    var topIds: [PeerId: MessageId.Id] = [:]
    for (peerId, messageId) in fetchedChats.topMessageIds where messageId.namespace == Namespaces.Message.Cloud {
        topIds[peerId] = max(topIds[peerId] ?? messageId.id, messageId.id)
    }
    for message in fetchedChats.storeMessages + fetchedChats.topicTopMessages {
        if case let .Id(id) = message.id, id.namespace == Namespaces.Message.Cloud {
            topIds[id.peerId] = max(topIds[id.peerId] ?? id.id, id.id)
        }
    }
    return topIds
}

/// The ghost tail of the account reset's chat-list page (spec section 3 point 3, as amended 2026-10-24): for each
/// chat the page carries, the stored Cloud messages whose ids are above the chat's top message. The reset deletes
/// them (`deleteStoredMessagesAsReceivedDeletion`), but a channel's, and, on the core path, a private chat's or basic
/// group's when the account's stored pts is past the reset's; the chat-list hole fill does not read them.
///
/// A chat's top is the higher of its dialog's `top_message` (`topMessageIds`) and the highest Cloud id the
/// page stores for it (`storeMessages`). A dialog of the page with neither (`top_message == 0`: its history was
/// cleared elsewhere and the chat kept; also a collapsed community item, under whose id nothing is stored, so its
/// read is empty) has top 0, so every stored Cloud message of the chat is above it. The dialogs of the page are `chatPeerIds` and the keys of `peerGroupIds`, which also lists the archived
/// dialogs a `.general` page fetches from the folders it references (they are not in `chatPeerIds`; their
/// `top_message` is in `topMessageIds`, so one whose top message the page does not carry is not taken for top 0).
/// Private chats, basic groups and channels only. Read by id (`messageIdsInRange`), not by
/// timestamp: an imported message has a new id and an old date. Read inside the reset's transaction, after it
/// stored the page. Usually there are none.
func storedCloudMessagesAboveTopMessages(transaction: Transaction, fetchedChats: FetchedChatList) -> [MessageId] {
    var topIds = fetchedChatTopMessageIds(fetchedChats)
    // A fetched dialog with no top: everything stored is above it. The archived dialogs of a `.general` page are
    // only in `peerGroupIds`.
    for peerId in fetchedChats.chatPeerIds + Array(fetchedChats.peerGroupIds.keys) where topIds[peerId] == nil {
        topIds[peerId] = 0
    }

    // `messageIdsInRange` returns ascending ids, lowest first, at most `limit`; a full page continues
    // from its last id.
    let pageLimit = StoredMessageConfirmation.ghostTailPageLimit
    var ids: [MessageId] = []
    for peerId in topIds.keys.sorted() {
        guard let topId = topIds[peerId] else {
            continue
        }
        if peerId.namespace != Namespaces.Peer.CloudUser && peerId.namespace != Namespaces.Peer.CloudGroup && peerId.namespace != Namespaces.Peer.CloudChannel {
            continue
        }
        var lowerBound = topId
        while lowerBound < Int32.max {
            let page = transaction.messageIdsInRange(peerId: peerId, namespace: Namespaces.Message.Cloud, range: (lowerBound + 1) ... Int32.max, limit: pageLimit)
            ids.append(contentsOf: page)
            guard page.count >= pageLimit, let last = page.last, last.id > lowerBound else {
                break
            }
            lowerBound = last.id
        }
    }
    return ids
}
