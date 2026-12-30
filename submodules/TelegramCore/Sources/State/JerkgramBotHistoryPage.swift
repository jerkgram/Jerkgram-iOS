import Foundation
import Postbox
internal import TelegramApi

extension JerkgramBotHistoryCursor {
    init(_ state: Api.updates.State) {
        switch state {
        case let .state(value):
            self.init(pts: value.pts, qts: value.qts, date: value.date, seq: value.seq)
        }
    }
}

/// A difference is a source of sparse historical messages, not a live update
/// batch. Never replay mutations, mark ranges complete, acknowledge messages
/// or overwrite a newer local peer with a historical version.
struct JerkgramBotHistoryPage {
    typealias Cursor = JerkgramBotHistoryCursor
    let end: Cursor
    let final: Bool
    let messages: [Api.Message]
    let users: [Api.User]
    let chats: [Api.Chat]
    let updates: [Api.Update]
    let encrypted: Int

    init?(_ result: Api.updates.Difference, from previous: Cursor) {
        switch result {
        case let .difference(value):
            self.end = Cursor(value.state)
            self.final = true
            self.messages = value.newMessages
            self.users = value.users
            self.chats = value.chats
            self.updates = value.otherUpdates
            self.encrypted = value.newEncryptedMessages.count
        case let .differenceSlice(value):
            self.end = Cursor(value.intermediateState)
            self.final = false
            self.messages = value.newMessages
            self.users = value.users
            self.chats = value.chats
            self.updates = value.otherUpdates
            self.encrypted = value.newEncryptedMessages.count
        case let .differenceEmpty(value):
            self.end = Cursor(pts: previous.pts, qts: previous.qts, date: value.date, seq: value.seq)
            self.final = true
            self.messages = []
            self.users = []
            self.chats = []
            self.updates = []
            self.encrypted = 0
        case .differenceTooLong:
            return nil
        }
    }

    private struct Exclusions {
        var global = Set<Int32>()
        var channels = Set<MessageId>()
        var count = 0
        var updates = 0

        mutating func record(_ update: Api.Update) -> Bool {
            switch update {
            case let .updateDeleteMessages(value):
                guard value.messages.count <= 20000 - count else { return false }
                count += value.messages.count
                global.formUnion(value.messages)
            case let .updateDeleteChannelMessages(value):
                guard value.messages.count <= 20000 - count else { return false }
                count += value.messages.count
                let channel = PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(value.channelId))
                for id in value.messages {
                    channels.insert(MessageId(peerId: channel, namespace: Namespaces.Message.Cloud, id: id))
                }
            default:
                return true
            }
            updates += 1
            return true
        }

        func excludes(_ id: MessageId) -> Bool {
            switch id.peerId.namespace {
            case Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup: return global.contains(id.id)
            default: return channels.contains(id)
            }
        }
    }

    private static func collectReferences(_ message: StoreMessage, api: Api.Message, into ids: inout Set<PeerId>) {
        if let author = message.authorId { ids.insert(author) }
        if let forward = message.forwardInfo {
            if let id = forward.authorId { ids.insert(id) }
            if let id = forward.sourceId { ids.insert(id) }
            if let id = forward.sourceMessageId { ids.insert(id.peerId) }
        }
        for item in message.attributes {
            ids.formUnion(item.associatedPeerIds)
            for id in item.associatedMessageIds { ids.insert(id.peerId) }
            for id in item.associatedStoryIds { ids.insert(id.peerId) }
            if let reply = item as? ReplyMessageAttribute { ids.insert(reply.messageId.peerId) }
        }
        let reply: Api.MessageReplyHeader?
        switch api {
        case let .message(value): reply = value.replyTo
        case let .messageService(value): reply = value.replyTo
        default: return
        }
        if case let .messageReplyHeader(header)? = reply {
            if let id = header.replyToPeerId { ids.insert(id.peerId) }
            if case let .messageFwdHeader(fwd)? = header.replyFrom {
                for peer in [fwd.fromId, fwd.savedFromPeer, fwd.savedFromId].compactMap({ $0 }) {
                    ids.insert(peer.peerId)
                }
            }
        } else if case let .messageReplyStoryHeader(story)? = reply {
            ids.insert(story.peer.peerId)
        }
    }

    static func historicalPeer(_ current: Peer?, _ incoming: Peer) -> Peer {
        guard let current else { return incoming }
        guard current.id == incoming.id, let user = current as? TelegramUser, user.accessHash == nil,
              let hash = (incoming as? TelegramUser)?.accessHash, case .personal = hash, hash.value != 0 else { return current }
        // A regular live merge also replaces fields from the response.
        // This older snapshot can supply only the missing personal hash.
        return TelegramUser(id: user.id, accessHash: hash, firstName: user.firstName, lastName: user.lastName,
            username: user.username, phone: user.phone, photo: user.photo, botInfo: user.botInfo,
            restrictionInfo: user.restrictionInfo, flags: user.flags, emojiStatus: user.emojiStatus,
            usernames: user.usernames, storiesHidden: user.storiesHidden, nameColor: user.nameColor,
            backgroundEmojiId: user.backgroundEmojiId, profileColor: user.profileColor,
            profileBackgroundEmojiId: user.profileBackgroundEmojiId, subscriberCount: user.subscriberCount,
            verificationIconFileId: user.verificationIconFileId, linkedCommunityId: user.linkedCommunityId)
    }

    /// The caller rechecks the exact stored reservation and the authorized
    /// identity inside this transaction, before touching any history.
    func apply(transaction tx: Transaction, owner: PeerId, removed: MessagesRemovedContext,
               checkpoint: inout JerkgramBotHistoryCheckpoint, now: Double, active: () -> Bool) -> Bool {
        guard checkpoint.admit(end, final: final, messages: messages.count, users: users.count, chats: chats.count,
                               updates: updates.count, encrypted: encrypted, at: now) else { return true }
        var excluded = Exclusions()
        for update in updates where !excluded.record(update) {
            checkpoint.deleteIdsObserved += 20001
            checkpoint.stop = .limit
            return true
        }
        checkpoint.deleteIdsObserved += Int32(excluded.count)
        var groups = [PeerId: Peer]()
        var groupOrder = [PeerId]()
        for chat in chats {
            if let peer = parseTelegramGroupOrChannel(chat: chat), groups[peer.id] == nil {
                groups[peer.id] = peer
                groupOrder.append(peer.id)
            }
        }

        var candidates = [StoreMessage]()
        var referenced = Set<PeerId>()
        var seen = Set<MessageId>()
        var skipped = 0
        var unsupported = encrypted + updates.count - excluded.updates
        for (index, api) in messages.enumerated() {
            if index & 63 == 0 && !active() { return false }
            let destination: PeerId
            switch api {
            case let .message(value): destination = value.peerId.peerId
            case let .messageService(value): destination = value.peerId.peerId
            default: unsupported += 1; continue
            }
            let chat = tx.getPeer(destination) ?? groups[destination]
            let forum = (chat as? TelegramChannel)?.flags.contains(.isForum) == true
            guard let message = StoreMessage(apiMessage: api, accountPeerId: owner, peerIsForum: forum),
                  case let .Id(id) = message.id, id.namespace == Namespaces.Message.Cloud, id.id > 0 else {
                unsupported += 1
                continue
            }
            referenced.formUnion(apiMessagePeerIds(api))
            referenced.insert(id.peerId)
            guard seen.insert(id).inserted, !excluded.excludes(id), !tx.messageExists(id: id),
                  removed.synchronouslyIsMessageDeletedInteractively(ids: [id]).isEmpty,
                  removed.synchronouslyIsMessageDeletedRemotely(ids: [id]).isEmpty else {
                skipped += 1
                continue
            }
            candidates.append(message)
            Self.collectReferences(message, api: api, into: &referenced)
        }

        var peers = [Peer]()
        var provided = Set<PeerId>()
        for api in users where referenced.contains(api.peerId) && provided.insert(api.peerId).inserted {
            let incoming = TelegramUser(user: api)
            let current = tx.getPeer(incoming.id)
            let merged = Self.historicalPeer(current, incoming)
            if let current, merged.isEqual(current) { continue }
            peers.append(merged)
        }
        let userCount = peers.count
        for id in groupOrder where referenced.contains(id) && provided.insert(id).inserted {
            if tx.getPeer(id) == nil, let group = groups[id] { peers.append(group) }
        }
        var missing = 0
        for id in referenced where !provided.contains(id) && tx.getPeer(id) == nil { missing += 1 }
        guard missing <= 100000 else { checkpoint.stop = .limit; return true }
        checkpoint.committedPages += 1
        checkpoint.next = end
        checkpoint.examined += Int32(messages.count)
        checkpoint.inserted += Int32(candidates.count)
        checkpoint.insertedPeers += Int32(peers.count)
        checkpoint.insertedUsers += Int32(userCount)
        checkpoint.insertedChats += Int32(peers.count - userCount)
        checkpoint.skipped += Int32(skipped)
        checkpoint.deletions += Int32(excluded.updates)
        checkpoint.unsupported += Int32(unsupported)
        checkpoint.missingReferences += Int32(missing)
        if final { checkpoint.stop = .completed }
        guard checkpoint.valid, active() else { return false }
        tx.updatePeersInternal(peers, update: { current, value in Self.historicalPeer(current, value) })
        tx.addSparseHistory(candidates)
        jerkgramIncludeStoredBotDialogs(candidates, transaction: tx)
        return true
    }
}
