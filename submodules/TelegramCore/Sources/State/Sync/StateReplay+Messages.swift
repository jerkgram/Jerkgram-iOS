import Foundation
import JerkgramCore
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit
import EncryptionProvider

private func ghostBaseMergeTranscriptionTextV11H(
    previous: String,
    incoming: String
) -> String {
    let previous = previous.trimmingCharacters(
        in: .whitespacesAndNewlines
    )
    let incoming = incoming.trimmingCharacters(
        in: .whitespacesAndNewlines
    )

    if previous.isEmpty {
        return incoming
    }
    if incoming.isEmpty {
        return previous
    }

    // Some transcription providers return the whole accumulated text on
    // every update, while others return only the next/revised fragment.
    if incoming.hasPrefix(previous) {
        return incoming
    }
    if previous.hasPrefix(incoming) {
        return previous
    }

    // Avoid duplicating a fragment when neighbouring chunks overlap.
    let maximumOverlap = min(previous.count, incoming.count)

    if maximumOverlap > 0 {
        for length in stride(
            from: maximumOverlap,
            through: 1,
            by: -1
        ) {
            let previousStart = previous.index(
                previous.endIndex,
                offsetBy: -length
            )
            let incomingEnd = incoming.index(
                incoming.startIndex,
                offsetBy: length
            )

            if previous[previousStart...] == incoming[..<incomingEnd] {
                let remainder = incoming[incomingEnd...]

                if remainder.isEmpty {
                    return previous
                }

                let needsSpace =
                    previous.last?.isWhitespace == false
                    && remainder.first?.isWhitespace == false

                return previous
                    + (needsSpace ? " " : "")
                    + remainder
            }
        }
    }

    return previous + " " + incoming
}


private enum GhostBaseRuntimeDiagnosticsV11G {
    private static let queue = DispatchQueue(
        label: "jerkgram.RuntimeDiagnostics.V11G",
        qos: .utility
    )
    private static let key = "jerkgram.Runtime.Diagnostics.V11G"
    private static let limit = 200
    private static var lines: [String] = []
    private static var didLoad = false
    private static var eventsSinceFlush = 0
    private static var lastFlush: Int64 = 0

    static func record(_ event: String) {
        // Release builds keep no persistent probe log on the update path.
        _ = event
    }
}


/// Messages: added (to a history, scheduled, quick replies), edited and deleted, and ephemeral replacements; what hangs
/// off a message: polls, media and web pages, pins, views, reactions, transcriptions, extended media; drafts and
/// delivery reports.
extension ReplayContext {
    private var allowsSupplementaryNativeHistory: Bool {
        guard !self.postbox.jerkgramHistoryIsMainProcess,
              let state = self.transaction.getState() as? AuthorizedAccountState,
              state.peerId == self.accountPeerId, !state.isTestingEnvironment else { return false }
        return true
    }
    private var nativeHistoryCaptureAllowed: Bool {
        if self.jerkgramArchiveCaptureTicket != nil {
            return JerkgramCaptureRecorder.nativeHistoryIsCurrent(self.jerkgramArchiveCaptureTicket)
        }
        return self.allowsSupplementaryNativeHistory
    }

    private func preserveJerkgramMediaAfterCommit(_ message: Message) {
        let accountPeerId = self.accountPeerId.toInt64()
        let mediaBox = self.mediaBox
        let ticket = self.jerkgramArchiveCaptureTicket
        let supplementary = self.allowsSupplementaryNativeHistory
        self.transaction.afterCommit {
            ghostBaseScheduleDeletedMediaPreservation(accountPeerId: accountPeerId,
                mediaBox: mediaBox, message: message, captureTicket: ticket, supplementaryAuthorized: supplementary)
        }
    }
    private func recordJerkgramCapture(accountPeerId: Int64, chatPeerId: Int64, kind: JerkgramEventKind,
                                        senderPeerId: Int64?, messageNamespace: Int32?, messageId: Int32?,
                                        observedAtMs: Int64, payload: JerkgramEventPayload) {
        guard let ticket = self.jerkgramArchiveCaptureTicket, accountPeerId == self.accountPeerId.toInt64() else { return }
        // Copy value fields only: no transaction/ReplayContext retained. The
        // canonical archive receives a committed observation, not a pre-commit
        // replay, and the ticket still fences explicit clear/logout races.
        self.transaction.afterCommit {
            JerkgramCaptureRecorder.record(ticket: ticket, chatPeerId: chatPeerId, kind: kind,
                senderPeerId: senderPeerId, messageNamespace: messageNamespace, messageId: messageId,
                observedAtMs: observedAtMs, payload: payload)
        }
    }

    func applyAddMessages(_ messages: [StoreMessage], _ location: AddMessagesLocation) {
        let atTheTop = location == .UpperHistoryBlock || location == .InOrder
        if atTheTop {
            for message in messages {
                if case let .Id(id) = message.id {
                    if let threadId = message.threadId {
                        for media in message.media {
                            if let action = media as? TelegramMediaAction {
                                switch action.action {
                                case .topicCreated:
                                    transaction.removeHole(peerId: id.peerId, threadId: threadId, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 1 ... id.id)
                                case let .topicEdited(components):
                                    self.applyEditForumTopic(id.peerId, threadId, components)
                                default:
                                    break
                                }
                            }
                        }

                        if id.peerId.namespace == Namespaces.Peer.CloudChannel {
                            if !transaction.messageExists(id: id) {
                                addMessageThreadStatsDifference(threadKey: MessageThreadKey(peerId: message.id.peerId, threadId: threadId), remove: 0, addedMessagePeer: message.authorId, addedMessageId: id, isOutgoing: !message.flags.contains(.Incoming))
                            }
                        }

                        if message.flags.contains(.Incoming) {
                            if var data = transaction.getMessageHistoryThreadInfo(peerId: id.peerId, threadId: threadId)?.data.get(MessageHistoryThreadData.self) {
                                var combinedMaxIncomingReadId = data.maxIncomingReadId
                                if let maxId = readInboxCloudMessageIds[id.peerId] {
                                    combinedMaxIncomingReadId = max(combinedMaxIncomingReadId, maxId)
                                } else if let groupReadState = transaction.getCombinedPeerReadState(id.peerId), let state = groupReadState.states.first(where: { $0.0 == Namespaces.Message.Cloud })?.1, case let .idBased(maxIncomingReadId, _, _, _, _) = state {
                                    combinedMaxIncomingReadId = max(combinedMaxIncomingReadId, maxIncomingReadId)
                                }

                                if combinedMaxIncomingReadId != 0 && id.id >= data.maxKnownMessageId {
                                    data.maxKnownMessageId = id.id
                                    data.incomingUnreadCount += 1

                                    if let entry = StoredMessageHistoryThreadInfo(data) {
                                        transaction.setMessageHistoryThreadInfo(peerId: id.peerId, threadId: threadId, info: entry)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // A difference folds the edit of a message created in its range into `new_messages` (the message with its edit
        // date, no `updateEditMessage`), so the in-order store of an edited message is an edit too: a fetch in flight
        // stores it in its older answer's place (`recordMessageEdit`, as `applyEditMessage`). Only in-order delivery: a
        // dialog's top (`.UpperHistoryBlock`) or a `.Random` copy may be older than an edit recorded meanwhile.
        if location == .InOrder {
            for message in messages where message.attributes.contains(where: { $0 is EditedMessageAttribute }) {
                transaction.recordMessageEdit(message)
            }
        }

        var messages = messages

        if atTheTop {
            // A stored draft's row goes to the first message by its author that replaces it, once per replay
            // (`liveTypingDraftStableIdsTakenByMessages`). Anyone else's message (the account's own, sent from another
            // device) cancels the draft without turning the partial reply into it.
            let takeDraftRow: (Int, UInt32, PeerId) -> Void = { index, stableId, authorId in
                guard authorId == messages[index].authorId, self.liveTypingDraftStableIdsTakenByMessages.insert(stableId).inserted else {
                    return
                }
                messages[index] = messages[index].withUpdatedCustomStableId(stableId)
            }
            for i in 0 ..< messages.count {
                let message = messages[i]
                let chatPeerId = message.id.peerId
                let key = PeerAndThreadId(peerId: chatPeerId, threadId: message.threadId)
                let allKey = PeerAndThreadId(peerId: chatPeerId, threadId: nil)

                // The draft ends with its author's message: an update the server delivers after it, dated no later,
                // must not start the draft again. Recorded for the draft's own ids only, under both keys a thread
                // draft is stored at, so another topic's peer-wide copy is not ended by it.
                let endDraft: (Int64, PeerId) -> Void = { id, authorId in
                    guard authorId == message.authorId else {
                        return
                    }
                    self.liveTypingDraftIdsEndedByMessages[key, default: [:]][id] = message.timestamp + liveTypingDraftMessageEndSlack
                    self.liveTypingDraftIdsEndedByMessages[allKey, default: [:]][id] = message.timestamp + liveTypingDraftMessageEndSlack
                }
                // A stop ends its draft whoever the message is from; the `.cancel` below replaces it in both lists, the
                // peer-wide one holding every topic's stops.
                for (stopKey, updates) in [(key, liveTypingDraftUpdates[key]), (allKey, liveTypingDraftUpdates[allKey])] {
                    for update in updates ?? [] {
                        if case let .stop(randomId, timestamp) = update {
                            self.liveTypingDraftIdsEndedByMessages[stopKey, default: [:]][randomId] = timestamp + liveTypingDraftStopSlack
                        }
                    }
                }
                if let discarded = liveTypingDraftUpdates[key] {
                    for update in discarded {
                        if case let .update(value) = update {
                            endDraft(value.id, value.authorId)
                        }
                    }
                    if let currentDraft = transaction.getCurrentTypingDraft(location: key) {
                        endDraft(currentDraft.id, currentDraft.authorId)
                        // The draft's last update came in this batch too: the message still takes over the row on
                        // screen, or the reply would be drawn anew and its reveal start again.
                        takeDraftRow(i, currentDraft.stableId, currentDraft.authorId)
                    }
                    liveTypingDraftUpdates[key] = [.cancel(updatedTimestamp: message.timestamp)]
                    liveTypingDraftUpdates[allKey] = [.cancel(updatedTimestamp: message.timestamp)]
                } else if let currentDraft = transaction.getCurrentTypingDraft(location: key) {
                    endDraft(currentDraft.id, currentDraft.authorId)
                    liveTypingDraftUpdates[key] = [.cancel(updatedTimestamp: message.timestamp)]
                    liveTypingDraftUpdates[allKey] = [.cancel(updatedTimestamp: message.timestamp)]
                    takeDraftRow(i, currentDraft.stableId, currentDraft.authorId)
                }
            }
        }

        let _ = transaction.addMessages(messages, location: location)
        if atTheTop {
            jerkgramIncludeBotMessagePeers(transaction: transaction, accountPeerId: accountPeerId, messages: messages)
        }
        if atTheTop {
            for message in messages {
                let chatPeerId = message.id.peerId
                if let authorId = message.authorId {
                    let activityValue: PeerInputActivity? = nil
                    if updatedTypingActivities[PeerActivitySpace(peerId: chatPeerId, category: .global)] == nil {
                        updatedTypingActivities[PeerActivitySpace(peerId: chatPeerId, category: .global)] = [authorId: activityValue]
                    } else {
                        updatedTypingActivities[PeerActivitySpace(peerId: chatPeerId, category: .global)]![authorId] = activityValue
                    }
                    if let threadId = message.threadId {
                        if updatedTypingActivities[PeerActivitySpace(peerId: chatPeerId, category: .thread(threadId))] == nil {
                            updatedTypingActivities[PeerActivitySpace(peerId: chatPeerId, category: .thread(threadId))] = [authorId: activityValue]
                        } else {
                            updatedTypingActivities[PeerActivitySpace(peerId: chatPeerId, category: .thread(threadId))]![authorId] = activityValue
                        }

                    }
                }

                if case let .Id(id) = message.id {
                    let peerIdAndMessageNamespace = PeerIdAndMessageNamespace(peerId: id.peerId, namespace: id.namespace)

                    if let currentId = topUpperHistoryBlockMessages[peerIdAndMessageNamespace] {
                        if currentId < id.id {
                            topUpperHistoryBlockMessages[peerIdAndMessageNamespace] = id.id
                        }
                    } else {
                        topUpperHistoryBlockMessages[peerIdAndMessageNamespace] = id.id
                    }

                    for media in message.media {
                        if let action = media as? TelegramMediaAction {
                            if message.id.peerId.namespace == Namespaces.Peer.CloudGroup, case let .groupMigratedToChannel(channelId) = action.action {
                                transaction.updatePeerCachedData(peerIds: [channelId], update: { peerId, current in
                                    var current = current as? CachedChannelData ?? CachedChannelData()
                                    if current.associatedHistoryMessageId == nil {
                                        current = current.withUpdatedMigrationReference(ChannelMigrationReference(maxMessageId: id))
                                    }
                                    return current
                                })
                            }
                            switch action.action {
                            case let .setChatTheme(chatTheme):
                                transaction.updatePeerCachedData(peerIds: [message.id.peerId], update: { peerId, current in
                                    var current = current
                                    if current == nil {
                                        if peerId.namespace == Namespaces.Peer.CloudUser {
                                            current = CachedUserData()
                                        } else if peerId.namespace == Namespaces.Peer.CloudGroup {
                                            current = CachedGroupData()
                                        } else if peerId.namespace == Namespaces.Peer.CloudChannel {
                                            current = CachedChannelData()
                                        }
                                    }
                                    if let cachedData = current as? CachedUserData {
                                        return cachedData.withUpdatedChatTheme(!chatTheme.isEmpty ? chatTheme : nil)
                                    } else if let cachedData = current as? CachedGroupData {
                                        return cachedData.withUpdatedChatTheme(!chatTheme.isEmpty ? chatTheme : nil)
                                    } else if let cachedData = current as? CachedChannelData {
                                        return cachedData.withUpdatedChatTheme(!chatTheme.isEmpty ? chatTheme : nil)
                                    } else {
                                        return current
                                    }
                                })
                            case .groupCreated, .channelMigratedFromGroup:
                                let holesAtHistoryStart = transaction.getHole(containing: MessageId(peerId: chatPeerId, namespace: Namespaces.Message.Cloud, id: id.id - 1))
                                for (space, _) in holesAtHistoryStart {
                                    transaction.removeHole(peerId: chatPeerId, threadId: nil, namespace: Namespaces.Message.Cloud, space: MessageHistoryHoleOperationSpace(space), range: 1 ... id.id)
                                }
                            case let .setChatWallpaper(wallpaper, _):
                                if message.authorId == accountPeerId {
                                    transaction.updatePeerCachedData(peerIds: [message.id.peerId], update: { peerId, current in
                                        var current = current
                                        if current == nil {
                                            if peerId.namespace == Namespaces.Peer.CloudUser {
                                                current = CachedUserData()
                                            }
                                        }
                                        if let cachedData = current as? CachedUserData {
                                            return cachedData.withUpdatedWallpaper(wallpaper)
                                        } else {
                                            return current
                                        }
                                    })
                                }
                            case let .copyProtectionToggle(_, newValue):
                                transaction.updatePeerCachedData(peerIds: [message.id.peerId], update: { peerId, current in
                                    if let previous = current as? CachedUserData {
                                        var updatedFlags = previous.flags
                                        if newValue {
                                            updatedFlags.insert(.copyProtectionEnabled)
                                        } else {
                                            updatedFlags.remove(.copyProtectionEnabled)
                                        }
                                        return previous.withUpdatedFlags(updatedFlags)
                                    }
                                    return current
                                })
                            default:
                                break
                            }
                        }
                    }

                    if message.flags.contains(.Incoming), let authorId = message.authorId {
                        for attribute in message.attributes {
                            if let attribute = attribute as? GuestChatMessageAttribute, attribute.peerId == accountPeerId {
                                recentlyUsedGuestChatBots.insert(authorId)
                                break
                            }
                        }
                    }
                }
                if !message.flags.contains(.Incoming) && !message.flags.contains(.Unsent) {
                    if message.id.peerId.namespace == Namespaces.Peer.CloudChannel {
                        slowModeLastMessageTimeouts[message.id.peerId] = max(slowModeLastMessageTimeouts[message.id.peerId] ?? 0, message.timestamp)
                    }
                }

                if !message.flags.contains(.Incoming), message.forwardInfo == nil {
                    if [Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel].contains(message.id.peerId.namespace), let peer = transaction.getPeer(message.id.peerId), peer.isCopyProtectionEnabled {

                    } else if message.id.peerId.namespace == Namespaces.Peer.CloudUser, let cachedUserData = transaction.getPeerCachedData(peerId: message.id.peerId) as? CachedUserData, cachedUserData.flags.contains(.copyProtectionEnabled) || cachedUserData.flags.contains(.myCopyProtectionEnabled) {

                    } else {
                        inner: for media in message.media {
                            if let file = media as? TelegramMediaFile {
                                for attribute in file.attributes {
                                    switch attribute {
                                        case let .Sticker(_, packReference, _):
                                            if let index = message.index, packReference != nil {
                                                if let (currentIndex, _) = recentlyUsedStickers[file.fileId] {
                                                    if currentIndex < index {
                                                        recentlyUsedStickers[file.fileId] = (index, file)
                                                    }
                                                } else {
                                                    recentlyUsedStickers[file.fileId] = (index, file)
                                                }
                                            }
                                        case .Animated:
                                            if let index = message.index {
                                                if let (currentIndex, _) = recentlyUsedGifs[file.fileId] {
                                                    if currentIndex < index {
                                                        recentlyUsedGifs[file.fileId] = (index, file)
                                                    }
                                                } else {
                                                    recentlyUsedGifs[file.fileId] = (index, file)
                                                }
                                            }
                                        default:
                                            break
                                    }
                                }
                                break inner
                            }
                        }
                    }
                }
            }
        }
    }
    
    func applyAddScheduledMessages(_ messages: [StoreMessage]) {
        for message in messages {
            if case let .Id(id) = message.id, let _ = transaction.getMessage(id) {
                transaction.updateMessage(id) { _ -> PostboxUpdateMessage in
                    return .update(message)
                }
            } else {
                let _ = transaction.addMessages(messages, location: .Random)
            }
        }
    }
    
    func applyAddQuickReplyMessages(_ messages: [StoreMessage]) {
        for message in messages {
            if case let .Id(id) = message.id, let _ = transaction.getMessage(id) {
                transaction.updateMessage(id) { _ -> PostboxUpdateMessage in
                    return .update(message)
                }
            } else {
                let _ = transaction.addMessages(messages, location: .Random)
            }
        }
    }
    
    func applyUpsertEphemeralReplacement(_ anchorMessageId: MessageId, _ message: StoreMessage) {
        upsertEphemeralReplacement(transaction: transaction, anchorMessageId: anchorMessageId, message: message)
    }
    
    func applyDeleteEphemeralMessages(_ peerId: PeerId, _ ids: [Int32]) {
        deleteEphemeralMessages(transaction: transaction, peerId: peerId, ids: ids)
    }
    
    func applyDeleteMessagesWithGlobalIds(_ ids: [Int32]) {
        // Keep the new counter invalidation and existing local archive capture.
        let attributed = transaction.messageIdsForGlobalIds(ids).count
        _internal_removeLocalSavedTagsGlobalIds(transaction: transaction, ids: ids)
        let ghostBaseMessageIds = transaction.messageIdsForGlobalIds(ids)
        let historyGeneration = JerkgramCaptureRecorder.nativeHistoryGeneration(self.jerkgramArchiveCaptureTicket)
            ?? jerkgramNativeHistoryGeneration(transaction: transaction)
        let ghostBaseSaveDeleted = self.nativeHistoryCaptureAllowed && ghostBaseMessageIds.allSatisfy { id in
            JerkgramRetentionRuntime.shouldCapture(
                accountPeerId: accountPeerId.toInt64(),
                chatPeerId: id.peerId.toInt64(),
                isSecretChat: id.peerId.namespace == Namespaces.Peer.SecretChat,
                legacyToggleKey: "jerkgram.Messages.SaveDeleted"
            )
        }

        if ghostBaseSaveDeleted {
            for id in ghostBaseMessageIds {
                transaction.updateMessage(id, update: { currentMessage in
                    if (currentMessage.attributes.first(where: { $0 is GhostBaseMessageAttribute }) as? GhostBaseMessageAttribute)?.isDeleted == true {
                        return .skip
                    }
                    self.preserveJerkgramMediaAfterCommit(currentMessage)
                    self.recordJerkgramCapture(
                        accountPeerId: accountPeerId.toInt64(),
                        chatPeerId: currentMessage.id.peerId.toInt64(),
                        kind: .deletedMessage,
                        senderPeerId: currentMessage.author?.id.toInt64(),
                        messageNamespace: currentMessage.id.namespace,
                        messageId: currentMessage.id.id,
                        observedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0),
                        payload: JerkgramEventPayload(text: currentMessage.text)
                    )
                    if !currentMessage.media.isEmpty {
                        self.recordJerkgramCapture(
                            accountPeerId: accountPeerId.toInt64(),
                            chatPeerId: currentMessage.id.peerId.toInt64(),
                            kind: .recoveredMedia,
                            senderPeerId: currentMessage.author?.id.toInt64(),
                            messageNamespace: currentMessage.id.namespace,
                            messageId: currentMessage.id.id,
                            observedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0),
                            payload: JerkgramEventPayload(
                                mediaKind: "message-media",
                                metadata: ["itemCount": String(currentMessage.media.count)]
                            )
                        )
                    }
                    var updatedAttributes = currentMessage.attributes
                    let originalText: String? = currentMessage.text.isEmpty
                        ? nil
                        : currentMessage.text
                    let attribute = (
                        updatedAttributes.first(
                            where: { $0 is GhostBaseMessageAttribute }
                        ) as? GhostBaseMessageAttribute
                    ).flatMap { previous in
                        historyGeneration == nil || previous.historyGeneration == historyGeneration ? previous : nil
                    } ?? GhostBaseMessageAttribute(
                        originalText: originalText,
                        editHistoryTexts: [],
                        editHistoryDates: [],
                        isDeleted: false,
                        deletedAt: 0,
                        originalEntities: currentMessage.textEntitiesAttribute?.entities ?? [],
                        historyGeneration: historyGeneration
                    )
                    updatedAttributes.removeAll(
                        where: { $0 is GhostBaseMessageAttribute }
                    )
                    updatedAttributes.append(
                        attribute.withUpdatedDeleted(
                            isDeleted: true,
                            deletedAt: currentMessage.timestamp,
                            observedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                        )
                    )

                    jerkgramIndexNativeHistoryCandidate(transaction: transaction, id: currentMessage.id)
                    return .update(StoreMessage(
                        id: currentMessage.id,
                        customStableId: nil,
                        globallyUniqueId: currentMessage.globallyUniqueId,
                        groupingKey: currentMessage.groupingKey,
                        threadId: currentMessage.threadId,
                        timestamp: currentMessage.timestamp,
                        flags: StoreMessageFlags(currentMessage.flags),
                        tags: currentMessage.tags,
                        globalTags: currentMessage.globalTags,
                        localTags: currentMessage.localTags,
                        forwardInfo: currentMessage.forwardInfo.flatMap(
                            StoreMessageForwardInfo.init
                        ),
                        authorId: currentMessage.author?.id,
                        text: currentMessage.text,
                        attributes: updatedAttributes,
                        media: currentMessage.media
                    ))
                })
            }
            GhostBaseRuntimeDiagnosticsV11G.record(
                "global-delete preserved=\(ghostBaseMessageIds.count)"
            )
        } else {
            var resourceIds: [MediaResourceId] = []
            transaction.deleteMessagesWithGlobalIds(
                ids,
                forEachMedia: { media in
                    addMessageMediaResourceIdsToRemove(
                        media: media,
                        resourceIds: &resourceIds
                    )
                }
            )
            if !resourceIds.isEmpty {
                let _ = mediaBox.removeCachedResources(
                    Array(Set(resourceIds)),
                    force: true
                ).start()
            }
            GhostBaseRuntimeDiagnosticsV11G.record(
                "global-delete removed=\(ids.count)"
            )
        }
        deletedMessageIds.append(contentsOf: ids.map { .global($0) })
        if attributed < Set(ids).count {
            forgetMessageCountersOfUnattributedIds(transaction: transaction)
        }
    }
    
    func applyDeleteMessages(_ ids: [MessageId]) {
        _internal_removeLocalSavedTagsMessages(transaction: transaction, ids: ids)
        let historyGeneration = JerkgramCaptureRecorder.nativeHistoryGeneration(self.jerkgramArchiveCaptureTicket)
            ?? jerkgramNativeHistoryGeneration(transaction: transaction)
        let ghostBaseSaveDeleted = self.nativeHistoryCaptureAllowed && ids.allSatisfy { id in
            JerkgramRetentionRuntime.shouldCapture(
                accountPeerId: accountPeerId.toInt64(),
                chatPeerId: id.peerId.toInt64(),
                isSecretChat: id.peerId.namespace == Namespaces.Peer.SecretChat,
                legacyToggleKey: "jerkgram.Messages.SaveDeleted"
            )
        }

        if ghostBaseSaveDeleted {
            for id in ids {
                guard let currentMessage = transaction.getMessage(id),
                      (currentMessage.attributes.first(where: { $0 is GhostBaseMessageAttribute }) as? GhostBaseMessageAttribute)?.isDeleted != true else {
                    continue
                }
                self.preserveJerkgramMediaAfterCommit(currentMessage)
                self.recordJerkgramCapture(
                        accountPeerId: accountPeerId.toInt64(),
                        chatPeerId: currentMessage.id.peerId.toInt64(),
                        kind: .deletedMessage,
                        senderPeerId: currentMessage.author?.id.toInt64(),
                        messageNamespace: currentMessage.id.namespace,
                        messageId: currentMessage.id.id,
                        observedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0),
                        payload: JerkgramEventPayload(text: currentMessage.text)
                )
                    if !currentMessage.media.isEmpty {
                        self.recordJerkgramCapture(
                            accountPeerId: accountPeerId.toInt64(),
                            chatPeerId: currentMessage.id.peerId.toInt64(),
                            kind: .recoveredMedia,
                            senderPeerId: currentMessage.author?.id.toInt64(),
                            messageNamespace: currentMessage.id.namespace,
                            messageId: currentMessage.id.id,
                            observedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0),
                            payload: JerkgramEventPayload(
                                mediaKind: "message-media",
                                metadata: ["itemCount": String(currentMessage.media.count)]
                            )
                        )
                    }
                var updatedAttributes = currentMessage.attributes
                let originalText: String? = currentMessage.text.isEmpty
                    ? nil
                    : currentMessage.text
                let attribute = (
                    updatedAttributes.first(
                        where: { $0 is GhostBaseMessageAttribute }
                    ) as? GhostBaseMessageAttribute
                ).flatMap { previous in
                    historyGeneration == nil || previous.historyGeneration == historyGeneration ? previous : nil
                } ?? GhostBaseMessageAttribute(
                    originalText: originalText,
                    editHistoryTexts: [],
                    editHistoryDates: [],
                    isDeleted: false,
                    deletedAt: 0,
                    originalEntities: currentMessage.textEntitiesAttribute?.entities ?? [],
                    historyGeneration: historyGeneration
                )
                updatedAttributes.removeAll(
                    where: { $0 is GhostBaseMessageAttribute }
                )
                updatedAttributes.append(
                    attribute.withUpdatedDeleted(
                        isDeleted: true,
                        deletedAt: currentMessage.timestamp,
                        observedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                    )
                )

                jerkgramIndexNativeHistoryCandidate(transaction: transaction, id: id)
                transaction.updateMessage(id, update: { currentMessage in
                    return .update(StoreMessage(
                        id: currentMessage.id,
                        customStableId: nil,
                        globallyUniqueId: currentMessage.globallyUniqueId,
                        groupingKey: currentMessage.groupingKey,
                        threadId: currentMessage.threadId,
                        timestamp: currentMessage.timestamp,
                        flags: StoreMessageFlags(currentMessage.flags),
                        tags: currentMessage.tags,
                        globalTags: currentMessage.globalTags,
                        localTags: currentMessage.localTags,
                        forwardInfo: currentMessage.forwardInfo.flatMap(
                            StoreMessageForwardInfo.init
                        ),
                        authorId: currentMessage.author?.id,
                        text: currentMessage.text,
                        attributes: updatedAttributes,
                        media: currentMessage.media
                    ))
                })
            }
            GhostBaseRuntimeDiagnosticsV11G.record(
                "local-delete preserved=\(ids.count)"
            )
        } else {
            _internal_deleteMessages(
                transaction: transaction,
                mediaBox: mediaBox,
                ids: ids,
                localSavedTagsAlreadyRemoved: true,
                manualAddMessageThreadStatsDifference: {
                    id, add, remove in
                    self.addMessageThreadStatsDifference(
                        threadKey: id,
                        remove: remove,
                        addedMessagePeer: nil,
                        addedMessageId: nil,
                        isOutgoing: false
                    )
                }
            )
            GhostBaseRuntimeDiagnosticsV11G.record(
                "local-delete removed=\(ids.count)"
            )
        }
        deletedMessageIds.append(
            contentsOf: ids.map { .messageId($0) }
        )
    }
    
    func applyUpdateMinAvailableMessage(_ id: MessageId) {
        _internal_removeLocalSavedTagsRange(transaction: transaction, peerId: id.peerId, namespaces: .just(Set([id.namespace])), scope: LocalSavedTagsDeletionScope(maxId: id.id))
        if let message = transaction.getMessage(id) {
            updatePeerChatInclusionWithMinTimestamp(transaction: transaction, id: id.peerId, minTimestamp: message.timestamp, forceRootGroupIfNotExists: false)
        }
        var resourceIds: [MediaResourceId] = []
        transaction.deleteMessagesInRange(peerId: id.peerId, namespace: id.namespace, minId: 1, maxId: id.id, forEachMedia: { media in
            addMessageMediaResourceIdsToRemove(media: media, resourceIds: &resourceIds)
        })
        if !resourceIds.isEmpty {
            let _ = mediaBox.removeCachedResources(Array(Set(resourceIds)), force: true).start()
        }
    }
    
    func applyEditMessage(_ id: MessageId, _ message: StoreMessage) {
        let localSavedTagsPrevious = id.peerId == accountPeerId && id.namespace == Namespaces.Message.Cloud ? transaction.getMessage(id) : nil
        var generatedEvent: (reactionAuthor: Peer, reaction: MessageReaction.Reaction, message: Message, timestamp: Int32)?
        transaction.updateMessage(id, update: { previousMessage in
            let peers: [PeerId:Peer] = previousMessage.peers.reduce([:], { current, value in
                var current = current
                current[value.0] = value.1
                return current
            })

            let mergedMessage = mergedServerMessageUpdate(previous: previousMessage, updated: message)
            var updatedAttributes = mergedMessage.attributes
            let historyGeneration = JerkgramCaptureRecorder.nativeHistoryGeneration(self.jerkgramArchiveCaptureTicket)
                ?? jerkgramNativeHistoryGeneration(transaction: transaction)
            let ghostBaseSaveEditHistory = self.nativeHistoryCaptureAllowed
                && JerkgramRetentionRuntime.shouldCapture(
                accountPeerId: accountPeerId.toInt64(),
                chatPeerId: id.peerId.toInt64(),
                isSecretChat: id.peerId.namespace == Namespaces.Peer.SecretChat,
                legacyToggleKey: "jerkgram.Messages.SaveEditHistory"
            )

            if let previousAttribute = previousMessage.attributes.first(
                where: { $0 is GhostBaseMessageAttribute }
            ) as? GhostBaseMessageAttribute {
                updatedAttributes.removeAll(
                    where: { $0 is GhostBaseMessageAttribute }
                )
                updatedAttributes.append(previousAttribute)
            }

            // Telegram captions and ordinary message bodies both live in message.text.
            // Keep empty -> caption and caption -> empty transitions as real versions.
            let previousEntities = previousMessage.textEntitiesAttribute?.entities ?? []
            let updatedEntities = (message.attributes.first(where: { $0 is TextEntitiesMessageAttribute }) as? TextEntitiesMessageAttribute)?.entities ?? []
            let previousInlineStickerFiles = (previousMessage.attributes.first(where: { $0 is EmbeddedMediaStickersMessageAttribute }) as? EmbeddedMediaStickersMessageAttribute)?.files ?? []
            // Capture text transitions and entity-only edits.
            if ghostBaseSaveEditHistory,
               (previousMessage.attributes.first(where: { $0 is GhostBaseMessageAttribute }) as? GhostBaseMessageAttribute)?.isDeleted != true,
               previousMessage.text != message.text || previousEntities != updatedEntities {
                self.recordJerkgramCapture(
                    accountPeerId: accountPeerId.toInt64(),
                    chatPeerId: id.peerId.toInt64(),
                    kind: .editedMessage,
                    senderPeerId: previousMessage.author?.id.toInt64(),
                    messageNamespace: id.namespace,
                    messageId: id.id,
                    observedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0),
                    payload: JerkgramEventPayload(
                        text: message.text,
                        previousText: previousMessage.text
                    )
                )
                // A history entry describes an edit event: `previousMessage`
                // is what existed before the edit, while the date shown above
                // that saved version must be the date on which it was changed.
                let editEventDate = (
                    message.attributes.first(
                        where: { $0 is EditedMessageAttribute }
                    ) as? EditedMessageAttribute
                )?.date ?? message.timestamp
                var attribute = previousMessage.attributes.first(
                    where: { $0 is GhostBaseMessageAttribute }
                ) as? GhostBaseMessageAttribute

                if attribute == nil || (historyGeneration != nil && attribute?.historyGeneration != historyGeneration) {
                    attribute = GhostBaseMessageAttribute(
                        originalText: previousMessage.text,
                        editHistoryTexts: [],
                        editHistoryDates: [],
                        isDeleted: false,
                        deletedAt: 0,
                        originalEntities: previousEntities,
                        historyGeneration: historyGeneration,
                        originalObservedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                    )
                }

                if let updatedAttribute = attribute?.withAddedEditVersion(
                    text: previousMessage.text,
                    date: editEventDate,
                    entities: previousEntities,
                    inlineStickerFiles: previousInlineStickerFiles,
                    observedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                ) {
                    updatedAttributes.removeAll(
                        where: { $0 is GhostBaseMessageAttribute }
                    )
                    updatedAttributes.append(updatedAttribute)
                    jerkgramIndexNativeHistoryCandidate(transaction: transaction, id: id)
                    GhostBaseRuntimeDiagnosticsV11G.record(
                        "edit-history peer=\(id.peerId.toInt64())"
                    )
                }
            }

            if let message = locallyRenderedMessage(message: message, peers: peers) {
                generatedEvent = reactionGeneratedEvent(previousMessage.reactionsAttribute, message.reactionsAttribute, message: message, transaction: transaction)
            }

            return .update(mergedMessage.withUpdatedAttributes(updatedAttributes))
        })
        if let previous = localSavedTagsPrevious, let current = transaction.getMessage(id), previous.timestamp != current.timestamp || previous.threadId != current.threadId {
            _ = transaction.updateLocalSavedTagsMetadata(selfPeerId: accountPeerId, messages: [LocalSavedTagMessage(id: current.id, timestamp: current.timestamp, threadId: current.threadId)])
        }
        transaction.recordMessageEdit(message)
        if let generatedEvent = generatedEvent {
            addedReactionEvents.append(generatedEvent)
        }
    }
    
    func applyUpdateMessagePoll(_ pollId: MediaId, _ apiPoll: Api.Poll?, _ results: Api.PollResults, _ messageId: MessageId?, _ threadId: Int64?) {
        // The message the update names, if it is not stored: its vote membership by id (min results say nothing). A
        // stored message's poll moves through the media update below.
        if let messageId, !transaction.messageExists(id: messageId), let hasUnseenVotes = TelegramMediaPollResults(apiResults: results).hasUnseenVotes {
            updateUnstoredMessageCounters(transaction: transaction, id: messageId, threadId: threadId, kinds: [.pollVote], isMember: hasUnseenVotes)
        }
        if let poll = transaction.getMedia(pollId) as? TelegramMediaPoll {
            var updatedPoll = poll
            let resultsMin: Bool
            switch results {
            case let .pollResults(pollResultsData):
                let flags = pollResultsData.flags
                resultsMin = (flags & (1 << 0)) != 0
            }
            if let apiPoll = apiPoll {
                switch apiPoll {
                case let .poll(pollData):
                    let (id, flags, question, answers, closePeriod, closeDate, pollHash, countries) = (pollData.id, pollData.flags, pollData.question, pollData.answers, pollData.closePeriod, pollData.closeDate, pollData.hash, pollData.countriesIso2)
                    let publicity: TelegramMediaPollPublicity
                    if (flags & (1 << 1)) != 0 {
                        publicity = .public
                    } else {
                        publicity = .anonymous
                    }
                    let kind: TelegramMediaPollKind
                    if (flags & (1 << 3)) != 0 {
                        kind = .quiz(multipleAnswers: (flags & (1 << 2)) != 0)
                    } else {
                        kind = .poll(multipleAnswers: (flags & (1 << 2)) != 0)
                    }
                    let openAnswers = (flags & (1 << 6)) != 0
                    let revotingDisabled = (flags & (1 << 7)) != 0
                    let shuffleAnswers = (flags & (1 << 8)) != 0
                    let hideResultsUntilClose = (flags & (1 << 9)) != 0
                    let isCreator = (flags & (1 << 10)) != 0
                    let restrictToSubscribers = (flags & (1 << 11)) != 0

                    let questionText: String
                    let questionEntities: [MessageTextEntity]
                    switch question {
                    case let .textWithEntities(textWithEntitiesData):
                        let (text, entities) = (textWithEntitiesData.text, textWithEntitiesData.entities)
                        questionText = text
                        questionEntities = messageTextEntitiesFromApiEntities(entities)
                    }

                    updatedPoll = TelegramMediaPoll(pollId: MediaId(namespace: Namespaces.Media.CloudPoll, id: id), publicity: publicity, kind: kind, text: questionText, textEntities: questionEntities, options: answers.map(TelegramMediaPollOption.init(apiOption:)), correctAnswers: nil, results: poll.results, isClosed: (flags & (1 << 0)) != 0, deadlineTimeout: closePeriod, deadlineDate: closeDate, pollHash: pollHash, openAnswers: openAnswers, revotingDisabled: revotingDisabled, shuffleAnswers: shuffleAnswers, hideResultsUntilClose: hideResultsUntilClose, isCreator: isCreator, attachedMedia: poll.attachedMedia, restrictToSubscribers: restrictToSubscribers, countries: countries ?? [])
                }
            }
            updatedPoll = updatedPoll.withUpdatedResults(TelegramMediaPollResults(apiResults: results), min: resultsMin)
            // A read of the message's votes here the server has not acknowledged: the update may predate it, so it is
            // kept seen (`messageCounterKeptOut`). An update naming no message is applied as it is.
            var keptOutMessage: Message?
            if let messageId, updatedPoll.results.hasUnseenVotes == true, transaction.getPendingMessageAction(type: .readReactionOrPollVote, id: messageId) != nil {
                updatedPoll = updatedPoll.withoutUnreadResults()
                keptOutMessage = transaction.getMessage(messageId)
            }
            updateMessageMedia(transaction: transaction, id: pollId, media: updatedPoll)
            if let keptOutMessage {
                messageCounterKeptOut(transaction: transaction, id: keptOutMessage.id, threadId: keptOutMessage.threadId, kind: .pollVote)
            }
        }
    }
    
    func applyUpdateMedia(_ id: MediaId, _ media: Media?) {
        recordUpdatedWebpage(id, media: media, into: &updatedWebpages)
        updateMessageMedia(transaction: transaction, id: id, media: media)
    }
    
    func applyUpdateMessagesPinned(_ messageIds: [MessageId], _ pinned: Bool) {
        for id in messageIds {
            transaction.updateMessage(id, update: { currentMessage in
                var tags = currentMessage.tags
                let attributes = currentMessage.attributes
                if pinned {
                    tags.insert(.pinned)
                } else {
                    tags.remove(.pinned)
                }

                if tags == currentMessage.tags {
                    return .skip
                }

                return .update(StoreMessage(updating: currentMessage, attributes: attributes, tags: tags))
            })
        }
    }
    
    func applyUpdateMessageImpressionCount(_ id: MessageId, _ count: Int32) {
        transaction.updateMessage(id, update: { currentMessage in
            var attributes = currentMessage.attributes
            loop: for j in 0 ..< attributes.count {
                if let attribute = attributes[j] as? ViewCountMessageAttribute {
                    attributes[j] = ViewCountMessageAttribute(count: max(attribute.count, Int(count)))
                    break loop
                }
            }
            return .update(StoreMessage(updating: currentMessage, attributes: attributes, tags: currentMessage.tags))
        })
    }
    
    /// A server draft (M6b task 8, owner: "Newer wins"): applied only when its date is at or after the local draft's
    /// timestamp, as `_internal_applyFetchedChatInputStates` guards a fetched one; an older one is skipped (logged) and the
    /// local draft goes on syncing. A draft without a date, or a chat without a local draft, is applied as before.
    func applyUpdateChatInputState(_ peerId: PeerId, _ threadId: Int64?, _ inputState: SynchronizeableChatInputState?, date: Int32?) {
        if let date {
            let stored: StoredPeerChatInterfaceState?
            if let threadId {
                stored = transaction.getPeerChatThreadInterfaceState(peerId, threadId: threadId)
            } else {
                stored = transaction.getPeerChatInterfaceState(peerId)
            }
            // A local clear keeps its time too (`localDraftTimestamp`; the truth server's drafts, finding C'; owner,
            // 2026-11-05: "Timestamp clears (Recommended)"): an older server draft does not undo it.
            if let data = stored?.data, let localTimestamp = (try? AdaptedPostboxDecoder().decode(InternalChatInterfaceState.self, from: data))?.localDraftTimestamp, date < localTimestamp {
                Logger.shared.log("State", "draft of \(peerId) thread \(String(describing: threadId)) dated \(date) is older than the local draft's \(localTimestamp): skipped")
                return
            }
        }
        // A server clear keeps its date, as a local one does.
        _internal_updateChatInputState(transaction: transaction, peerId: peerId, threadId: threadId, inputState: inputState, clearedAt: inputState == nil ? date : nil)
    }
    
    func applyUpdateMessageReactions(_ messageId: MessageId, _ threadId: Int64?, _ reactions: Api.MessageReactions) {
        if !transaction.messageExists(id: messageId) {
            // A message that is not stored: its reaction membership by id (min reactions carry no unread ones).
            if case let .messageReactions(messageReactionsData) = reactions, (messageReactionsData.flags & (1 << 0)) == 0 {
                updateUnstoredMessageCounters(transaction: transaction, id: messageId, threadId: threadId, kinds: [.reaction], isMember: ReactionsMessageAttribute(apiReactions: reactions).hasUnseen)
            }
            return
        }
        // A read of the message's reactions here the server has not acknowledged: the update may predate it, so it is
        // kept seen (`messageCounterKeptOut`).
        let readPending = transaction.getPendingMessageAction(type: .readReactionOrPollVote, id: messageId) != nil
        var keptOutThreadId: Int64??
        transaction.updateMessage(messageId, update: { currentMessage in
            var updatedReactions = ReactionsMessageAttribute(apiReactions: reactions)

            var attributes = currentMessage.attributes
            var added = false
            loop: for j in 0 ..< attributes.count {
                if let attribute = attributes[j] as? ReactionsMessageAttribute {
                    added = true
                    updatedReactions = attribute.withUpdatedResults(reactions)
                    if readPending && updatedReactions.hasUnseen {
                        updatedReactions = updatedReactions.withAllSeen()
                        keptOutThreadId = .some(currentMessage.threadId)
                    }

                    if updatedReactions == attribute {
                        return .skip
                    }
                    attributes[j] = updatedReactions
                    break loop
                }
            }
            if !added {
                if readPending && updatedReactions.hasUnseen {
                    updatedReactions = updatedReactions.withAllSeen()
                    keptOutThreadId = .some(currentMessage.threadId)
                }
                attributes.append(updatedReactions)
            }

            let tags = currentMessage.tags

            return .update(StoreMessage(updating: currentMessage, attributes: attributes, tags: tags))
        })
        if let keptOutThreadId {
            messageCounterKeptOut(transaction: transaction, id: messageId, threadId: keptOutThreadId, kind: .reaction)
        }
    }
    
    func applyUpdateAudioTranscription(_ messageId: MessageId, _ id: Int64, _ isPending: Bool, _ text: String) {
        transaction.updateMessage(messageId, update: { currentMessage in
            var attributes = currentMessage.attributes
            var found = false
            loop: for j in 0 ..< attributes.count {
                if let attribute = attributes[j] as? AudioTranscriptionMessageAttribute {
                    let accumulatedText = ghostBaseMergeTranscriptionTextV11H(previous: attribute.text, incoming: text)
                    attributes[j] = AudioTranscriptionMessageAttribute(id: id, text: accumulatedText, isPending: isPending, didRate: attribute.didRate, error: nil)
                    found = true
                    break loop
                }
            }
            if !found {
                attributes.append(AudioTranscriptionMessageAttribute(id: id, text: text, isPending: isPending, didRate: false, error: nil))
            }

            return .update(StoreMessage(updating: currentMessage, attributes: attributes, tags: currentMessage.tags))
        })
    }
    
    func applyUpdateExtendedMedia(_ messageId: MessageId, _ apiExtendedMedia: [Api.MessageExtendedMedia]) {
        transaction.updateMessage(messageId, update: { currentMessage in
            var media = currentMessage.media
            let invoice = media.first(where: { $0 is TelegramMediaInvoice }) as? TelegramMediaInvoice
            let paidContent = media.first(where: { $0 is TelegramMediaPaidContent }) as? TelegramMediaPaidContent

            var storeForwardInfo: StoreMessageForwardInfo?
            if let forwardInfo = currentMessage.forwardInfo {
                storeForwardInfo = StoreMessageForwardInfo(authorId: forwardInfo.author?.id, sourceId: forwardInfo.source?.id, sourceMessageId: forwardInfo.sourceMessageId, date: forwardInfo.date, authorSignature: forwardInfo.authorSignature, psaType: forwardInfo.psaType, flags: forwardInfo.flags)
            }

            let updatedExtendedMedia = apiExtendedMedia.compactMap { TelegramExtendedMedia(apiExtendedMedia: $0, peerId: messageId.peerId) }

            if let first = updatedExtendedMedia.first, case .full = first {
                if var invoice = invoice {
                    media = media.filter { !($0 is TelegramMediaInvoice) }
                    invoice = invoice.withUpdatedExtendedMedia(first)
                    media.append(invoice)
                }
                if var paidContent = paidContent {
                    media = media.filter { !($0 is TelegramMediaPaidContent) }
                    paidContent = paidContent.withUpdatedExtendedMedia(updatedExtendedMedia)
                    media.append(paidContent)
                }
            }

            // A full rebuild: the media changes, and StoreMessage(updating:attributes:tags:) keeps the stored media.
            return .update(StoreMessage(id: currentMessage.id, customStableId: nil, globallyUniqueId: currentMessage.globallyUniqueId, groupingKey: currentMessage.groupingKey, threadId: currentMessage.threadId, timestamp: currentMessage.timestamp, flags: StoreMessageFlags(currentMessage.flags), tags: currentMessage.tags, globalTags: currentMessage.globalTags, localTags: currentMessage.localTags, forwardInfo: storeForwardInfo, authorId: currentMessage.author?.id, text: currentMessage.text, attributes: currentMessage.attributes, media: media))
        })
    }
    
    /// widget-sandbox v0.2: the bot's edit of a stored message widget's state, nothing else of the message changed. The
    /// edit is recorded (`recordMessageEdit`), so a fill already in flight stores it in its older answer's place, as an
    /// `updateEditMessage` is. A message not stored, without a widget, or left as it was changes nothing.
    func applyUpdateMessageWidgetData(_ messageId: MessageId, chatData: MessageWidgetDataChange, publicData: MessageWidgetDataChange, publicDataHash: Int64?) {
        var edited: StoreMessage?
        transaction.updateMessage(messageId, update: { currentMessage in
            guard let widget = currentMessage.media.first(where: { $0 is TelegramMediaWidget }) as? TelegramMediaWidget else {
                return .skip
            }
            let updated = widget.withUpdatedState(chatData: chatData, publicData: publicData, publicDataHash: publicDataHash)
            if updated.isEqual(to: widget) {
                return .skip
            }
            let message = storeMessageReplacingWidget(currentMessage, widget: updated)
            edited = message
            return .update(message)
        })
        if let edited {
            transaction.recordMessageEdit(edited)
        }
    }

    func applyReportMessageDelivery(_ messageIds: [MessageId]) {
        reportMessageDelivery = Set(messageIds)
    }
}


// Dedicated derivative collection; no collision with Next archive collections
// 41–45 or upstream collection IDs. Only message identities, no copied text.
private let jerkgramNativeHistoryIndexCollection = applicationSpecificItemCacheCollectionId(57)
private struct JerkgramNativeHistoryIndexMarker: Codable { let version: Int }

private func jerkgramNativeHistoryIndexKey(_ id: MessageId) -> ValueBoxKey {
    let key = ValueBoxKey(length: 16)
    key.setInt64(0, value: id.peerId.toInt64())
    key.setInt32(8, value: id.namespace)
    key.setInt32(12, value: id.id)
    return key
}

func jerkgramIndexNativeHistoryCandidate(transaction: Transaction, id: MessageId) {
    if let entry = CodableEntry(JerkgramNativeHistoryIndexMarker(version: 1)) {
        transaction.putItemCacheEntry(id: ItemCacheEntryId(collectionId: jerkgramNativeHistoryIndexCollection,
            key: jerkgramNativeHistoryIndexKey(id)), entry: entry)
    }
}

private func jerkgramRemoveNativeHistoryIndex(transaction: Transaction, id: MessageId) {
    transaction.removeItemCacheEntry(id: ItemCacheEntryId(collectionId: jerkgramNativeHistoryIndexCollection,
        key: jerkgramNativeHistoryIndexKey(id)))
}

/// Non-content durable intent inside the exact account Postbox. A restarted
/// sweep can finish old rows without discarding any newer-generation capture.
private struct JerkgramNativeHistoryClearState: Codable {
    let generation: String
    let pending: Bool
}

private let jerkgramNativeHistoryClearKey = applicationSpecificPreferencesKey(0x4a4b)

private func jerkgramNativeHistoryClearState(transaction: Transaction) -> JerkgramNativeHistoryClearState? {
    return transaction.getPreferencesEntry(key: jerkgramNativeHistoryClearKey)?.get(JerkgramNativeHistoryClearState.self)
}

func jerkgramNativeHistoryGeneration(transaction: Transaction) -> String? {
    return jerkgramNativeHistoryClearState(transaction: transaction)?.generation
}

/// Remove only the custom history attribute from a still-live Telegram row;
/// retain current text, media, identities, flags, and every unrelated attribute.
/// A row explicitly marked retained/deleted is a local ghost copy and may be
/// removed by the user's local clear, without a server RPC.
private func jerkgramClearNativeMessageHistoryRow(transaction: Transaction, id: MessageId, generation: String) {
    guard let message = transaction.getMessage(id),
          let attribute = message.attributes.first(where: { $0 is GhostBaseMessageAttribute }) as? GhostBaseMessageAttribute else {
        jerkgramRemoveNativeHistoryIndex(transaction: transaction, id: id)
        return
    }
    guard attribute.historyGeneration != generation else { return }
    jerkgramRemoveNativeHistoryIndex(transaction: transaction, id: id)
    if attribute.isDeleted {
        transaction.deleteMessages([id], forEachMedia: nil)
    } else {
        transaction.updateMessage(id, update: { current in
            let kept = current.attributes.filter { !($0 is GhostBaseMessageAttribute) }
            return .update(StoreMessage(id: current.id, customStableId: nil,
                globallyUniqueId: current.globallyUniqueId, groupingKey: current.groupingKey,
                threadId: current.threadId, timestamp: current.timestamp, flags: StoreMessageFlags(current.flags),
                tags: current.tags, globalTags: current.globalTags, localTags: current.localTags,
                forwardInfo: current.forwardInfo.flatMap(StoreMessageForwardInfo.init), authorId: current.author?.id,
                text: current.text, attributes: kept, media: current.media))
        })
    }
}

func jerkgramClearNativeMessageHistoryPage(transaction: Transaction, after: MessageIndex?, generation: String) -> MessageIndex? {
    let page = transaction.scanMessageAttributesPage(after: after, limit: 128, matches: { _, attributes in
        attributes.contains { ($0 as? GhostBaseMessageAttribute).map { $0.historyGeneration != generation } ?? false }
    })
    for id in page.ids {
        jerkgramClearNativeMessageHistoryRow(transaction: transaction, id: id, generation: generation)
    }
    return page.next
}

private func jerkgramClearNativeHistoryIndexPage(transaction: Transaction, after: ValueBoxKey?, generation: String) -> ValueBoxKey? {
    let keys = transaction.itemCacheKeys(collectionId: jerkgramNativeHistoryIndexCollection, after: after, limit: 64)
    for key in keys {
        if key.length != 16 {
            transaction.removeItemCacheEntry(id: ItemCacheEntryId(collectionId: jerkgramNativeHistoryIndexCollection, key: key))
            continue
        }
        let id = MessageId(peerId: PeerId(key.getInt64(0)), namespace: key.getInt32(8), id: key.getInt32(12))
        jerkgramClearNativeMessageHistoryRow(transaction: transaction, id: id, generation: generation)
    }
    return keys.count == 64 ? keys.last : nil
}

/// Called only from the explicit Data & Backup action after its canonical
/// clear commits and publishes a new generation. Each page is a native
/// transaction; fresh-generation captures continue while the sweep yields.
public func jerkgramClearNativeMessageHistory(account: Account, generation: String) -> Signal<Bool, NoError> {
    return jerkgramSweepNativeMessageHistory(account: account, generation: generation, explicitStart: true)
}

private func jerkgramSweepNativeMessageHistory(account: Account, generation: String, explicitStart: Bool) -> Signal<Bool, NoError> {
    let queue = Queue.concurrentDefaultQueue()
    let peer = account.peerId
    let testing = account.testingEnvironment
    func sweepIndex(after: ValueBoxKey?) -> Signal<Bool, NoError> {
        return account.postbox.transaction { transaction -> (valid: Bool, next: ValueBoxKey?) in
            guard account.jerkgramArchiveAccessAllowed(),
                  let state = transaction.getState() as? AuthorizedAccountState,
                  state.peerId == peer, state.isTestingEnvironment == testing,
                  let saved = jerkgramNativeHistoryClearState(transaction: transaction),
                  saved.pending && saved.generation == generation else { return (false, nil) }
            let next = jerkgramClearNativeHistoryIndexPage(transaction: transaction, after: after, generation: generation)
            if next == nil {
                transaction.updatePreferencesEntry(key: jerkgramNativeHistoryClearKey, { _ in
                    PreferencesEntry(JerkgramNativeHistoryClearState(generation: generation, pending: false))
                })
            }
            return (true, next)
        }
        |> mapToSignal { result -> Signal<Bool, NoError> in
            guard result.valid else { return .single(false) }
            if let next = result.next { return sweepIndex(after: next) |> delay(0.025, queue: queue) }
            return .single(account.jerkgramArchiveAccessAllowed())
        }
    }
    func sweep(after: MessageIndex?, first: Bool) -> Signal<Bool, NoError> {
        return account.postbox.transaction { transaction -> (valid: Bool, next: MessageIndex?) in
            guard account.jerkgramArchiveAccessAllowed(),
                  let state = transaction.getState() as? AuthorizedAccountState,
                  state.peerId == peer, state.isTestingEnvironment == testing else { return (false, nil) }
            if first && explicitStart {
                // Install marker and first page in the same native transaction.
                transaction.updatePreferencesEntry(key: jerkgramNativeHistoryClearKey, { _ in
                    PreferencesEntry(JerkgramNativeHistoryClearState(generation: generation, pending: true))
                })
            } else {
                guard let saved = jerkgramNativeHistoryClearState(transaction: transaction),
                      saved.pending && saved.generation == generation else { return (false, nil) }
            }
            let next = jerkgramClearNativeMessageHistoryPage(transaction: transaction, after: after, generation: generation)
            return (true, next)
        }
        |> mapToSignal { result -> Signal<Bool, NoError> in
            guard result.valid else { return .single(false) }
            if let next = result.next { return sweep(after: next, first: false) |> delay(0.025, queue: queue) }
            return sweepIndex(after: nil)
        }
    }
    return sweep(after: nil, first: true)
}

/// Resume only explicitly persisted user clear intents. Never manufacture a
/// cleanup generation on ambiguous owner/defaults or read-only extensions.
func jerkgramResumeNativeMessageHistoryClear(account: Account) -> Signal<Never, NoError> {
    let peer = account.peerId.toInt64()
    return account.postbox.transaction { transaction -> String? in
        guard account.jerkgramArchiveAccessAllowed(),
              let saved = jerkgramNativeHistoryClearState(transaction: transaction),
              saved.pending else { return nil }
        return saved.generation
    }
    |> mapToSignal { generation -> Signal<Never, NoError> in
        guard let generation else { return .complete() }
        guard let lease = JerkgramLocalStorageOperations.begin(accountPeerId: peer) else {
            return (Signal<Never, NoError>.complete() |> delay(1.0, queue: Queue.concurrentDefaultQueue()))
                |> then(jerkgramResumeNativeMessageHistoryClear(account: account))
        }
        return jerkgramSweepNativeMessageHistory(account: account, generation: generation, explicitStart: false)
        |> ignoreValues
        |> afterCompleted { JerkgramLocalStorageOperations.end(accountPeerId: peer, lease: lease) }
        |> afterDisposed { JerkgramLocalStorageOperations.end(accountPeerId: peer, lease: lease) }
    }
}


public struct JerkgramNativeHistoryPortablePage {
    public let rows: [JerkgramNativeHistoryPortableRow]
    public let next: MessageIndex?
}

/// Read only explicitly retained cloud-message attributes from the exact
/// accepted account. No raw native messages/peer/session payloads are exported.
public func jerkgramPortableNativeHistoryPage(account: Account, after: MessageIndex?, admission: JerkgramArchiveFolderAdmission) -> Signal<JerkgramNativeHistoryPortablePage?, NoError> {
    return account.postbox.transaction { transaction -> JerkgramNativeHistoryPortablePage? in
        return admission.execute { () -> JerkgramNativeHistoryPortablePage? in
            guard account.jerkgramArchiveAccessAllowed(), let state = transaction.getState() as? AuthorizedAccountState,
                  state.peerId == account.peerId, state.isTestingEnvironment == account.testingEnvironment,
                  !account.testingEnvironment else { return nil }
            if let entry = transaction.getPreferencesEntry(key: jerkgramNativeHistoryClearKey) {
                guard let clear = entry.get(JerkgramNativeHistoryClearState.self), !clear.pending else { return nil }
            }
            let page = transaction.scanMessageAttributesPage(after: after, limit: 64, matches: { id, attributes in
                id.namespace == Namespaces.Message.Cloud && id.peerId.namespace != Namespaces.Peer.SecretChat &&
                    attributes.contains { $0 is GhostBaseMessageAttribute }
            })
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            func entityJSON(_ entities: [MessageTextEntity]) -> String? {
                guard !entities.isEmpty, let bytes = try? encoder.encode(entities) else { return nil }
                return String(data: bytes, encoding: .utf8)
            }
            var rows: [JerkgramNativeHistoryPortableRow] = []
            for id in page.ids {
                guard let message = transaction.getMessage(id),
                      let attribute = message.attributes.first(where: { $0 is GhostBaseMessageAttribute }) as? GhostBaseMessageAttribute else { continue }
                // The native writer bounds its recent versions. Reject an
                // impossible legacy array rather than silently truncate it.
                guard attribute.editHistoryTexts.count <= 64 else { return nil }
                let observationsAligned = attribute.editObservedAtMs.count == attribute.editHistoryTexts.count
                let datesAligned = attribute.editHistoryDates.count == attribute.editHistoryTexts.count
                let versions = attribute.editHistoryTexts.enumerated().map { index, text in
                    JerkgramNativeHistoryPortableVersion(text: text,
                        observedAtMs: observationsAligned ? attribute.editObservedAtMs[index] : nil,
                        legacyDate: datesAligned ? attribute.editHistoryDates[index] : nil,
                        entities: entityJSON(attribute.entitiesForEditVersion(index)))
                }
                let original = attribute.originalText.map {
                    JerkgramNativeHistoryPortableVersion(text: $0, observedAtMs: attribute.originalObservedAtMs,
                        legacyDate: nil, entities: entityJSON(attribute.originalEntities))
                }
                rows.append(JerkgramNativeHistoryPortableRow(accountPeerId: account.peerId.toInt64(),
                    chatPeerId: id.peerId.toInt64(), namespace: id.namespace, messageId: id.id,
                    senderPeerId: message.author?.id.toInt64(), currentText: message.text, deleted: attribute.isDeleted,
                    deletedObservedAtMs: attribute.deletedObservedAtMs, legacyDeletedAt: attribute.deletedAt,
                    original: original, versions: versions, currentEntities: entityJSON(message.textEntitiesAttribute?.entities ?? [])))
            }
            return JerkgramNativeHistoryPortablePage(rows: rows, next: page.next)
        } ?? nil
    }
}

enum JerkgramNativeHistoryExpiry {
    case unchanged
    case removeRetainedRow
    case replaceAttribute(GhostBaseMessageAttribute?)
}

/// Called with a verified finite policy; undated and mixed legacy edit
/// arrays are preserved. The live message body is never an expiry target.
func jerkgramNativeHistoryExpiry(_ attribute: GhostBaseMessageAttribute,
                                duration: JerkgramHistoryDuration, nowMs: Int64, currentText: String? = nil,
                                currentEntities: [MessageTextEntity]? = nil) -> JerkgramNativeHistoryExpiry {
    guard duration != .disabled, let milliseconds = duration.durationMs, nowMs > milliseconds else { return .unchanged }
    let cutoff = nowMs - milliseconds
    let count = attribute.editHistoryTexts.count
    if attribute.isDeleted, let observed = attribute.deletedObservedAtMs, observed > 0, observed < cutoff {
        // A retained row can also own older edit observations. Deleting the
        // row would erase independent unknown or still-live versions.
        let aligned = attribute.editObservedAtMs.count == count
            && attribute.editHistoryDates.count == count && attribute.editHistoryEntities.count == count
            && attribute.editHistorySnapshots.count == count
        let editsExpired = aligned && attribute.editObservedAtMs.allSatisfy { $0 > 0 && $0 < cutoff }
        let originalIsDeletionSnapshot = count == 0 && attribute.originalText == currentText
            && currentEntities.map { $0 == attribute.originalEntities } == true
        let originalExpired = attribute.originalText == nil || originalIsDeletionSnapshot
            || (attribute.originalObservedAtMs.map { $0 > 0 && $0 < cutoff } ?? false)
        if editsExpired && originalExpired { return .removeRetainedRow }
        return .unchanged
    }
    // A legacy entity/snapshot alignment or unknown timestamp must not be
    // guessed. Future capture into a fresh attr carries aligned arrays.
    guard count > 0, attribute.editObservedAtMs.count == count,
          attribute.editHistoryDates.count == count, attribute.editHistoryEntities.count == count,
          attribute.editHistorySnapshots.count == count,
          attribute.editObservedAtMs.allSatisfy({ $0 > 0 }),
          attribute.originalText == nil || (attribute.originalObservedAtMs ?? 0) > 0 else { return .unchanged }
    let kept = (0..<count).filter { attribute.editObservedAtMs[$0] >= cutoff }
    let originalExpired = attribute.originalObservedAtMs.map { $0 > 0 && $0 < cutoff } ?? false
    guard kept.count != count || originalExpired else { return .unchanged }
    if kept.isEmpty && !attribute.isDeleted { return .replaceAttribute(nil) }
    let replacementOriginal = originalExpired ? kept.first.map { attribute.editHistoryTexts[$0] } : attribute.originalText
    let replacementEntities = originalExpired ? (kept.first.map { attribute.editHistorySnapshots[$0].entities } ?? []) : attribute.originalEntities
    let replacementObservation = originalExpired ? kept.first.map { attribute.editObservedAtMs[$0] } : attribute.originalObservedAtMs
    return .replaceAttribute(GhostBaseMessageAttribute(
        originalText: replacementOriginal,
        editHistoryTexts: kept.map { attribute.editHistoryTexts[$0] },
        editHistoryDates: kept.map { attribute.editHistoryDates[$0] },
        isDeleted: attribute.isDeleted, deletedAt: attribute.deletedAt,
        originalEntities: replacementEntities,
        editHistoryEntities: kept.map { attribute.editHistoryEntities[$0] },
        editHistorySnapshots: kept.map { attribute.editHistorySnapshots[$0] },
        historyGeneration: attribute.historyGeneration, deletedObservedAtMs: attribute.deletedObservedAtMs,
        originalObservedAtMs: replacementObservation, editObservedAtMs: kept.map { attribute.editObservedAtMs[$0] }
    ))
}

private func jerkgramExpireNativeHistoryPage(transaction: Transaction, after: ValueBoxKey?,
                                    configuration: JerkgramRetentionConfiguration, nowMs: Int64) -> ValueBoxKey? {
    let keys = transaction.itemCacheKeys(collectionId: jerkgramNativeHistoryIndexCollection, after: after, limit: 64)
    for key in keys {
        guard key.length == 16 else { continue }
        let id = MessageId(peerId: PeerId(key.getInt64(0)), namespace: key.getInt32(8), id: key.getInt32(12))
        guard let message = transaction.getMessage(id),
              let attribute = message.attributes.first(where: { $0 is GhostBaseMessageAttribute }) as? GhostBaseMessageAttribute else {
            jerkgramRemoveNativeHistoryIndex(transaction: transaction, id: id)
            continue
        }
        let duration = configuration.effectivePolicy(chatPeerId: id.peerId.toInt64()).1.historyDuration
        switch jerkgramNativeHistoryExpiry(attribute, duration: duration, nowMs: nowMs, currentText: message.text,
            currentEntities: message.textEntitiesAttribute?.entities ?? []) {
        case .unchanged: break
        case .removeRetainedRow:
            jerkgramRemoveNativeHistoryIndex(transaction: transaction, id: id)
            transaction.deleteMessages([id], forEachMedia: nil)
        case let .replaceAttribute(replacement):
            if replacement == nil { jerkgramRemoveNativeHistoryIndex(transaction: transaction, id: id) }
            transaction.updateMessage(id, update: { current in
                var kept = current.attributes.filter { !($0 is GhostBaseMessageAttribute) }
                if let replacement { kept.append(replacement) }
                return .update(StoreMessage(id: current.id, customStableId: nil,
                    globallyUniqueId: current.globallyUniqueId, groupingKey: current.groupingKey,
                    threadId: current.threadId, timestamp: current.timestamp, flags: StoreMessageFlags(current.flags),
                    tags: current.tags, globalTags: current.globalTags, localTags: current.localTags,
                    forwardInfo: current.forwardInfo.flatMap(StoreMessageForwardInfo.init), authorId: current.author?.id,
                    text: current.text, attributes: kept, media: current.media))
            })
        }
    }
    return keys.count == 64 ? keys.last : nil
}

private func jerkgramNativeHistoryRetentionPass(account: Account) -> Signal<Never, NoError> {
    let peer = account.peerId
    let accountId = peer.toInt64()
    guard account.jerkgramArchiveAccessAllowed(),
          let policy = JerkgramRetentionRuntime.maintenancePolicy(accountPeerId: accountId),
          let lease = JerkgramLocalStorageOperations.begin(accountPeerId: accountId) else { return .complete() }
    let queue = Queue.concurrentDefaultQueue()
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    func sweep(after: ValueBoxKey?) -> Signal<Never, NoError> {
        return account.postbox.transaction { transaction -> ValueBoxKey? in
            guard account.jerkgramArchiveAccessAllowed(),
                  JerkgramRetentionRuntime.isCurrentHistoryMaintenancePolicy(policy),
                  let state = transaction.getState() as? AuthorizedAccountState,
                  state.peerId == peer, state.isTestingEnvironment == account.testingEnvironment,
                  jerkgramNativeHistoryClearState(transaction: transaction)?.pending != true else { return nil }
            return jerkgramExpireNativeHistoryPage(transaction: transaction, after: after,
                configuration: policy.configuration, nowMs: now)
        }
        |> mapToSignal { next -> Signal<Never, NoError> in
            guard let next else { return .complete() }
            return sweep(after: next) |> delay(0.05, queue: queue)
        }
    }
    return sweep(after: nil)
    |> afterCompleted { JerkgramLocalStorageOperations.end(accountPeerId: accountId, lease: lease) }
    |> afterDisposed { JerkgramLocalStorageOperations.end(accountPeerId: accountId, lease: lease) }
}

func managedJerkgramNativeHistoryRetention(account: Account) -> Signal<Never, NoError> {
    let poll = Signal<Never, NoError> { [weak account] subscriber in
        guard let account else { subscriber.putCompletion(); return EmptyDisposable }
        return jerkgramNativeHistoryRetentionPass(account: account).start(completed: subscriber.putCompletion)
    }
    return ((Signal<Never, NoError>.complete() |> suspendAwareDelay(2.0, queue: Queue.concurrentDefaultQueue()))
            |> then(poll |> then(.complete() |> suspendAwareDelay(6 * 60 * 60, granularity: 15 * 60, queue: Queue.concurrentDefaultQueue())))) |> restart
}

public func jerkgramRequestNativeHistoryRetention(account: Account) {
    Queue.concurrentDefaultQueue().after(1.0) { [weak account] in
        if let account { let _ = jerkgramNativeHistoryRetentionPass(account: account).startStandalone() }
    }
}
