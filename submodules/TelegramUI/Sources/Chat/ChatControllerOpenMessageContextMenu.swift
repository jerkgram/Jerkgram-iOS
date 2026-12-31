import Foundation
import UIKit
import SwiftSignalKit
import TelegramCore
import ChatCompanion
import AsyncDisplayKit
import Display
import TelegramNotices
import ContextUI
import AccountContext
import ChatMessageItemView
import ChatMessageItemCommon
import ReactionSelectionNode
import EntityKeyboard
import TextNodeWithEntities
import PremiumUI
import TooltipUI
import TopMessageReactions
import TelegramNotices
import PresentationDataUtils
import ChatPresentationInterfaceState
import AppBundle
import AlertComponent
import ComponentFlow
import UndoUI
import TelegramPresentationData

private func useTimedMessageMenuAnchor(_ group: [EngineRawMessage], id: EngineMessage.Id) -> Bool {
    guard group.count == 1, let row = group.first, row.id == id, row.hasMediaViewTimer,
          row.media.count == 1, row.media[0] is TelegramMediaImage || row.media[0] is TelegramMediaFile else {
        return false
    }
    return row.containsSecretMedia || row.autoclearAttribute != nil
}

// Keep the real bubble in the native extraction hierarchy throughout
// presentation and dismissal. A portal can be the sole visible copy while
// the temporary source wrapper is faded out during the spring.
private func matchesMessageMenuGroup(_ group: [EngineRawMessage], _ expected: [(EngineMessage.Id, UInt32, UInt32)]) -> Bool {
    return group.elementsEqual(expected) { item, stamp in
        item.id == stamp.0 && item.stableId == stamp.1 && item.stableVersion == stamp.2
    }
}

private func useDirectMessageMenuTransition(_ messages: [EngineRawMessage], id: EngineMessage.Id, peerId: EnginePeer.Id?, protected: Bool) -> Bool {
    guard !protected, let peerId, peerId == id.peerId,
          peerId.namespace == Namespaces.Peer.CloudUser || peerId.namespace == Namespaces.Peer.CloudGroup || peerId.namespace == Namespaces.Peer.CloudChannel,
          !peerId.isTelegramNotifications, !peerId.isVerificationCodes,
          messages.contains(where: { $0.id == id }) else {
        return false
    }
    return messages.allSatisfy { item in
        guard item.id.peerId == peerId, item.id.namespace == Namespaces.Message.Cloud,
              !item.isCopyProtected(), !item.containsSecretMedia, item.minAutoremoveOrClearTimeout == nil else {
            return false
        }
        // Require group/channel metadata at the instant of extraction.
        // isCopyProtected() checks both the message flag and this peer.
        if peerId.namespace == Namespaces.Peer.CloudGroup && !(item.peers[peerId] is TelegramGroup) { return false }
        if peerId.namespace == Namespaces.Peer.CloudChannel && !(item.peers[peerId] is TelegramChannel) { return false }
        if item.attributes.contains(where: { $0 is RestrictedContentMessageAttribute || $0 is EphemeralMessageAttribute }) {
            return false
        }
        return !item.media.contains(where: { $0 is TelegramMediaExpiredContent || $0 is TelegramMediaAction || $0 is TelegramMediaPaidContent })
    }
}

extension ChatControllerImpl {
    func openMessageContextMenu(message: EngineMessage, selectAll: Bool, node: ASDisplayNode, frame: CGRect, anyRecognizer: UIGestureRecognizer?, location: CGPoint?) -> Void {
        if self.presentationInterfaceState.interfaceState.selectionState != nil {
            return
        }
        let presentationData = self.presentationData
        
        self.dismissAllTooltips()
        
        let recognizer: TapLongTapOrDoubleTapGestureRecognizer? = anyRecognizer as? TapLongTapOrDoubleTapGestureRecognizer
        let gesture: ContextGesture? = anyRecognizer as? ContextGesture
        if let messages = self.chatDisplayNode.historyNode.messageGroupInCurrentHistoryView(message.id) {
            (self.view.window as? WindowHost)?.cancelInteractiveKeyboardGestures()
            self.chatDisplayNode.cancelInteractiveKeyboardGestures()
            var updatedMessages = messages
            for i in 0 ..< updatedMessages.count {
                if updatedMessages[i].id == message.id {
                    let message = updatedMessages.remove(at: i)
                    updatedMessages.insert(message, at: 0)
                    break
                }
            }
            
            guard let topMessage = updatedMessages.first else {
                return
            }

            let local = self.usesLocalSavedTagPicker
            let generation = self.context.account.jerkgramOptions.tagsGeneration
            let ids = self.presentationInterfaceState.interfaceState.selectionState.map { Array($0.selectedIds) }
                ?? (selectAll ? messages.map { $0.id } : [message.id])
            let selection: Signal<(reactions: Set<MessageReaction.Reaction>, files: Set<EngineMedia.Id>), NoError>
            if local {
                selection = LocalSavedTagsService(account: self.context.account).selectedEmoji(messageIds: ids)
                |> map { symbols in
                    let values = Set(symbols.map { MessageReaction.Reaction.localTagReaction($0) })
                    return (values, Set(values.compactMap { $0.localTagFileId }))
                }
            } else {
                selection = peerMessageSelectedReactions(context: self.context, message: EngineMessage(topMessage))
            }
            let canBypassReactionRestrictions = canBypassRestrictions(chatPresentationInterfaceState: self.presentationInterfaceState)

            let _ = combineLatest(queue: .mainQueue(),
                self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.context.account.peerId)),
                contextMenuForChatPresentationInterfaceState(chatPresentationInterfaceState: self.presentationInterfaceState, context: self.context, messages: updatedMessages, controllerInteraction: self.controllerInteraction, selectAll: selectAll, interfaceInteraction: self.interfaceInteraction, messageNode: node as? ChatMessageItemView, authorActions: self.jerkgramAuthorActions(topMessage), burnAction: topMessage.id == message.id ? self.jerkgramBurnAction(topMessage) : nil),
                peerMessageAllowedReactions(context: self.context, message: topMessage, ignoreDefault: canBypassReactionRestrictions),
                selection,
                local ? tagMessageReactions(context: self.context, subPeerId: nil, local: true) : topMessageReactions(context: self.context, message: topMessage, subPeerId: self.chatLocation.threadId.flatMap(EnginePeer.Id.init), ignoreDefault: canBypassReactionRestrictions),
                ApplicationSpecificNotice.getChatTextSelectionTips(accountManager: self.context.sharedContext.accountManager)
            ).startStandalone(next: { [weak self] peer, actions, allowedReactionsAndStars, selectedReactions, topReactions, chatTextSelectionTips in
                guard let self else {
                    return
                }
                
                var (allowedReactions, _) = allowedReactionsAndStars
                
                guard local == self.usesLocalSavedTagPicker,
                      !local || (!self.context.isPremium && generation == self.context.account.jerkgramOptions.tagsGeneration) else { return }
                var actions = actions
                switch actions.content {
                case let .list(itemList):
                    if itemList.isEmpty {
                        return
                    }
                case .custom, .twoLists:
                    break
                }
                
                if allowedReactions != nil, case let .customChatContents(customChatContents) = self.presentationInterfaceState.subject {
                    if case let .hashTagSearch(publicPosts) = customChatContents.kind, publicPosts {
                        allowedReactions = nil
                    }
                }

                var tip: ContextController.Tip?
                
                if tip == nil {
                    let isAd = message.adAttribute != nil
                        
                    var isAction = false
                    for media in message.media {
                        if media is TelegramMediaAction {
                            isAction = true
                            break
                        }
                    }
                    // Build220's Jerkgram override is an actual menu path, not
                    // a cosmetic exception.  Do not put Telegram's dead-end
                    // protection tooltip back over a message whose ordinary
                    // copy/forward actions are enabled by the account policy.
                    let jerkgramProtectionOverride = JerkgramProtectedContentPolicy.isOrdinaryMessage(message._asMessage()) && (
                        JerkgramProtectedContentPolicy.isEnabled(.chatCopy, options: self.context.account.jerkgramOptions)
                        || JerkgramProtectedContentPolicy.isEnabled(.chatForward, options: self.context.account.jerkgramOptions)
                    )
                    if !jerkgramProtectionOverride && self.presentationInterfaceState.myCopyProtectionEnabled && !isAction && !isAd {
                        tip = .messageCopyProtection(text: self.presentationData.strings.Conversation_CopyProtectionInfoPrivateYou)
                    } else if !jerkgramProtectionOverride && self.presentationInterfaceState.copyProtectionEnabled && !isAction && !isAd {
                        if case .scheduledMessages = self.subject {
                        } else {
                            if let peer = self.presentationInterfaceState.renderedPeer?.peer {
                                if peer is TelegramUser {
                                    tip = .messageCopyProtection(text: self.presentationData.strings.Conversation_CopyProtectionInfoPrivate(EnginePeer(peer).compactDisplayTitle).string)
                                } else {
                                    var isChannel = false
                                    if let channel = self.presentationInterfaceState.renderedPeer?.peer as? TelegramChannel, case .broadcast = channel.info {
                                        isChannel = true
                                    }
                                    tip = .messageCopyProtection(text: isChannel ? self.presentationData.strings.Conversation_CopyProtectionInfoChannel : self.presentationData.strings.Conversation_CopyProtectionInfoGroup)
                                }
                            }
                        }
                    } else {
                        let numberOfComponents = message.text.components(separatedBy: CharacterSet.whitespacesAndNewlines).count
                        let displayTextSelectionTip = numberOfComponents >= 3 && !message.text.isEmpty && chatTextSelectionTips < 3 && !isAd
                        if displayTextSelectionTip {
                            let _ = ApplicationSpecificNotice.incrementChatTextSelectionTips(accountManager: self.context.sharedContext.accountManager).startStandalone()
                            tip = .textSelection
                        }
                    }
                }
                
                if messages.contains(where: { $0.pendingProcessingAttribute != nil }) {
                    tip = .videoProcessing
                }

                if actions.tip == nil {
                    actions.tip = tip
                }
                
                actions.context = self.context
                actions.animationCache = self.controllerInteraction?.presentationContext.animationCache
                                                         
                if canAddMessageReactions(message: EngineMessage(topMessage)), let allowedReactions = allowedReactions, local || !topReactions.isEmpty {
                    actions.reactionItems = topReactions.map { ReactionContextItem.reaction(item: $0, icon: .none) }
                    actions.selectedReactionItems = selectedReactions.reactions
                    if local || message.areReactionsTags(accountPeerId: self.context.account.peerId) {
                        if self.presentationInterfaceState.isPremium || local {
                            actions.reactionsTitle = presentationData.strings.Chat_ContextMenuTagsTitle
                        } else {
                            actions.reactionsTitle = presentationData.strings.Chat_MessageContextMenu_NonPremiumTagsTitle
                            actions.reactionsLocked = true
                            actions.selectedReactionItems = Set()
                        }
                        actions.allPresetReactionsAreAvailable = true
                        if local {
                            actions.localTagUpdates = tagMessageReactions(context: self.context, subPeerId: nil, local: true, updates: true)
                        }
                    }
                    
                    if let channel = self.presentationInterfaceState.renderedPeer?.peer as? TelegramChannel, case .broadcast = channel.info {
                        actions.alwaysAllowPremiumReactions = true
                    }
                    
                    if actions.localTagUpdates != nil || !actions.reactionItems.isEmpty {
                        let reactionItems: [EmojiComponentReactionItem] = actions.reactionItems.compactMap { item -> EmojiComponentReactionItem? in
                            switch item {
                            case let .reaction(reaction, _):
                                return EmojiComponentReactionItem(reaction: reaction.reaction.rawValue, file: reaction.stillAnimation)
                            default:
                                return nil
                            }
                        }
                        
                        var allReactionsAreAvailable = false
                        switch allowedReactions {
                        case .set:
                            allReactionsAreAvailable = false
                        case .all:
                            allReactionsAreAvailable = true
                        }
                        
                        if let channel = self.presentationInterfaceState.renderedPeer?.chatMainPeer as? TelegramChannel, case .broadcast = channel.info {
                            allReactionsAreAvailable = false
                        }
                        
                        if allReactionsAreAvailable {
                            let premiumConfiguration = PremiumConfiguration.with(appConfiguration: context.currentAppConfiguration.with { $0 })
                            actions.getEmojiContent = { [weak self] animationCache, animationRenderer in
                                guard let self else {
                                    preconditionFailure()
                                }
                                
                                return EmojiPagerContentComponent.emojiInputData(
                                    context: self.context,
                                    animationCache: animationCache,
                                    animationRenderer: animationRenderer,
                                    isStandalone: false,
                                    subject: message.areReactionsTags(accountPeerId: self.context.account.peerId) ? .messageTag : .reaction(onlyTop: false),
                                    hasTrending: false,
                                    topReactionItems: reactionItems,
                                    areUnicodeEmojiEnabled: false,
                                    areCustomEmojiEnabled: !premiumConfiguration.isPremiumDisabled,
                                    chatPeerId: self.chatLocation.peerId,
                                    selectedItems: selectedReactions.files
                                )
                            }
                        } else if reactionItems.count > 16 {
                            actions.getEmojiContent = { [weak self] animationCache, animationRenderer in
                                guard let self else {
                                    preconditionFailure()
                                }
                                
                                return EmojiPagerContentComponent.emojiInputData(
                                    context: self.context,
                                    animationCache: animationCache,
                                    animationRenderer: animationRenderer,
                                    isStandalone: false,
                                    subject: .reaction(onlyTop: true),
                                    hasTrending: false,
                                    topReactionItems: reactionItems,
                                    areUnicodeEmojiEnabled: false,
                                    areCustomEmojiEnabled: false,
                                    chatPeerId: self.chatLocation.peerId,
                                    selectedItems: selectedReactions.files
                                )
                            }
                        }
                    }
                }
                
                self.chatDisplayNode.messageTransitionNode.dismissMessageReactionContexts()
                
                let presentationContext = self.controllerInteraction?.presentationContext
                
                var emojiFileIds: [Int64] = []
                if let entitiesAttribute = message.textEntitiesAttribute {
                    for entity in entitiesAttribute.entities {
                        if case let .CustomEmoji(_, fileId) = entity.type {
                            emojiFileIds.append(fileId)
                        }
                    }
                }
                // A rich message carries its custom emoji inside the page rather than as entities.
                // The full page when one is cached, so emoji behind "Show More" count too.
                if let richText = message.richText {
                    emojiFileIds.append(contentsOf: (richText.fullInstantPage ?? richText.instantPage).customEmojiFileIds)
                }
                let premiumConfiguration = PremiumConfiguration.with(appConfiguration: context.currentAppConfiguration.with { $0 })
                
                if !emojiFileIds.isEmpty && !premiumConfiguration.isPremiumDisabled {
                    tip = .animatedEmoji(text: nil, arguments: nil, file: nil, action: nil)
                    actions.tip = tip
                    
                    // The pack's title replaces the placeholder in place (`tipSignal`), so the menu grows to it with an
                    // animation rather than being rebuilt.
                    let context = self.context
                    actions.tipSignal = context.engine.stickers.resolveInlineStickers(fileIds: emojiFileIds)
                    |> mapToSignal { [weak self] files -> Signal<ContextController.Tip?, NoError> in
                        var packReferences: [StickerPackReference] = []
                        var existingIds = Set<Int64>()
                        for (_, file) in files {
                            loop: for attribute in file.attributes {
                                if case let .CustomEmoji(_, _, _, packReference) = attribute, let packReference = packReference {
                                    if case let .id(id, _) = packReference, !existingIds.contains(id) {
                                        packReferences.append(packReference)
                                        existingIds.insert(id)
                                    }
                                    break loop
                                }
                            }
                        }
                        
                        let action = { [weak self] in
                            guard let self else {
                                return
                            }
                            self.presentEmojiList(references: packReferences)
                        }
                        
                        if packReferences.count > 1 {
                            return .single(.animatedEmoji(text: presentationData.strings.ChatContextMenu_EmojiSet(Int32(packReferences.count)), arguments: nil, file: nil, action: action))
                        } else if let reference = packReferences.first {
                            return context.engine.stickers.loadedStickerPack(reference: reference, forceActualized: false)
                            |> filter { result in
                                if case .result = result {
                                    return true
                                } else {
                                    return false
                                }
                            }
                            |> mapToSignal { result -> Signal<ContextController.Tip?, NoError> in
                                if case let .result(info, items, _) = result, let presentationContext = presentationContext {
                                    return .single(.animatedEmoji(
                                        text: presentationData.strings.ChatContextMenu_EmojiSetSingle(info.title).string,
                                        arguments: TextNodeWithEntities.Arguments(
                                            context: context,
                                            cache: presentationContext.animationCache,
                                            renderer: presentationContext.animationRenderer,
                                            placeholderColor: .clear,
                                            attemptSynchronous: true
                                        ),
                                        file: items.first?.file._parse(),
                                        action: action
                                    ))
                                } else {
                                    return .complete()
                                }
                            }
                        } else {
                            return .single(nil)
                        }
                    }
                }
                
                var keepDefaultContentTouches = false
                for media in message.media {
                    if media is TelegramMediaImage {
                        keepDefaultContentTouches = true
                    } else if let file = media as? TelegramMediaFile, file.isVideo {
                        keepDefaultContentTouches = true
                    }
                }
                
                let initialGroup = messages.map { ($0.id, $0.stableId, $0.stableVersion) }
                guard let activeGroup = self.chatDisplayNode.historyNode.messageGroupInCurrentHistoryView(message.id),
                      matchesMessageMenuGroup(activeGroup, initialGroup),
                      zip(messages, activeGroup).allSatisfy({ before, after in
                          before.isCopyProtected() == after.isCopyProtected() && before.containsSecretMedia == after.containsSecretMedia
                      }) else { return }
                let protectedChat = self.presentationInterfaceState.copyProtectionEnabled || self.presentationInterfaceState.myCopyProtectionEnabled || self.chatLocation.peerId?.namespace == Namespaces.Peer.SecretChat
                let protectedItem = activeGroup.contains { $0.isCopyProtected() || $0.containsSecretMedia }
                let isSecret = protectedChat || protectedItem
                let actionsOnly = useTimedMessageMenuAnchor(activeGroup, id: message.id)
                // Recheck the album after async action lookup and at the actual lift.
                let menuId = message.id
                let expectedGroup = initialGroup
                let validateDirect: () -> Bool = { [weak self] in
                    guard let self, !self.presentationInterfaceState.copyProtectionEnabled,
                          !self.presentationInterfaceState.myCopyProtectionEnabled,
                          let current = self.chatDisplayNode.historyNode.messageGroupInCurrentHistoryView(menuId),
                          matchesMessageMenuGroup(current, expectedGroup) else {
                        return false
                    }
                    return useDirectMessageMenuTransition(current, id: menuId, peerId: self.chatLocation.peerId, protected: isSecret)
                }
                let direct = location == nil && !actionsOnly && !isSecret && validateDirect()
                let source: ContextContentSource
                let protectMenu: Bool
                if actionsOnly {
                    // Lifting a protected bubble moves it out of the history and leaves
                    // a gap in captures. Keep it in place and present only the commands.
                    let bounds = frame.isEmpty ? node.bounds : frame
                    let anchor = location ?? CGPoint(x: bounds.midX, y: bounds.midY)
                    let screenPoint = node.view.convert(anchor, to: nil)
                    let stamp = (message.stableId, message.stableVersion)
                    let dismiss = self.context.engine.data.subscribe(TelegramEngine.EngineData.Item.Messages.Message(id: menuId))
                    |> map { current -> Bool in
                        guard let current else { return true }
                        return current.stableId != stamp.0 || current.stableVersion != stamp.1
                    }
                    |> distinctUntilChanged
                    source = .location(ChatMessageContextLocationContentSource(controller: self, location: screenPoint, shouldBeDismissed: dismiss))
                    protectMenu = protectedChat || activeGroup[0].isCopyProtected()
                } else if let location = location {
                    protectMenu = isSecret
                    source = .location(ChatMessageContextLocationContentSource(controller: self, location: node.view.convert(node.bounds, to: nil).origin.offsetBy(dx: location.x, dy: location.y)))
                } else {
                    protectMenu = isSecret
                    source = .extracted(ChatMessageContextExtractedContentSource(chatController: self, chatNode: self.chatDisplayNode, engine: self.context.engine, message: message, selectAll: selectAll, keepDefaultContentTouches: keepDefaultContentTouches, directTransition: direct ? validateDirect : nil))
                }
                
                guard let window = self.window else { return }
                self.canReadHistory.set(false)
                
                var hideReactionPanelTail = false
                for media in message.media {
                    if let action = media as? TelegramMediaAction {
                        switch action.action {
                        case .phoneCall:
                            break
                        case .conferenceCall:
                            break
                        default:
                            hideReactionPanelTail = true
                        }
                    }
                }
                
                let controller = makeContextController(presentationData: self.presentationData, source: source, items: .single(actions), recognizer: recognizer, gesture: gesture, disableScreenshots: protectMenu, hideReactionPanelTail: hideReactionPanelTail)
                controller.dismissed = { [weak self] in
                    self?.canReadHistory.set(true)
                }
                self.currentContextController = controller
                
                controller.premiumReactionsSelected = { [weak self, weak controller] in
                    guard let self else {
                        return
                    }
                    
                    if self.usesLocalSavedTagPicker { return }
                    controller?.dismissWithoutContent()
                    guard !self.presentAccountFrozenInfoIfNeeded(delay: true) else {
                        return
                    }
                    self.presentTagPremiumPaywall()
                }
                
                controller.reactionSelected = { [weak self, weak controller] chosenUpdatedReaction, isLarge in
                    guard let self else {
                        return
                    }
                    
                    if local || self.usesLocalSavedTagPicker {
                        guard local, let controller, self.usesLocalSavedTagPicker else {
                            controller?.dismiss(completion: {})
                            return
                        }
                        let value = chosenUpdatedReaction.reaction
                        self.applyTagFromMenu(value, ids: ids, messageId: message.id, generation: generation,
                            selected: selectedReactions.reactions, controller: controller)
                        return
                    }
                    guard !self.presentAccountFrozenInfoIfNeeded(delay: true) else {
                        controller?.dismiss(completion: {})
                        return
                    }
                    
                    guard let message = messages.first else {
                        return
                    }
                    
                    controller?.view.endEditing(true)
                    
                    if case .stars = chosenUpdatedReaction.reaction {
                        if !canSendReactionsToChat(self.presentationInterfaceState) {
                            if let controller {
                                controller.dismiss(completion: { [weak self] in
                                    self?.displaySendReactionRestrictedToast()
                                })
                            } else {
                                self.displaySendReactionRestrictedToast()
                            }
                            return
                        }

                        if isLarge {
                            if let controller {
                                controller.dismiss(completion: { [weak self] in
                                    guard let self else {
                                        return
                                    }
                                    self.openMessageSendStarsScreen(message: EngineMessage(message))
                                })
                            }
                            return
                        }
                        
                        let isFirst = !"".isEmpty
                        
                        self.chatDisplayNode.historyNode.forEachItemNode { itemNode in
                            if let itemNode = itemNode as? ChatMessageItemView, let item = itemNode.item {
                                if item.message.id == message.id {
                                    let chosenReaction: MessageReaction.Reaction = .stars
                                    itemNode.awaitingAppliedReaction = (chosenReaction, { [weak self, weak itemNode] in
                                        guard let self, let controller = controller else {
                                            return
                                        }
                                        if let itemNode = itemNode, let targetView = itemNode.targetReactionView(value: chosenReaction) {
                                            self.chatDisplayNode.messageTransitionNode.addMessageContextController(messageId: item.message.id, contextController: controller)
                                            
                                            var hideTargetButton: UIView?
                                            if isFirst {
                                                hideTargetButton = targetView.superview
                                            }
                                            
                                            controller.dismissWithReaction(value: chosenReaction, targetView: targetView, hideNode: true, animateTargetContainer: hideTargetButton, addStandaloneReactionAnimation: { [weak self] standaloneReactionAnimation in
                                                guard let self else {
                                                    return
                                                }
                                                self.chatDisplayNode.messageTransitionNode.addMessageStandaloneReactionAnimation(messageId: item.message.id, standaloneReactionAnimation: standaloneReactionAnimation)
                                                standaloneReactionAnimation.frame = self.chatDisplayNode.bounds
                                                self.chatDisplayNode.addSubnode(standaloneReactionAnimation)
                                            }, onHit: { [weak self, weak itemNode] in
                                                guard let self else {
                                                    return
                                                }
                                                if let itemNode = itemNode, let targetView = itemNode.targetReactionView(value: chosenReaction) {
                                                    if !"".isEmpty {
                                                        if self.context.sharedContext.energyUsageSettings.fullTranslucency {
                                                            self.chatDisplayNode.wrappingNode.triggerRipple(at: targetView.convert(targetView.bounds.center, to: self.chatDisplayNode.view))
                                                        }
                                                    }
                                                }
                                            }, completion: {})
                                        } else {
                                            controller.dismiss()
                                        }
                                    })
                                }
                            }
                        }
                        
                        guard let starsContext = self.context.starsContext else {
                            return
                        }
                        let _ = (combineLatest(
                            starsContext.state,
                            self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.ReactionSettings(id: message.id.peerId))
                        )
                        |> take(1)
                        |> deliverOnMainQueue).start(next: { [weak self] state, reactionSettings in
                            guard let strongSelf = self, let balance = state?.balance else {
                                return
                            }
                            
                            if case let .known(reactionSettings) = reactionSettings, let starsAllowed = reactionSettings.starsAllowed, !starsAllowed {
                                if let peer = strongSelf.presentationInterfaceState.renderedPeer?.chatMainPeer {
                                    let alertController = textAlertController(
                                        context: strongSelf.context,
                                        title: nil,
                                        text: strongSelf.presentationData.strings.Chat_ToastStarsReactionsDisabled(peer.debugDisplayTitle).string,
                                        actions: [
                                            TextAlertAction(type: .genericAction, title: strongSelf.presentationData.strings.Common_OK, action: {})
                                        ]
                                    )
                                    strongSelf.present(alertController, in: .window(.root))
                                }
                                return
                            }
                            
                            if balance < StarsAmount(value: 1, nanos: 0) {
                                controller?.dismiss(completion: {
                                    guard let strongSelf = self else {
                                        return
                                    }
                                    
                                    let _ = (strongSelf.context.engine.payments.starsTopUpOptions()
                                    |> take(1)
                                    |> deliverOnMainQueue).startStandalone(next: { [weak strongSelf] options in
                                        guard let strongSelf else {
                                            return
                                        }
                                        guard let starsContext = strongSelf.context.starsContext else {
                                            return
                                        }
                                        
                                        let purchaseScreen = strongSelf.context.sharedContext.makeStarsPurchaseScreen(context: strongSelf.context, starsContext: starsContext, options: options, purpose: .reactions(peerId: message.id.peerId, requiredStars: 1), targetPeerId: nil, customTheme: nil, completion: { result in
                                            let _ = result
                                        })
                                        strongSelf.push(purchaseScreen)
                                    })
                                })
                                
                                return
                            }
                            
                            let _ = (strongSelf.context.engine.messages.sendStarsReaction(id: message.id, count: 1, privacy: nil)
                            |> deliverOnMainQueue).startStandalone(next: { privacy in
                                guard let strongSelf = self else {
                                    return
                                }
                                strongSelf.displayOrUpdateSendStarsUndo(messageId: message.id, count: 1, privacy: privacy)
                            })
                        })
                    } else {
                        let chosenReaction: MessageReaction.Reaction = chosenUpdatedReaction.reaction
                        
                        let currentReactions = mergedMessageReactions(attributes: message.attributes, isTags: message.areReactionsTags(accountPeerId: self.context.account.peerId))?.reactions ?? []
                        var updatedReactions: [MessageReaction.Reaction] = currentReactions.filter(\.isSelected).map(\.value)
                        var removedReaction: MessageReaction.Reaction?
                        var isFirst = false
                        
                        if let index = updatedReactions.firstIndex(where: { $0 == chosenReaction }) {
                            removedReaction = chosenReaction
                            updatedReactions.remove(at: index)
                        } else {
                            updatedReactions.append(chosenReaction)
                            isFirst = !currentReactions.contains(where: { $0.value == chosenReaction })
                        }
                        
                        if removedReaction == nil && !canSendReactionsToChat(self.presentationInterfaceState) {
                            if let controller {
                                controller.dismiss(completion: { [weak self] in
                                    self?.displaySendReactionRestrictedToast()
                                })
                            } else {
                                self.displaySendReactionRestrictedToast()
                            }
                            return
                        }

                        if message.areReactionsTags(accountPeerId: self.context.account.peerId) {
                            if removedReaction == nil, !topReactions.contains(where: { $0.reaction.rawValue == chosenReaction }) {
                                if !self.presentationInterfaceState.isPremium {
                                    controller?.premiumReactionsSelected?()
                                    return
                                }
                            }
                        } else {
                            if removedReaction == nil, case .custom = chosenReaction {
                                if let peer = self.presentationInterfaceState.renderedPeer?.peer as? TelegramChannel, case .broadcast = peer.info {
                                } else {
                                    if !self.presentationInterfaceState.isPremium {
                                        controller?.premiumReactionsSelected?()
                                        return
                                    }
                                }
                            }
                        }
                        
                        self.chatDisplayNode.historyNode.forEachItemNode { itemNode in
                            if let itemNode = itemNode as? ChatMessageItemView, let item = itemNode.item {
                                if item.message.id == message.id {
                                    if removedReaction == nil && !updatedReactions.isEmpty {
                                        itemNode.awaitingAppliedReaction = (chosenReaction, { [weak self, weak itemNode] in
                                            guard let self, let controller = controller else {
                                                return
                                            }
                                            if let itemNode = itemNode, let targetView = itemNode.targetReactionView(value: chosenReaction) {
                                                self.chatDisplayNode.messageTransitionNode.addMessageContextController(messageId: item.message.id, contextController: controller)
                                                
                                                var hideTargetButton: UIView?
                                                if isFirst {
                                                    hideTargetButton = targetView.superview
                                                }
                                                
                                                controller.dismissWithReaction(value: chosenReaction, targetView: targetView, hideNode: true, animateTargetContainer: hideTargetButton, addStandaloneReactionAnimation: { [weak self] standaloneReactionAnimation in
                                                    guard let self else {
                                                        return
                                                    }
                                                    self.chatDisplayNode.messageTransitionNode.addMessageStandaloneReactionAnimation(messageId: item.message.id, standaloneReactionAnimation: standaloneReactionAnimation)
                                                    standaloneReactionAnimation.frame = self.chatDisplayNode.bounds
                                                    self.chatDisplayNode.addSubnode(standaloneReactionAnimation)
                                                }, onHit: nil, completion: { [weak self, weak itemNode, weak targetView] in
                                                    guard let self, let itemNode, let targetView else {
                                                        return
                                                    }
                                                    
                                                    if self.chatLocation.peerId == self.context.account.peerId {
                                                        let _ = (ApplicationSpecificNotice.getSavedMessageTagLabelSuggestion(accountManager: self.context.sharedContext.accountManager)
                                                                 |> take(1)
                                                                 |> deliverOnMainQueue).startStandalone(next: { [weak self, weak targetView, weak itemNode] value in
                                                            guard let self, let targetView, let itemNode else {
                                                                return
                                                            }
                                                            if value >= 3 {
                                                                return
                                                            }
                                                            
                                                            let _ = itemNode
                                                            
                                                            let rect = self.chatDisplayNode.view.convert(targetView.bounds, from: targetView).insetBy(dx: -8.0, dy: -8.0)
                                                            let tooltipScreen = TooltipScreen(account: self.context.account, sharedContext: self.context.sharedContext, text: .plain(text: self.presentationData.strings.Chat_TooltipAddTagLabel), location: .point(rect, .bottom), displayDuration: .manual, shouldDismissOnTouch: { _, _ in
                                                                return .dismiss(consume: false)
                                                            })
                                                            self.present(tooltipScreen, in: .current)
                                                            
                                                            let _ = ApplicationSpecificNotice.incrementSavedMessageTagLabelSuggestion(accountManager: self.context.sharedContext.accountManager).startStandalone()
                                                        })
                                                    }
                                                })
                                            } else {
                                                controller.dismiss()
                                            }
                                        })
                                    } else {
                                        itemNode.awaitingAppliedReaction = (nil, {
                                            controller?.dismiss()
                                        })
                                    }
                                }
                            }
                        }
                        
                        let mappedUpdatedReactions = updatedReactions.map { reaction -> UpdateMessageReaction in
                            switch reaction {
                            case let .builtin(value):
                                return .builtin(value)
                            case let .custom(fileId):
                                var customFile: TelegramMediaFile?
                                if case let .custom(customFileId, file) = chosenUpdatedReaction, fileId == customFileId {
                                    customFile = file
                                }
                                return .custom(fileId: fileId, file: customFile)
                            case .stars:
                                return .stars
                            }
                        }
                        
                        if case let .builtin(value) = chosenUpdatedReaction, mappedUpdatedReactions.contains(where: { if case .builtin(value) = $0 { return true } else { return false } }) {
                            self.chatDisplayNode.companionHandle(.reaction(value))
                        }
                        let _ = updateMessageReactionsInteractively(account: self.context.account, messageIds: [message.id], reactions: mappedUpdatedReactions, isLarge: isLarge, storeAsRecentlyUsed: true).startStandalone()
                    }
                }

                self.forEachController({ controller in
                    if let controller = controller as? TooltipScreen {
                        controller.dismiss()
                    }
                    return true
                })
                if case .text = self.presentationInterfaceState.inputMode,
                   self.chatDisplayNode.isInputViewFocused,
                   self.effectiveNavigationController?.needsKeyboardDismissalForGlobalOverlay == true {
                    self.chatDisplayNode.dismissInput()
                }
                window.presentInGlobalOverlay(controller)
            })
        }
    }
}

final class ChatContextControllerContentSourceImpl: ContextControllerContentSource {
    let controller: ViewController
    weak var sourceNode: ASDisplayNode?
    weak var sourceView: UIView?
    let sourceRect: CGRect?
    
    let navigationController: NavigationController? = nil

    let passthroughTouches: Bool
    
    init(controller: ViewController, sourceNode: ASDisplayNode?, sourceRect: CGRect? = nil, passthroughTouches: Bool) {
        self.controller = controller
        self.sourceNode = sourceNode
        self.sourceRect = sourceRect
        self.passthroughTouches = passthroughTouches
    }
    
    init(controller: ViewController, sourceView: UIView?, sourceRect: CGRect? = nil, passthroughTouches: Bool) {
        self.controller = controller
        self.sourceView = sourceView
        self.sourceRect = sourceRect
        self.passthroughTouches = passthroughTouches
    }
    
    func transitionInfo() -> ContextControllerTakeControllerInfo? {
        let sourceView = self.sourceView
        let sourceNode = self.sourceNode
        let sourceRect = self.sourceRect
        return ContextControllerTakeControllerInfo(contentAreaInScreenSpace: CGRect(origin: CGPoint(), size: CGSize(width: 10.0, height: 10.0)), sourceNode: { [weak sourceNode] in
            if let sourceView = sourceView {
                return (sourceView, sourceRect ?? sourceView.bounds)
            } else if let sourceNode = sourceNode {
                return (sourceNode.view, sourceRect ?? sourceNode.bounds)
            } else {
                return nil
            }
        })
    }
    
    func animatedIn() {
    }
}

final class ChatControllerContextReferenceContentSource: ContextReferenceContentSource {
    let controller: ViewController
    let sourceView: UIView
    let insets: UIEdgeInsets
    let contentInsets: UIEdgeInsets
    let actionsOnTop: Bool
    
    init(controller: ViewController, sourceView: UIView, insets: UIEdgeInsets, contentInsets: UIEdgeInsets = UIEdgeInsets(), actionsOnTop: Bool = false) {
        self.controller = controller
        self.sourceView = sourceView
        self.insets = insets
        self.contentInsets = contentInsets
        self.actionsOnTop = actionsOnTop
    }
    
    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: mainWindowScreenBounds.inset(by: self.insets), insets: self.contentInsets, actionsPosition: self.actionsOnTop ? .top : .bottom)
    }
}

private extension ChatControllerImpl {
    func applyTagFromMenu(_ value: MessageReaction.Reaction, ids: [EngineMessage.Id], messageId: EngineMessage.Id,
                          generation: UInt64, selected: Set<MessageReaction.Reaction>, controller: ContextController) {
        var finished = false
        let close: () -> Void = { [weak controller] in
            guard !finished else { return }
            finished = true
            controller?.dismiss(completion: {})
        }
        // The local transaction and the visible history projection can finish
        // in either order. Never animate a removal or an uncommitted tag.
        controller.view.endEditing(true)
        self.applyLocalReactionTag(value, ids: ids, toggle: true, generation: generation, failed: close, success: { [weak self, weak controller] in
            guard !finished, let self, controller != nil, !selected.contains(value), ids.contains(messageId),
                  generation == self.context.account.jerkgramOptions.tagsGeneration,
                  self.usesLocalSavedTagPicker else { close(); return }
            var found = false
            self.chatDisplayNode.historyNode.forEachItemNode { [weak self, weak controller] node in
                guard !found, let itemNode = node as? ChatMessageItemView, itemNode.item?.message.id == messageId else { return }
                found = true
                let animate: () -> Void = { [weak self, weak controller, weak itemNode] in
                    guard !finished, let self, let controller, let itemNode, let item = itemNode.item,
                          item.message.id == messageId, generation == self.context.account.jerkgramOptions.tagsGeneration,
                          self.usesLocalSavedTagPicker,
                          item.associatedData.savedMessageTags?.localWindow?[messageId]?.contains(value) == true,
                          let targetView = itemNode.targetReactionView(value: value) else { close(); return }
                    finished = true
                    self.chatDisplayNode.messageTransitionNode.addMessageContextController(messageId: messageId, contextController: controller)
                    controller.dismissWithReaction(value: value, targetView: targetView, hideNode: true,
                        animateTargetContainer: selected.isEmpty ? targetView.superview : nil,
                        addStandaloneReactionAnimation: { [weak self] animation in
                            guard let self else { return }
                            self.chatDisplayNode.messageTransitionNode.addMessageStandaloneReactionAnimation(messageId: messageId, standaloneReactionAnimation: animation)
                            animation.frame = self.chatDisplayNode.bounds
                            self.chatDisplayNode.addSubnode(animation)
                        }, onHit: nil, completion: nil)
                }
                if itemNode.item?.associatedData.savedMessageTags?.localWindow?[messageId]?.contains(value) == true {
                    animate()
                } else if itemNode.awaitingAppliedReaction == nil {
                    itemNode.awaitingAppliedReaction = (value, animate)
                } else {
                    close()
                }
            }
            if !found { close() }
        })
        // A disappearing row or a cancelled projection must not strand the
        // overlay. Expiry affects presentation only, never the transaction.
        Queue.mainQueue().after(2.0, close)
    }
}

// Match the 24 pt menu artwork. A single check already means Select and
// stacked checks mean Select Album. Cache only the uncoloured mask.
private let jerkgramAuthorSelectionIcon: UIImage? = {
    guard let person = UIImage(bundleImageName: "Chat/Context Menu/User")?.cgImage else {
        return UIImage(bundleImageName: "Chat/Context Menu/SelectAll")
    }
    return generateImage(CGSize(width: 24, height: 24), contextGenerator: { size, context in
        context.clear(CGRect(origin: .zero, size: size))
        context.draw(person, in: CGRect(x: -2, y: 0, width: 24, height: 24))

        // Knock out the shoulder instead of drawing a theme-coloured patch.
        context.setBlendMode(.clear)
        context.fillEllipse(in: CGRect(x: 11, y: 0, width: 13, height: 13))
        context.setBlendMode(.normal)
        context.setStrokeColor(UIColor.black.cgColor)
        context.setLineWidth(1.25)
        context.strokeEllipse(in: CGRect(x: 12.75, y: 1.75, width: 9.5, height: 9.5))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.move(to: CGPoint(x: 15.4, y: 6.5))
        context.addLine(to: CGPoint(x: 17, y: 4.9))
        context.addLine(to: CGPoint(x: 19.8, y: 8.2))
        context.strokePath()
    })
}()

private extension ChatControllerImpl {
    func jerkgramBurnAction(_ message: EngineRawMessage) -> ContextMenuItem? {
        let account = self.context.account
        let location = self.chatLocation
        guard location.peerId == message.id.peerId, !self.isUpdatingChatLocationThread,
              let target = JerkgramBurnTarget(message: message, accountPeerId: account.peerId) else { return nil }
        switch self.subject {
        case nil, .message?: break
        default: return nil
        }

        let ru = self.presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        let title = ru ? "Сжечь" : "Burn"
        return .action(ContextMenuActionItem(text: title, textColor: .destructive, icon: { theme in
            let configuration = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
            guard let symbol = UIImage(systemName: "flame.fill", withConfiguration: configuration) else {
                return generateTintedImage(image: UIImage(bundleImageName: "Chat/Links/Flame"), color: theme.contextMenu.destructiveColor)
            }
            let size = CGSize(width: 24, height: 24)
            return UIGraphicsImageRenderer(size: size).image { renderer in
                let bounds = CGRect(origin: .zero, size: size)
                symbol.draw(in: CGRect(origin: CGPoint(x: (size.width - symbol.size.width) * 0.5,
                                                       y: (size.height - symbol.size.height) * 0.5), size: symbol.size))
                renderer.cgContext.setBlendMode(.sourceIn)
                renderer.cgContext.setFillColor(theme.contextMenu.destructiveColor.cgColor)
                renderer.cgContext.fill(bounds)
            }.withRenderingMode(.alwaysOriginal)
        }, action: { [weak self, weak account] controller, _ in
            controller?.dismiss(completion: { [weak self, weak account] in
                guard let self, let account, self.jerkgramCanBurn(account, location: location) else { return }
                guard let peer = self.presentationInterfaceState.renderedPeer?.peer, peer.id == location.peerId else { return }
                let confirm = JerkgramActionConfirmation.burnMedia(isViewOnce: target.isViewOnce)
                let _ = (confirm.request(context: self.context, peer: EnginePeer(peer))
                |> timeout(120, queue: .mainQueue(), alternate: .single(false))
                |> deliverOnMainQueue).startStandalone(next: { [weak self, weak account] approved in
                    guard approved, let self, let account, self.jerkgramCanBurn(account, location: location) else { return }
                    let _ = (self.context.engine.messages.burnTimedMedia(target)
                    |> deliverOnMainQueue).startStandalone(next: { [weak self, weak account] result in
                        guard let self, let account, self.jerkgramCanBurn(account, location: location) else { return }
                        switch result {
                        case .sent, .queued, .inProgress:
                            break
                        case .stale:
                            self.jerkgramAuthorAlert(ru ? "Сообщение изменилось или уже недоступно." : "This message changed or is no longer available.")
                        case .unconfirmed:
                            self.jerkgramAuthorAlert(ru ? "Telegram не подтвердил просмотр. Проверьте подключение и повторите попытку." : "Telegram didn’t confirm the view. Check your connection and try again.")
                        }
                    })
                })
            })
        }))
    }

    func jerkgramCanBurn(_ account: Account, location: ChatLocation) -> Bool {
        guard let chat = location.peerId, self.chatLocation == location, !self.isUpdatingChatLocationThread,
              let peer = self.presentationInterfaceState.renderedPeer?.peer, peer.id == chat,
              self.presentationInterfaceState.interfaceState.selectionState == nil else { return false }
        return self.jerkgramMessageChatIsCurrent(account, chat)
    }

    // These are peers of Forward and Select. Only the two reversible rules
    // have a second step, to choose their scope against the latest snapshot.
    func jerkgramAuthorActions(_ message: EngineRawMessage) -> [ContextMenuItem] {
        let chat = message.id.peerId
        guard chat == self.chatLocation.peerId, message.id.namespace == Namespaces.Message.Cloud,
              JerkgramAuthorRules.supports(chat), let sender = JerkgramAuthorSelection.sender(of: message, accountPeerId: self.context.account.peerId),
              sender.namespace == Namespaces.Peer.CloudUser || sender.namespace == Namespaces.Peer.CloudChannel,
              !chat.isTelegramNotifications, !chat.isVerificationCodes, !chat.isReplies,
              JerkgramAuthorSelection.isSelectable(message) else { return [] }
        switch self.subject {
        case nil, .message?: break
        default: return []
        }
        let ru = self.presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        let anchor = message.id
        let location = self.chatLocation
        let retainedOnly = JerkgramAuthorSelection.isRetained(message)
        var items: [ContextMenuItem] = []
        items.append(.action(ContextMenuActionItem(
            text: retainedOnly
                ? (ru ? "Выбрать удалённые сообщения автора" : "Select deleted messages from this author")
                : (ru ? "Выбрать все сообщения автора" : "Select all from this author"),
            textLayout: .twoLinesMax, icon: { theme in
                generateTintedImage(image: jerkgramAuthorSelectionIcon, color: theme.actionSheet.primaryTextColor)
            }, action: { [weak self] controller, _ in
                controller?.dismiss(completion: { [weak self] in
                    guard let self, self.chatLocation == location else { return }
                    self.jerkgramSelectAuthor(anchor: anchor, author: sender, retainedOnly: retainedOnly, ru: ru)
                })
            })))
        guard sender.namespace == Namespaces.Peer.CloudUser, sender != self.context.account.peerId else { return items }
        let isPrivateChat = chat.namespace == Namespaces.Peer.CloudUser && chat != self.context.account.peerId
        for action in [JerkgramAuthorRule.Action.mute, .hide] {
            if isPrivateChat && action == .hide { continue }
            let title = action == .mute
                ? (ru ? "Отключить уведомления" : "Mute this person")
                : (ru ? "Скрыть сообщения" : "Hide Messages")
            items.append(.action(ContextMenuActionItem(text: title, textLayout: .twoLinesMax, icon: { theme in
                generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Muted"), color: theme.actionSheet.primaryTextColor)
            }, action: { [weak self] menu, _ in
                guard let self, self.chatLocation == location else { return }
                let choices = self.jerkgramAuthorScopes(sender: sender, chat: chat, action: action, ru: ru)
                menu?.pushItems(items: choices)
            })))
        }
        return items
    }

    func jerkgramAuthorScopes(sender: EnginePeer.Id, chat: EnginePeer.Id, action: JerkgramAuthorRule.Action, ru: Bool) -> Signal<ContextController.Items, NoError> {
        let account = self.context.account
        let location = self.chatLocation
        return JerkgramAuthorRules.rules(account: account)
        |> take(1)
        |> deliverOnMainQueue
        |> map { [weak self, weak account] rules -> ContextController.Items in
            guard let self, let account, self.context.account === account, self.chatLocation == location, !self.isUpdatingChatLocationThread, location.peerId == chat else { return ContextController.Items(content: .list([])) }
            var actions: [ContextMenuItem] = []
            actions.append(.action(ContextMenuActionItem(text: self.presentationData.strings.Common_Back, icon: { theme in
                generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Back"), color: theme.actionSheet.primaryTextColor)
            }, iconSource: nil, iconPosition: .left, action: { controller, _ in controller?.popItems() })))
            actions.append(.separator)
            for scope: EnginePeer.Id? in [chat, nil] {
                let rule = JerkgramAuthorRule(authorId: sender, chatId: scope, action: action)
                let remove = rules.contains(rule)
                let verb: String
                switch action {
                case .mute:
                    verb = remove ? (ru ? "Включить уведомления" : "Unmute") : (ru ? "Отключить уведомления" : "Mute")
                case .hide:
                    verb = remove ? (ru ? "Показывать сообщения" : "Show messages") : (ru ? "Скрыть сообщения" : "Hide messages")
                }
                let whereText = scope == nil ? (ru ? "во всех чатах" : "in all chats") : (ru ? "в этом чате" : "in this chat")
                actions.append(.action(ContextMenuActionItem(text: verb + " " + whereText, textLayout: .twoLinesMax, icon: { _ in nil }, action: { [weak self, weak account] controller, _ in
                    controller?.dismiss(completion: { [weak self, weak account] in
                        guard let self, let account, self.chatLocation == location, !self.isUpdatingChatLocationThread,
                              self.jerkgramMessageChatIsCurrent(account, chat) else { return }
                        let update = JerkgramAuthorRules.update(account: account, rule: rule, remove: remove, in: chat)
                        let _ = (update |> deliverOnMainQueue).startStandalone(next: { [weak self, weak account] change in
                            guard let self, let account else { return }
                            self.jerkgramAuthorResult(change, account: account, chat: chat, whereText: whereText, ru: ru)
                        })
                    })
                })))
            }
            return ContextController.Items(content: .list(actions))
        }
    }

    // The menu is bound to the exact message location. A saved rule is
    // peer-wide, so its Undo remains useful in another topic of that peer.
    func jerkgramMessageChatIsCurrent(_ account: Account, _ chat: EnginePeer.Id) -> Bool {
        return self.context.account === account && self.chatLocation.peerId == chat
            && self.isNodeLoaded && self.view.window != nil
            && (self.navigationController == nil || self.navigationController?.topViewController === self)
    }

    func jerkgramAuthorResult(_ change: JerkgramAuthorRules.Change, account: Account, chat: EnginePeer.Id, whereText: String, ru: Bool) {
        guard self.jerkgramMessageChatIsCurrent(account, chat) else { return }
        switch change {
        case .failed:
            self.jerkgramAuthorAlert(ru ? "Не удалось изменить правило." : "Could not update the rule.")
        case .changedSinceHide:
            self.jerkgramAuthorAlert(ru ? "Правило уже изменилось." : "This rule has already changed.")
        case .stillApplies:
            self.jerkgramAuthorAlert(ru ? "Оставшееся правило по-прежнему действует в этом чате." : "The remaining rule still applies in this chat.")
        case .saved:
            break
        case let .hidden(hide):
            // Replace only our own panel. Other overlays may hold pending actions.
            self.forEachController { controller in
                if let previous = controller as? UndoOverlayController, previous.tag is JerkgramAuthorRules.HideUndo {
                    previous.dismissWithCommitAction()
                }
                return true
            }
            var finished = false
            let text = (ru ? "Скрыто " : "Messages hidden ") + whereText
            let overlay = UndoOverlayController(presentationData: self.presentationData, content: .info(
                title: nil, text: text, timeout: 5.0, customUndoText: self.presentationData.strings.Undo_Undo
            ), action: { [weak self, weak account] action in
                if case .commit = action { finished = true }
                guard case .undo = action, !finished, let self, let account, self.jerkgramMessageChatIsCurrent(account, chat) else { return false }
                finished = true
                let undo = JerkgramAuthorRules.undo(account: account, hide: hide, in: chat)
                let _ = (undo |> deliverOnMainQueue).startStandalone(next: { [weak self, weak account] result in
                    guard let self, let account else { return }
                    self.jerkgramAuthorResult(result, account: account, chat: chat, whereText: whereText, ru: ru)
                })
                return true
            })
            overlay.tag = hide
            self.present(overlay, in: .current)
        }
    }

    func jerkgramAuthorAlert(_ text: String) {
        self.present(textAlertController(context: self.context, title: nil, text: text, actions: [
            TextAlertAction(type: .defaultAction, title: self.presentationData.strings.Common_OK, action: {})
        ]), in: .window(.root))
    }

    func jerkgramSelectAuthor(anchor: EngineMessage.Id, author: EnginePeer.Id, retainedOnly: Bool, ru: Bool) {
        let location = self.chatLocation
        let account = self.context.account
        guard self.jerkgramMessageChatIsCurrent(account, anchor.peerId), !self.isUpdatingChatLocationThread,
              self.presentationInterfaceState.interfaceState.selectionState == nil else { return }
        let job = MetaDisposable()
        self.jerkgramAuthorSelectionDisposable.set(job)
        var latest = ru ? "Поиск…" : "Searching…"
        var lastUpdate = ProcessInfo.processInfo.systemUptime
        let status = ValuePromise<String>(latest, ignoreRepeated: true)
        let omitted = Atomic<Int>(value: 0)
        let failure = Atomic<JerkgramAuthorSelection.Failure>(value: .search)
        let title = ru ? "Выбор сообщений автора" : "Selecting messages by author"
        let ask = ValuePromise<Bool>(false, ignoreRepeated: true)
        let approval = ValuePromise<Bool>()
        var running = true
        var deciding = false
        var topicSize: Int?
        var waitUntil: TimeInterval?
        let waitTimer = SwiftSignalKit.Timer(timeout: 1.0, repeat: true, completion: {
            guard running, !deciding else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let end = waitUntil, end > now {
                let seconds = Int(ceil(end - now))
                status.set(latest + (ru ? "\nПауза Telegram — ещё \(seconds) с" : "\nTelegram rate limit — \(seconds)s left"))
                return
            }
            let elapsed = Int(now - lastUpdate)
            guard elapsed >= 3 else { return }
            status.set(latest + (ru ? "\nБез обновления — \(elapsed) с" : "\nLast update \(elapsed)s ago"))
        }, queue: .mainQueue())
        let content = status.get() |> deliverOnMainQueue |> map { text -> [AnyComponentWithIdentity<AlertComponentEnvironment>] in
            return [
                AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: title))),
                AnyComponentWithIdentity(id: "status", component: AnyComponent(AlertTextComponent(content: .plain(text))))
            ]
        }
        let cancel = AlertScreen.Action(title: self.presentationData.strings.Common_Cancel, action: { [weak job] in
            job?.dispose()
        }, autoDismiss: false)
        let showDeleted = account.jerkgramOptions.current.contains(.showDeleted)
        let actions = ask.get() |> deliverOnMainQueue |> map { [weak self, weak account, weak job] needed -> [AlertScreen.Action] in
            guard needed else { return [cancel] }
            return [AlertScreen.Action(title: ru ? "Проверить всю тему" : "Check entire topic", action: { [weak self, weak account, weak job] in
                guard running, deciding else { return }
                guard let self, let account, self.jerkgramMessageChatIsCurrent(account, anchor.peerId),
                      self.chatLocation == location, !self.isUpdatingChatLocationThread,
                      self.presentationInterfaceState.interfaceState.selectionState == nil,
                      account.jerkgramOptions.current.contains(.showDeleted) == showDeleted else {
                    job?.dispose()
                    return
                }
                deciding = false
                ask.set(false)
                lastUpdate = ProcessInfo.processInfo.systemUptime
                waitTimer.start()
                approval.set(true)
            }, autoDismiss: false), cancel]
        }
        let overlay = AlertScreen(
            configuration: AlertScreen.Configuration(actionAlignment: .vertical, dismissOnOutsideTap: false, allowInputInset: true),
            contentSignal: content,
            actionsSignal: actions,
            updatedPresentationData: self.updatedPresentationData
        )
        overlay.dismissed = { [weak job] _ in job?.dispose() }
        Queue.mainQueue().after(0.35) { [weak self, weak account, weak job] in
            guard running else { return }
            guard let self, let account, self.jerkgramMessageChatIsCurrent(account, anchor.peerId),
                  self.chatLocation == location, !self.isUpdatingChatLocationThread,
                  self.presentationInterfaceState.interfaceState.selectionState == nil else {
                job?.dispose()
                return
            }
            if !deciding { waitTimer.start() }
            self.present(overlay, in: .window(.root))
        }
        let signal = JerkgramAuthorSelection.ids(account: account, anchor: anchor, authorId: author, threadId: location.threadId, showDeleted: showDeleted, retainedOnly: retainedOnly, confirmTopicScan: { total in
            Queue.mainQueue().async {
                guard running else { return }
                deciding = true
                waitTimer.invalidate()
                waitUntil = nil
                topicSize = total
                let size = total.map { ru ? "В теме сообщений — \($0). " : "Messages in this topic — \($0). " } ?? ""
                status.set(ru ? "Результаты поиска по автору расходятся. \(size)Полная проверка может занять время."
                    : "Author search results disagree. \(size)Checking the entire topic may take a while.")
                ask.set(true)
            }
            return approval.get()
        }, failed: { reason in
            _ = failure.swap(reason)
        }, progress: { progress in
            let text: String
            switch progress {
            case let .searching(count):
                text = ru ? "Найдено сообщений — \(count)" : "Messages found — \(count)"
            case let .rechecking(done, total):
                text = ru ? "Сверяем по датам — \(done) из \(total)" : "Checking by date — \(done) of \(total)"
            case let .checkingTopic(count):
                text = count > 0
                    ? (ru ? "Проверено в теме — \(count)" : "Messages checked in this topic — \(count)")
                    : (ru ? "Сверяем с историей темы…" : "Checking topic history…")
            case let .checkingSender(count):
                text = ru ? "Проверяем по автору и дате — \(count)" : "Checking by sender and date — \(count)"
            case let .floodWait(seconds):
                Queue.mainQueue().async {
                    guard running, !deciding else { return }
                    waitUntil = ProcessInfo.processInfo.systemUptime + Double(seconds)
                    status.set(latest + (ru ? "\nПауза Telegram — ещё \(seconds) с" : "\nTelegram rate limit — \(seconds)s left"))
                }
                return
            case let .verifying(count):
                text = count > 0
                    ? (ru ? "Проверяем сообщения (\(count))…" : "Checking messages (\(count))…")
                    : (ru ? "Проверяем историю…" : "Checking history…")
            case let .omitted(count):
                _ = omitted.swap(count)
                return
            }
            Queue.mainQueue().async {
                guard running, !deciding else { return }
                lastUpdate = ProcessInfo.processInfo.systemUptime
                waitUntil = nil
                if case let .checkingTopic(count) = progress, let total = topicSize, count <= total {
                    latest = text + (ru ? " из \(total)" : " of \(total)")
                } else {
                    latest = text
                }
                status.set(latest)
            }
        })
        job.set((signal
        |> deliverOnMainQueue
        |> afterDisposed { [weak overlay] in
            Queue.mainQueue().async {
                running = false
                waitTimer.invalidate()
                if overlay?.isNodeLoaded == true { overlay?.dismiss() }
            }
        }).start(next: { [weak self, weak account] ids in
            guard let self, let account, self.jerkgramMessageChatIsCurrent(account, anchor.peerId),
                  self.chatLocation == location, !self.isUpdatingChatLocationThread,
                  self.presentationInterfaceState.interfaceState.selectionState == nil else { return }
            let changed = self.context.account.jerkgramOptions.current.contains(.showDeleted) != showDeleted
            guard let ids, !ids.isEmpty, !changed else {
                let message: String
                switch changed ? .changed : failure.with({ $0 }) {
                case .search:
                    message = ru ? "Не удалось завершить поиск сообщений автора. Повторите попытку." : "Could not finish searching for messages by this author. Try again."
                case .topicHistory:
                    message = ru ? "Не удалось загрузить всю историю темы. Повторите попытку." : "Could not load the full topic history. Try again."
                case .topicMismatch:
                    message = ru ? "Часть найденных сообщений отсутствует в истории темы. Повторите поиск." : "Some search results are missing from the topic history. Search again."
                case .changed:
                    message = ru ? "Во время проверки изменилась история или настройки. Повторите поиск." : "History or settings changed during verification. Search again."
                case .localRead, .missingRows:
                    message = ru ? "Не удалось открыть все найденные сообщения на устройстве. Повторите попытку." : "Could not open all matching messages on this device. Try again."
                case .missingAnchor:
                    message = ru ? "Исходное сообщение недоступно для выбора. Выберите другое сообщение автора." : "The original message is unavailable. Select another message by this author."
                }
                self.jerkgramAuthorAlert(message)
                return
            }
            self.interfaceInteraction?.beginMessageSelection(ids, { _ in })
            let skipped = omitted.with { $0 }
            if skipped > 0 {
                let text = ru ? "Выбрано — \(ids.count). Недоступно для выбора — \(skipped)."
                    : "Selected — \(ids.count). Unavailable for selection — \(skipped)."
                self.present(UndoOverlayController(presentationData: self.presentationData, content: .info(
                    title: nil, text: text, timeout: 4.0, customUndoText: nil
                ), action: { _ in false }), in: .current)
            }
        }))
    }
}
