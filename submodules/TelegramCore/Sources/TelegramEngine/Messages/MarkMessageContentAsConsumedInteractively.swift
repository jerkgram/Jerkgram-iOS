import Foundation
import Postbox
internal import TelegramApi
import SwiftSignalKit

func _internal_markMessageContentAsConsumedInteractively(accountPeerId: PeerId, postbox: Postbox, messageId: MessageId, jerkgramOptions: JerkgramOptions? = nil) -> Signal<Void, NoError> {
    return postbox.transaction { transaction -> Void in
        if let message = transaction.getMessage(messageId), message.flags.contains(.Incoming) {
            consumeMessageContent(transaction: transaction, accountPeerId: accountPeerId, message: message, target: nil, jerkgramOptions: jerkgramOptions)
        }
    }
}

func consumeMessageContent(transaction: Transaction, accountPeerId: PeerId, message: Message, target: JerkgramBurnTarget?, jerkgramOptions: JerkgramOptions? = nil) {
    let messageId = message.id
    var updateMessage = false
    var updatedAttributes = message.attributes

    for i in 0 ..< updatedAttributes.count {
        if let attribute = updatedAttributes[i] as? ConsumableContentMessageAttribute {
            if !attribute.consumed {
                updatedAttributes[i] = ConsumableContentMessageAttribute(consumed: true)
                updateMessage = true

                if message.id.peerId.namespace == Namespaces.Peer.SecretChat {
                    if target == nil, let state = transaction.getPeerChatState(message.id.peerId) as? SecretChatState {
                        var layer: SecretChatLayer?
                        switch state.embeddedState {
                            case .terminated, .handshake:
                                break
                            case .basicLayer:
                                layer = .layer8
                            case let .sequenceBasedLayer(sequenceState):
                                layer = sequenceState.layerNegotiationState.activeLayer.secretChatLayer
                        }
                        if let layer = layer {
                            var globallyUniqueIds: [Int64] = []
                            if let globallyUniqueId = message.globallyUniqueId {
                                globallyUniqueIds.append(globallyUniqueId)
                                let updatedState = addSecretChatOutgoingOperation(transaction: transaction, peerId: message.id.peerId, operation: SecretChatOutgoingOperationContents.readMessagesContent(layer: layer, actionGloballyUniqueId: Int64.random(in: Int64.min ... Int64.max), globallyUniqueIds: globallyUniqueIds), state: state)
                                if updatedState != state {
                                    transaction.setPeerChatState(message.id.peerId, state: updatedState)
                                }
                            }
                        }
                    }
                } else {
                    let jerkgramReadGhostExtras = JerkgramGhostModePolicy.shared.shouldSuppress(accountPeerId: accountPeerId.toInt64(), peerId: message.id.peerId.toInt64(), flag: .readMessages)
                    let jerkgramShouldSuppressConsumedSync = jerkgramReadGhostExtras && message.id.peerId.namespace != Namespaces.Peer.SecretChat
                    if !jerkgramShouldSuppressConsumedSync {
                        addSynchronizeConsumeMessageContentsOperation(transaction: transaction, messageIds: [message.id])
                    }
                }
            }
        } else if let attribute = updatedAttributes[i] as? ConsumablePersonalMentionMessageAttribute, !attribute.consumed {
            transaction.setPendingMessageAction(type: .consumeUnseenPersonalMessage, id: messageId, action: ConsumePersonalMessageAction())
            updatedAttributes[i] = ConsumablePersonalMentionMessageAttribute(consumed: attribute.consumed, pending: true)
        }
    }

    let keepsTimedMedia = target == nil && JerkgramProtectedContentPolicy.keepsConsumedTimedMedia(message, options: jerkgramOptions)
    let timestamp = Int32(CFAbsoluteTimeGetCurrent() + NSTimeIntervalSince1970)
    if !keepsTimedMedia {
      for i in 0 ..< updatedAttributes.count {
        if let attribute = updatedAttributes[i] as? AutoremoveTimeoutMessageAttribute {
            if message.autoclearAttribute != nil { continue }
            if attribute.countdownBeginTime == nil || attribute.countdownBeginTime == 0 {
                let timeout: Int32 = target?.expiresOnConsumption == true ? 0 : mediaTimerTimeoutOnOpening(timeout: attribute.timeout, mediaDuration: message.secretMediaDuration)
                updatedAttributes[i] = AutoremoveTimeoutMessageAttribute(timeout: timeout, countdownBeginTime: timestamp)
                updateMessage = true

                if messageId.peerId.namespace == Namespaces.Peer.SecretChat {
                    var layer: SecretChatLayer?
                    let state = transaction.getPeerChatState(message.id.peerId) as? SecretChatState
                    if let state = state {
                        switch state.embeddedState {
                            case .terminated, .handshake:
                                break
                            case .basicLayer:
                                layer = .layer8
                            case let .sequenceBasedLayer(sequenceState):
                                layer = sequenceState.layerNegotiationState.activeLayer.secretChatLayer
                        }
                    }

                    if let state = state, let layer = layer, let globallyUniqueId = message.globallyUniqueId {
                        let updatedState = addSecretChatOutgoingOperation(transaction: transaction, peerId: messageId.peerId, operation: .readMessagesContent(layer: layer, actionGloballyUniqueId: Int64.random(in: Int64.min ... Int64.max), globallyUniqueIds: [globallyUniqueId]), state: state)
                        if updatedState != state {
                            transaction.setPeerChatState(messageId.peerId, state: updatedState)
                        }
                    }
                }
            }
        } else if let attribute = updatedAttributes[i] as? AutoclearTimeoutMessageAttribute {
            if attribute.countdownBeginTime == nil || attribute.countdownBeginTime == 0 {
                let timeout = mediaTimerTimeoutOnOpening(timeout: attribute.timeout, mediaDuration: message.secretMediaDuration)
                updatedAttributes[i] = AutoclearTimeoutMessageAttribute(timeout: timeout, countdownBeginTime: timestamp)
                updateMessage = true

                if messageId.peerId.namespace == Namespaces.Peer.SecretChat {
                    var layer: SecretChatLayer?
                    let state = transaction.getPeerChatState(message.id.peerId) as? SecretChatState
                    if let state = state {
                        switch state.embeddedState {
                            case .terminated, .handshake:
                                break
                            case .basicLayer:
                                layer = .layer8
                            case let .sequenceBasedLayer(sequenceState):
                                layer = sequenceState.layerNegotiationState.activeLayer.secretChatLayer
                        }
                    }

                    if let state = state, let layer = layer, let globallyUniqueId = message.globallyUniqueId {
                        let updatedState = addSecretChatOutgoingOperation(transaction: transaction, peerId: messageId.peerId, operation: .readMessagesContent(layer: layer, actionGloballyUniqueId: Int64.random(in: Int64.min ... Int64.max), globallyUniqueIds: [globallyUniqueId]), state: state)
                        if updatedState != state {
                            transaction.setPeerChatState(messageId.peerId, state: updatedState)
                        }
                    }
                }
            }
        }
      }
    }

    if updateMessage {
        transaction.updateMessage(message.id, update: { currentMessage in
            var storeForwardInfo: StoreMessageForwardInfo?
            if let forwardInfo = currentMessage.forwardInfo {
                storeForwardInfo = StoreMessageForwardInfo(authorId: forwardInfo.author?.id, sourceId: forwardInfo.source?.id, sourceMessageId: forwardInfo.sourceMessageId, date: forwardInfo.date, authorSignature: forwardInfo.authorSignature, psaType: forwardInfo.psaType, flags: forwardInfo.flags)
            }
            return .update(StoreMessage(id: currentMessage.id, customStableId: nil, globallyUniqueId: currentMessage.globallyUniqueId, groupingKey: currentMessage.groupingKey, threadId: currentMessage.threadId, timestamp: currentMessage.timestamp, flags: StoreMessageFlags(currentMessage.flags), tags: currentMessage.tags, globalTags: currentMessage.globalTags, localTags: currentMessage.localTags, forwardInfo: storeForwardInfo, authorId: currentMessage.author?.id, text: currentMessage.text, attributes: updatedAttributes, media: currentMessage.media))
        })
    }
}

func _internal_markReactionsOrPollVotesAsSeenInteractively(postbox: Postbox, messageId: MessageId) -> Signal<Void, NoError> {
    return postbox.transaction { transaction -> Void in
        if let message = transaction.getMessage(messageId), message.attributes.contains(where: { ($0 as? ReactionsMessageAttribute)?.hasUnseen == true }) || message.media.contains(where: { ($0 as? TelegramMediaPoll)?.results.hasUnseenVotes == true }) {
            var updateMessage = false
            var updatedAttributes = message.attributes
            var updatedMedia = message.media
            
            for i in 0 ..< updatedAttributes.count {
                if let attribute = updatedAttributes[i] as? ReactionsMessageAttribute, attribute.hasUnseen {
                    updatedAttributes[i] = attribute.withAllSeen()
                    updateMessage = true
                    
                    if message.id.peerId.namespace == Namespaces.Peer.SecretChat {
                    } else {
                        transaction.setPendingMessageAction(type: .readReactionOrPollVote, id: messageId, action: ReadReactionAction())
                    }
                }
            }
            for i in 0 ..< updatedMedia.count {
                if let poll = updatedMedia[i] as? TelegramMediaPoll {
                    updatedMedia[i] = poll.withoutUnreadResults()
                    updateMessage = true
                    
                    if message.id.peerId.namespace == Namespaces.Peer.SecretChat {
                    } else {
                        transaction.setPendingMessageAction(type: .readReactionOrPollVote, id: messageId, action: ReadReactionAction())
                    }
                }
            }
            
            if updateMessage {
                transaction.updateMessage(message.id, update: { currentMessage in
                    var storeForwardInfo: StoreMessageForwardInfo?
                    if let forwardInfo = currentMessage.forwardInfo {
                        storeForwardInfo = StoreMessageForwardInfo(authorId: forwardInfo.author?.id, sourceId: forwardInfo.source?.id, sourceMessageId: forwardInfo.sourceMessageId, date: forwardInfo.date, authorSignature: forwardInfo.authorSignature, psaType: forwardInfo.psaType, flags: forwardInfo.flags)
                    }
                    let tags = currentMessage.tags
                    return .update(StoreMessage(id: currentMessage.id, customStableId: nil, globallyUniqueId: currentMessage.globallyUniqueId, groupingKey: currentMessage.groupingKey, threadId: currentMessage.threadId, timestamp: currentMessage.timestamp, flags: StoreMessageFlags(currentMessage.flags), tags: tags, globalTags: currentMessage.globalTags, localTags: currentMessage.localTags, forwardInfo: storeForwardInfo, authorId: currentMessage.author?.id, text: currentMessage.text, attributes: updatedAttributes, media: updatedMedia))
                })
            }
        }
    }
}

/// The server's read of a message's contents. A cloud read clears its unseen reactions and votes too (the owner); a
/// secret chat's read only consumes.
func markMessageContentAsConsumedRemotely(transaction: Transaction, messageId: MessageId, consumeDate: Int32?, confirmedBurn: Bool = false, jerkgramOptions: JerkgramOptions? = nil) {
    if let message = transaction.getMessage(messageId) {
        let clearsReactionsAndVotes = messageId.peerId.namespace != Namespaces.Peer.SecretChat
        var updateMessage = false
        var updatedAttributes = message.attributes
        var updatedMedia = message.media
        let updatedTags = message.tags

        var singlePlay = message.flags.contains(.Incoming) && JerkgramBurnTarget.isSinglePlayRecording(message)
        if confirmedBurn, message.autoclearAttribute == nil,
           let index = updatedAttributes.firstIndex(where: { ($0 as? AutoremoveTimeoutMessageAttribute)?.timeout == viewOnceTimeout }),
           let marker = updatedAttributes[index] as? AutoremoveTimeoutMessageAttribute {
            // After the explicit receipt, expire only the attachment via the
            // cloud media timer, even if an earlier read update already replaced
            // the file with its expired placeholder. Preserve that read's date.
            singlePlay = true
            updatedAttributes[index] = AutoclearTimeoutMessageAttribute(timeout: viewOnceTimeout, countdownBeginTime: marker.countdownBeginTime)
        }
        var hasPlayback = false
        for i in 0 ..< updatedAttributes.count {
            if let attribute = updatedAttributes[i] as? ConsumableContentMessageAttribute {
                hasPlayback = true
                if !attribute.consumed || (singlePlay && !attribute.playbackAcknowledged) {
                    updatedAttributes[i] = ConsumableContentMessageAttribute(consumed: true, playbackAcknowledged: singlePlay)
                    updateMessage = true
                }
            } else if let attribute = updatedAttributes[i] as? ConsumablePersonalMentionMessageAttribute, !attribute.consumed {
                if attribute.pending {
                    transaction.setPendingMessageAction(type: .consumeUnseenPersonalMessage, id: messageId, action: nil)
                }
                updatedAttributes[i] = ConsumablePersonalMentionMessageAttribute(consumed: true, pending: false)
                updateMessage = true
            } else if clearsReactionsAndVotes, let attribute = updatedAttributes[i] as? ReactionsMessageAttribute, attribute.hasUnseen {
                updatedAttributes[i] = attribute.withAllSeen()
                updateMessage = true
            }
        }
        if singlePlay && !hasPlayback {
            updatedAttributes.append(ConsumableContentMessageAttribute(consumed: true, playbackAcknowledged: true))
            updateMessage = true
        }
        if clearsReactionsAndVotes {
            for i in 0 ..< updatedMedia.count {
                if let poll = updatedMedia[i] as? TelegramMediaPoll, poll.results.hasUnseenVotes == true {
                    updatedMedia[i] = poll.withoutUnreadResults()
                    updateMessage = true
                }
            }
        }
        
        let timestamp = Int32(CFAbsoluteTimeGetCurrent() + NSTimeIntervalSince1970)
        let countdownBeginTime = consumeDate ?? timestamp
        
        // An explicit burn is an opt-in destructive action and always overrides local retention.
        let jerkgramKeepOneTimeRemoteMedia = !confirmedBurn && JerkgramProtectedContentPolicy.keepsConsumedTimedMedia(message, options: jerkgramOptions)

        let hasSinglePlayMarker = message.minAutoremoveOrClearTimeout == viewOnceTimeout
        let separateMediaTimer = message.autoclearAttribute != nil
        var expireMedia = false
        for i in updatedAttributes.indices {
            let duration: Int32
            if let attribute = updatedAttributes[i] as? AutoclearTimeoutMessageAttribute {
                if jerkgramKeepOneTimeRemoteMedia {
                    if (attribute.countdownBeginTime ?? 0) != 0 {
                        updatedAttributes[i] = AutoclearTimeoutMessageAttribute(timeout: attribute.timeout, countdownBeginTime: nil)
                        updateMessage = true
                    }
                    continue
                }
                if let started = attribute.countdownBeginTime, started != 0 {
                    if confirmedBurn && !attribute.confirmedBurn {
                        updatedAttributes[i] = AutoclearTimeoutMessageAttribute(timeout: attribute.timeout, countdownBeginTime: started, confirmedBurn: true)
                        updateMessage = true
                    }
                    continue
                }
                duration = attribute.timeout
                updatedAttributes[i] = AutoclearTimeoutMessageAttribute(timeout: duration, countdownBeginTime: countdownBeginTime, confirmedBurn: confirmedBurn)
            } else if let attribute = updatedAttributes[i] as? AutoremoveTimeoutMessageAttribute {
                // A single-play marker can coexist with a chat deletion timer
                // of the same attribute type. Only the media timer belongs to
                // this receipt, including when it arrives before a manual burn.
                guard !confirmedBurn, !separateMediaTimer,
                      !hasSinglePlayMarker || attribute.timeout == viewOnceTimeout,
                      isMediaViewTimer(timeout: attribute.timeout, countdownBeginTime: attribute.countdownBeginTime, media: message.media) else { continue }
                if jerkgramKeepOneTimeRemoteMedia {
                    if (attribute.countdownBeginTime ?? 0) != 0 {
                        updatedAttributes[i] = AutoremoveTimeoutMessageAttribute(timeout: attribute.timeout, countdownBeginTime: nil)
                        updateMessage = true
                    }
                    continue
                }
                guard (attribute.countdownBeginTime ?? 0) == 0 else { continue }
                duration = attribute.timeout
                updatedAttributes[i] = AutoremoveTimeoutMessageAttribute(timeout: duration, countdownBeginTime: countdownBeginTime)
            } else {
                continue
            }
            updateMessage = true
            if duration == viewOnceTimeout || timestamp >= autoremoveExpiryTimestamp(countdownBeginTime: countdownBeginTime, timeout: duration) {
                expireMedia = true
            }
        }
        if expireMedia && message.id.peerId.namespace != Namespaces.Peer.SecretChat {
            for i in updatedMedia.indices {
                if updatedMedia[i] is TelegramMediaImage {
                    updatedMedia[i] = TelegramMediaExpiredContent(data: .image)
                } else if let file = updatedMedia[i] as? TelegramMediaFile {
                    updatedMedia[i] = TelegramMediaExpiredContent(data: file.isInstantVideo ? .videoMessage : (file.isVoice ? .voiceMessage : .file))
                }
            }
        }
        
        if updateMessage {
            transaction.updateMessage(message.id, update: { currentMessage in
                var storeForwardInfo: StoreMessageForwardInfo?
                if let forwardInfo = currentMessage.forwardInfo {
                    storeForwardInfo = StoreMessageForwardInfo(authorId: forwardInfo.author?.id, sourceId: forwardInfo.source?.id, sourceMessageId: forwardInfo.sourceMessageId, date: forwardInfo.date, authorSignature: forwardInfo.authorSignature, psaType: forwardInfo.psaType, flags: forwardInfo.flags)
                }
                return .update(StoreMessage(id: currentMessage.id, customStableId: nil, globallyUniqueId: currentMessage.globallyUniqueId, groupingKey: currentMessage.groupingKey, threadId: currentMessage.threadId, timestamp: currentMessage.timestamp, flags: StoreMessageFlags(currentMessage.flags), tags: updatedTags, globalTags: currentMessage.globalTags, localTags: currentMessage.localTags, forwardInfo: storeForwardInfo, authorId: currentMessage.author?.id, text: currentMessage.text, attributes: updatedAttributes, media: updatedMedia))
            })
        }
    }
}

