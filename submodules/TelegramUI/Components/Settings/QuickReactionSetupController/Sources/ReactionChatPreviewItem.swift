import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import ItemListUI
import PresentationDataUtils
import AccountContext
import WallpaperBackgroundNode
import ReactionSelectionNode
import AnimationCache
import ComponentFlow
import BundleIconComponent
import GlassBarButtonComponent

class ReactionChatPreviewItem: ListViewItem, ItemListItem {
    var wallpaperOverlay: ((UIView, UIView, Bool) -> Void)?
    var previewMessages: [EngineMessage]?
    var previewContextMenuMessageId: EngineMessage.Id?
    var previewContextMenu: ((EngineMessage, Bool, ASDisplayNode, CGRect, UIGestureRecognizer?, CGPoint?) -> Void)?
    var previewAllowsMessageInteraction = false
    var closeHistory: (() -> Void)?
    let context: AccountContext
    let theme: PresentationTheme
    let strings: PresentationStrings
    let systemStyle: ItemListSystemStyle
    let sectionId: ItemListSectionId
    let fontSize: PresentationFontSize
    let chatBubbleCorners: PresentationChatBubbleCorners
    let wallpaper: TelegramWallpaper
    let dateTimeFormat: PresentationDateTimeFormat
    let nameDisplayOrder: PresentationPersonNameOrder
    let availableReactions: AvailableReactions?
    let reaction: MessageReaction.Reaction?
    let accountPeer: EngineRawPeer?
    let toggleReaction: () -> Void
    
    init(context: AccountContext, theme: PresentationTheme, strings: PresentationStrings, systemStyle: ItemListSystemStyle = .legacy, sectionId: ItemListSectionId, fontSize: PresentationFontSize, chatBubbleCorners: PresentationChatBubbleCorners, wallpaper: TelegramWallpaper, dateTimeFormat: PresentationDateTimeFormat, nameDisplayOrder: PresentationPersonNameOrder, availableReactions: AvailableReactions?, reaction: MessageReaction.Reaction?, accountPeer: EngineRawPeer?, toggleReaction: @escaping () -> Void) {
        self.context = context
        self.theme = theme
        self.strings = strings
        self.systemStyle = systemStyle
        self.sectionId = sectionId
        self.fontSize = fontSize
        self.chatBubbleCorners = chatBubbleCorners
        self.wallpaper = wallpaper
        self.dateTimeFormat = dateTimeFormat
        self.nameDisplayOrder = nameDisplayOrder
        self.availableReactions = availableReactions
        self.reaction = reaction
        self.accountPeer = accountPeer
        self.toggleReaction = toggleReaction
    }
    
    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        Queue.mainQueue().async {
            let node = ReactionChatPreviewItemNode()
            node.preparePreview(item: self, params: params) { prepared in
                let (layout, apply) = node.asyncLayout(preparedPreviewNodes: prepared)(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
                node.contentSize = layout.contentSize
                node.insets = layout.insets
                completion(node, { (nil, { _ in apply(.None) }) })
            }
        }
    }
    
    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        Queue.mainQueue().async {
            if let nodeValue = node() as? ReactionChatPreviewItemNode {
                nodeValue.preparePreview(item: self, params: params) { prepared in
                    let (layout, apply) = nodeValue.asyncLayout(preparedPreviewNodes: prepared)(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
                    completion(layout, { _ in apply(animation) })
                }
            }
        }
    }
}

class ReactionChatPreviewItemNode: ListViewItemNode {
    private func showsPreview(_ state: ListViewItemNodeVisibility) -> Bool {
        guard case let .visible(fraction, rect) = state else { return false }
        return fraction > 0 && !rect.isEmpty
    }

    override var visibility: ListViewItemNodeVisibility {
        didSet {
            if let overlay = item?.wallpaperOverlay, showsPreview(oldValue) != showsPreview(visibility) {
                overlay(clippingNode.view, containerNode.view, showsPreview(visibility))
            }
        }
    }
    private var backgroundNode: WallpaperBackgroundNode?
    private let topStripeNode: ASDisplayNode
    private let bottomStripeNode: ASDisplayNode
    private let maskNode: ASImageNode
    
    private let clippingNode: ASDisplayNode
    private let containerNode: ASDisplayNode
    private var historyBackButton: ComponentView<Empty>?
    
    private var messageNode: ListViewItemNode?
    private var previewNodes: [ListViewItemNode] = []
    private var previewMessageIds: [EngineMessage.Id] = []
    private var previewRecognizer: TapLongTapOrDoubleTapGestureRecognizer?
    
    private var item: ReactionChatPreviewItem?
    private(set) weak var standaloneReactionAnimation: StandaloneReactionAnimation?
    
    private var animationCache: AnimationCache?
    
    private var genericReactionEffect: String?
    private var genericReactionEffectDisposable: Disposable?
    
    init() {
        self.topStripeNode = ASDisplayNode()
        self.topStripeNode.isLayerBacked = true
        
        self.bottomStripeNode = ASDisplayNode()
        self.bottomStripeNode.isLayerBacked = true
        
        self.maskNode = ASImageNode()
        self.maskNode.isUserInteractionEnabled = false
        
        self.clippingNode = ASDisplayNode()
        self.clippingNode.clipsToBounds = true
        self.clippingNode.layer.cornerRadius = 10.0
        
        self.containerNode = ASDisplayNode()
        self.containerNode.subnodeTransform = CATransform3DMakeRotation(CGFloat.pi, 0.0, 0.0, 1.0)
        
        super.init(layerBacked: false)
        
        self.addSubnode(self.clippingNode)
        self.clippingNode.addSubnode(self.containerNode)
    }
    
    deinit {
        self.genericReactionEffectDisposable?.dispose()
    }
    
    override func didLoad() {
        super.didLoad()
        
        let recognizer = TapLongTapOrDoubleTapGestureRecognizer(target: self, action: #selector(self.tapLongTapOrDoubleTapGesture(_:)))
        recognizer.tapActionAtPoint = { [weak self] point in
            guard let self else { return .fail }
            return self.item?.previewAllowsMessageInteraction == true ? .fail : .waitForDoubleTap
        }
        self.previewRecognizer = recognizer
        self.view.addGestureRecognizer(recognizer)
        self.updatePreviewGesture()
    }
    
    private func updatePreviewGesture() {
        self.previewRecognizer?.isEnabled = self.item?.previewMessages == nil
    }

    /// Complete every native child through its configuration/update callback
    /// before measuring the enclosing original Quick Reaction container.
    /// Keep collection correct whether the callback runs inline or is deferred.
    func preparePreview(item: ReactionChatPreviewItem, params: ListViewItemLayoutParams, completion: @escaping ([ListViewItemNode]) -> Void) {
        guard let messages = item.previewMessages, !messages.isEmpty else { completion([]); return }
        if self.backgroundNode == nil {
            self.backgroundNode = createWallpaperBackgroundNode(context: item.context, forChatDisplay: false)
        }
        self.backgroundNode?.update(wallpaper: item.wallpaper, animated: false)
        self.backgroundNode?.updateBubbleTheme(bubbleTheme: item.theme, bubbleCorners: item.chatBubbleCorners)
        var currentNodes = Dictionary(zip(self.previewMessageIds, self.previewNodes), uniquingKeysWith: { first, _ in first })
        let orderedMessages = Array(messages.reversed())
        var prepared = Array<ListViewItemNode?>(repeating: nil, count: messages.count)
        var remainingCount = messages.count
        func collect(_ node: ListViewItemNode, at index: Int) {
            let acceptsMenu = item.previewContextMenu != nil && (item.previewContextMenuMessageId == nil || item.previewContextMenuMessageId == orderedMessages[index].id)
            node.isUserInteractionEnabled = item.previewAllowsMessageInteraction || acceptsMenu
            prepared[index] = node
            remainingCount -= 1
            if remainingCount == 0 {
                completion(prepared.compactMap { $0 })
            }
        }
        let previews = orderedMessages.map { message in
            let acceptsMenu = item.previewContextMenuMessageId == nil || item.previewContextMenuMessageId == message.id
            return item.context.sharedContext.jerkgramMakeSettingsPreviewItem(context: item.context, messages: [message], theme: item.theme, strings: item.strings, wallpaper: item.wallpaper, fontSize: item.fontSize, chatBubbleCorners: item.chatBubbleCorners, dateTimeFormat: item.dateTimeFormat, nameOrder: item.nameDisplayOrder, forcedResourceStatus: nil, tapMessage: nil, clickThroughMessage: nil, backgroundNode: self.backgroundNode, availableReactions: nil, accountPeer: nil, isCentered: false, isPreview: false, isStandalone: false, rank: nil, rankRole: nil, isGiftMessageComposerPreview: false, activateGiftMessageInput: nil, openMessageContextMenu: acceptsMenu ? item.previewContextMenu : nil)
        }
        for (index, preview) in previews.enumerated() {
            let neighbors = ListViewItemNeighbors(
                previous: index == 0 ? nil : previews[index - 1].neighborDescriptor,
                next: index == previews.count - 1 ? nil : previews[index + 1].neighborDescriptor
            )
            if let current = currentNodes.removeValue(forKey: orderedMessages[index].id) {
                preview.updateNode(async: { $0() }, node: { current }, params: params, neighbors: neighbors, animation: .None, completion: { layout, apply in
                    current.contentSize = layout.contentSize
                    current.insets = layout.insets
                    current.frame = CGRect(origin: .zero, size: layout.size)
                    apply(ListViewItemApply())
                    collect(current, at: index)
                })
            } else {
                preview.nodeConfiguredForParams(async: { $0() }, params: params, synchronousLoads: false, neighbors: neighbors, completion: { created, apply in
                    apply().1(ListViewItemApply())
                    created.frame = CGRect(origin: .zero, size: CGSize(width: created.contentSize.width, height: created.contentSize.height + created.insets.top + created.insets.bottom))
                    collect(created, at: index)
                })
            }
        }
    }

    @objc private func tapLongTapOrDoubleTapGesture(_ recognizer: TapLongTapOrDoubleTapGestureRecognizer) {
        switch recognizer.state {
        case .ended:
            if let (gesture, _) = recognizer.lastRecognizedGestureAndLocation {
                switch gesture {
                case .doubleTap:
                    self.item?.toggleReaction()
                default:
                    break
                }
            }
        default:
            break
        }
    }
    
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let backView = self.historyBackButton?.view, !backView.isHidden,
           let hit = backView.hitTest(backView.convert(point, from: self.view), with: event) {
            return hit
        }
        if self.item?.previewAllowsMessageInteraction == true || self.item?.previewContextMenu != nil {
            return super.hitTest(point, with: event)
        }
        if self.bounds.contains(point) {
            return self.view
        } else {
            return nil
        }
    }
    
    private func beginReactionAnimation() {
        if let item = self.item, let updatedReaction = item.reaction, let availableReactions = item.availableReactions, let messageNode = self.messageNode as? ChatMessageItemNodeProtocol {
            if let _ = messageNode.targetReactionView(value: updatedReaction) {
                switch updatedReaction {
                case .builtin:
                    for reaction in availableReactions.reactions {
                        guard let centerAnimation = reaction.centerAnimation else {
                            continue
                        }
                        guard let aroundAnimation = reaction.aroundAnimation else {
                            continue
                        }
                        
                        if reaction.value == updatedReaction {
                            let reactionItem = ReactionItem(
                                reaction: ReactionItem.Reaction(rawValue: reaction.value),
                                appearAnimation: reaction.appearAnimation,
                                stillAnimation: reaction.selectAnimation,
                                listAnimation: centerAnimation,
                                largeListAnimation: reaction.activateAnimation,
                                applicationAnimation: aroundAnimation,
                                largeApplicationAnimation: reaction.effectAnimation,
                                isCustom: false
                            )
                            self.beginReactionAnimation(reactionItem: reactionItem)
                            
                            break
                        }
                    }
                case let .custom(fileId):
                    let _ = (item.context.engine.stickers.resolveInlineStickers(fileIds: [fileId])
                    |> deliverOnMainQueue).start(next: { [weak self] files in
                        guard let strongSelf = self else {
                            return
                        }
                        if let itemFile = files[fileId] {
                            let itemFile = TelegramMediaFile.Accessor(itemFile)
                            let reactionItem = ReactionItem(
                                reaction: ReactionItem.Reaction(rawValue: .custom(itemFile.fileId.id)),
                                appearAnimation: itemFile,
                                stillAnimation: itemFile,
                                listAnimation: itemFile,
                                largeListAnimation: itemFile,
                                applicationAnimation: nil,
                                largeApplicationAnimation: nil,
                                isCustom: true
                            )
                            strongSelf.beginReactionAnimation(reactionItem: reactionItem)
                        }
                    })
                case .stars:
                    for reaction in availableReactions.reactions {
                        guard let centerAnimation = reaction.centerAnimation else {
                            continue
                        }
                        guard let aroundAnimation = reaction.aroundAnimation else {
                            continue
                        }
                        
                        if reaction.value == updatedReaction {
                            let reactionItem = ReactionItem(
                                reaction: ReactionItem.Reaction(rawValue: reaction.value),
                                appearAnimation: reaction.appearAnimation,
                                stillAnimation: reaction.selectAnimation,
                                listAnimation: centerAnimation,
                                largeListAnimation: reaction.activateAnimation,
                                applicationAnimation: aroundAnimation,
                                largeApplicationAnimation: reaction.effectAnimation,
                                isCustom: false
                            )
                            self.beginReactionAnimation(reactionItem: reactionItem)
                            
                            break
                        }
                    }
                }
            }
        }
    }
    
    private func loadNextGenericReactionEffect(context: AccountContext) {
        self.genericReactionEffectDisposable?.dispose()
        self.genericReactionEffectDisposable = (ReactionContextNode.randomGenericReactionEffect(context: context) |> deliverOnMainQueue).start(next: { [weak self] path in
            guard let strongSelf = self else {
                return
            }
            strongSelf.genericReactionEffect = path
        })
    }
    
    private func beginReactionAnimation(reactionItem: ReactionItem) {
        if let item = self.item, let updatedReaction = item.reaction, let messageNode = self.messageNode as? ChatMessageItemNodeProtocol {
            if let targetView = messageNode.targetReactionView(value: updatedReaction) {
                if let standaloneReactionAnimation = self.standaloneReactionAnimation {
                    standaloneReactionAnimation.cancel()
                    standaloneReactionAnimation.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.2, removeOnCompletion: false, completion: { [weak standaloneReactionAnimation] _ in
                        standaloneReactionAnimation?.removeFromSupernode()
                    })
                    self.standaloneReactionAnimation = nil
                }
                
                let standaloneReactionAnimation = StandaloneReactionAnimation(genericReactionEffect: self.genericReactionEffect)
                self.loadNextGenericReactionEffect(context: item.context)
                self.standaloneReactionAnimation = standaloneReactionAnimation
                
                let animationCache = item.context.animationCache
                
                self.addSubnode(standaloneReactionAnimation)
                standaloneReactionAnimation.frame = self.bounds
                standaloneReactionAnimation.animateReactionSelection(
                    context: item.context, theme: item.theme, animationCache: animationCache, reaction: reactionItem,
                    avatarPeers: [],
                    playHaptic: false,
                    isLarge: false,
                    targetView: targetView,
                    addStandaloneReactionAnimation: nil,
                    completion: { [weak standaloneReactionAnimation] in
                    standaloneReactionAnimation?.removeFromSupernode()
                    }
                )
            }
        }
    }
    
    func asyncLayout(preparedPreviewNodes: [ListViewItemNode] = []) -> (_ item: ReactionChatPreviewItem, _ params: ListViewItemLayoutParams, _ neighbors: ItemListNeighbors) -> (ListViewItemNodeLayout, (ListViewItemUpdateAnimation) -> Void) {
        let currentNode = self.messageNode

        let previousItem = self.item
        var currentBackgroundNode = self.backgroundNode
        
        return { [weak self] item, params, neighbors in
            if currentBackgroundNode == nil {
                currentBackgroundNode = createWallpaperBackgroundNode(context: item.context, forChatDisplay: false)
                currentBackgroundNode?.update(wallpaper: item.wallpaper, animated: false)
                currentBackgroundNode?.updateBubbleTheme(bubbleTheme: item.theme, bubbleCorners: item.chatBubbleCorners)
            }

            let insets: UIEdgeInsets
            let separatorHeight = UIScreenPixel
            let separatorRightInset: CGFloat = item.systemStyle == .glass ? 16.0 : 0.0
            
            let userPeerId = EnginePeer.Id(namespace: Namespaces.Peer.CloudUser, id: EnginePeer.Id.Id._internalFromInt64Value(2))
            let chatPeerId = userPeerId
            
            var peers = EngineSimpleDictionary<EnginePeer.Id, EngineRawPeer>()
            let messages = EngineSimpleDictionary<EngineMessage.Id, EngineRawMessage>()
            
            peers[userPeerId] = TelegramUser(id: userPeerId, accessHash: nil, firstName: item.strings.Settings_QuickReactionSetup_DemoMessageAuthor, lastName: "", username: nil, phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil, nameColor: .preset(.blue), backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil, subscriberCount: nil, verificationIconFileId: nil)
            
            let messageText = item.strings.Settings_QuickReactionSetup_DemoMessageText
            
            var attributes: [EngineMessage.Attribute] = []
            if let reaction = item.reaction {
                var recentPeers: [ReactionsMessageAttribute.RecentPeer] = []
                if let accountPeer = item.accountPeer {
                    recentPeers.append(ReactionsMessageAttribute.RecentPeer(value: reaction, isLarge: false, isUnseen: false, isMy: true, peerId: accountPeer.id, timestamp: nil))
                    peers[accountPeer.id] = accountPeer
                }
                attributes.append(ReactionsMessageAttribute(canViewList: false, isTags: false, reactions: [MessageReaction(value: reaction, count: 1, chosenOrder: 0)], recentPeers: recentPeers, topPeers: []))
            }
            
            let messageItem = item.context.sharedContext.makeChatMessagePreviewItem(context: item.context, messages: [EngineMessage(EngineRawMessage(stableId: 1, stableVersion: 0, id: EngineMessage.Id(peerId: chatPeerId, namespace: 0, id: 1), globallyUniqueId: nil, groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: 66000, flags: [.Incoming], tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: nil, author: peers[userPeerId], text: messageText, attributes: attributes, media: [], peers: peers, associatedMessages: messages, associatedMessageIds: [], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:]))], theme: item.theme, strings: item.strings, wallpaper: item.wallpaper, fontSize: item.fontSize, chatBubbleCorners: item.chatBubbleCorners, dateTimeFormat: item.dateTimeFormat, nameOrder: item.nameDisplayOrder, forcedResourceStatus: nil, tapMessage: nil, clickThroughMessage: nil, backgroundNode: currentBackgroundNode, availableReactions: item.availableReactions, accountPeer: item.accountPeer.flatMap(EnginePeer.init), isCentered: true, isPreview: item.reaction == nil, isStandalone: false, rank: nil, rankRole: nil, isGiftMessageComposerPreview: false, activateGiftMessageInput: nil)
            
            var node: ListViewItemNode?
            if item.previewMessages == nil {
            if let current = currentNode {
                node = current
                messageItem.updateNode(async: { $0() }, node: { return current }, params: params, neighbors: .none, animation: .System(duration: 0.4, transition: ControlledTransition(duration: 0.4, curve: .spring, interactive: false)), completion: { (layout, apply) in
                    let nodeFrame = CGRect(origin: current.frame.origin, size: CGSize(width: layout.size.width, height: layout.size.height))
                    
                    current.contentSize = layout.contentSize
                    current.insets = layout.insets
                    current.frame = nodeFrame
                    
                    apply(ListViewItemApply())
                })
            } else {
                messageItem.nodeConfiguredForParams(async: { $0() }, params: params, synchronousLoads: false, neighbors: .none, completion: { messageNode, apply in
                    node = messageNode
                    
                    apply().1(ListViewItemApply())
                })
                node?.isUserInteractionEnabled = false
            }
            
            }
            let previewNodes = item.previewMessages == nil ? [] : preparedPreviewNodes
            let historyBackSize: CGFloat = item.closeHistory == nil ? 0.0 : 44.0
            var contentSize = CGSize(width: params.width, height: 16.0 + 16.0 + historyBackSize)
            if let node = node {
                contentSize.height += node.frame.size.height
            }
            if item.reaction == nil {
                //contentSize.height += 34.0
            }
            for previewNode in previewNodes { contentSize.height += previewNode.frame.height }
            insets = itemListNeighborsGroupedInsets(neighbors, params)
            
            let layout = ListViewItemNodeLayout(contentSize: contentSize, insets: insets)
            let layoutSize = layout.size
            
            return (layout, { [weak self] animation in
                if let strongSelf = self {
                    if let previousItem = strongSelf.item, previousItem.reaction != item.reaction {
                        if let standaloneReactionAnimation = strongSelf.standaloneReactionAnimation {
                            standaloneReactionAnimation.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.2, removeOnCompletion: false, completion: { [weak standaloneReactionAnimation] _ in
                                standaloneReactionAnimation?.removeFromSupernode()
                            })
                            strongSelf.standaloneReactionAnimation = nil
                        }
                    }
                       
                    if item.wallpaperOverlay == nil { strongSelf.item?.wallpaperOverlay?(strongSelf.clippingNode.view, strongSelf.containerNode.view, false) }
                    strongSelf.item = item
                    strongSelf.updatePreviewGesture()
                    
                    if let currentBackgroundNode {
                        currentBackgroundNode.update(wallpaper: item.wallpaper, animated: false)
                        currentBackgroundNode.updateBubbleTheme(bubbleTheme: item.theme, bubbleCorners: item.chatBubbleCorners)
                    }
                    
                    if item.previewMessages == nil && strongSelf.genericReactionEffectDisposable == nil {
                        strongSelf.loadNextGenericReactionEffect(context: item.context)
                    }
                    
                    strongSelf.containerNode.frame = CGRect(origin: CGPoint(), size: contentSize)
                    
                    animation.animator.updateFrame(layer: strongSelf.clippingNode.layer, frame: CGRect(origin: CGPoint(), size: contentSize), completion: nil)
                    
                    if let closeHistory = item.closeHistory {
                        let button = strongSelf.historyBackButton ?? ComponentView<Empty>()
                        strongSelf.historyBackButton = button
                        let size = CGSize(width: historyBackSize, height: historyBackSize)
                        let _ = button.update(transition: .immediate, component: AnyComponent(GlassBarButtonComponent(
                            size: size, backgroundColor: nil, isDark: true, state: .glass,
                            component: AnyComponentWithIdentity(id: "historyBack", component: AnyComponent(BundleIconComponent(name: "Navigation/Back", tintColor: .white))), action: { _ in closeHistory() }
                        )), environment: {}, containerSize: size)
                        if let view = button.view {
                            strongSelf.clippingNode.view.addSubview(view)
                            view.frame = CGRect(x: params.leftInset + 24.0, y: 8.0, width: size.width, height: size.height)
                            view.accessibilityLabel = item.strings.Common_Back
                        }
                    } else if let button = strongSelf.historyBackButton {
                        button.view?.removeFromSuperview()
                        strongSelf.historyBackButton = nil
                    }
                    // The chat container rotates its children. The final inset in
                    // chat coordinates is the top clearance in screen coordinates.
                    var topOffset = 16.0
                    if let node = node {
                        strongSelf.messageNode = node
                        if node.supernode == nil {
                            strongSelf.containerNode.addSubnode(node)
                        }
                        node.updateFrame(CGRect(origin: CGPoint(x: 0.0, y: topOffset), size: node.frame.size), within: layout.contentSize)
                        
                        topOffset += node.frame.size.height
                    }

                    for previous in strongSelf.previewNodes where !previewNodes.contains(where: { $0 === previous }) { previous.removeFromSupernode() }
                    if item.previewMessages != nil { strongSelf.messageNode?.removeFromSupernode(); strongSelf.messageNode = nil }
                    strongSelf.previewNodes = previewNodes
                    strongSelf.previewMessageIds = item.previewMessages.map { $0.reversed().map(\.id) } ?? []
                    for previewNode in previewNodes {
                        if previewNode.supernode == nil { strongSelf.containerNode.addSubnode(previewNode) }
                        previewNode.updateFrame(CGRect(origin: CGPoint(x: 0.0, y: topOffset), size: previewNode.frame.size), within: contentSize)
                        topOffset += previewNode.frame.height
                    }

                    strongSelf.topStripeNode.backgroundColor = item.theme.list.itemBlocksSeparatorColor
                    strongSelf.bottomStripeNode.backgroundColor = item.theme.list.itemBlocksSeparatorColor

                    if let currentBackgroundNode = currentBackgroundNode {
                        strongSelf.backgroundNode = currentBackgroundNode
                        if currentBackgroundNode.supernode == nil {
                            strongSelf.clippingNode.insertSubnode(currentBackgroundNode, at: 0)
                        }
                    }

                    if strongSelf.topStripeNode.supernode == nil {
                        strongSelf.clippingNode.insertSubnode(strongSelf.topStripeNode, at: 1)
                    }
                    if strongSelf.bottomStripeNode.supernode == nil {
                        strongSelf.clippingNode.insertSubnode(strongSelf.bottomStripeNode, at: 2)
                    }
                    if strongSelf.maskNode.supernode == nil {
                        strongSelf.addSubnode(strongSelf.maskNode)
                    }
                    let hasCorners = itemListHasRoundedBlockLayout(params)
                    var hasTopCorners = false
                    var hasBottomCorners = false
                    switch neighbors.top {
                        case .sameSection(false):
                            strongSelf.topStripeNode.isHidden = true
                        default:
                            hasTopCorners = true
                            strongSelf.topStripeNode.isHidden = hasCorners
                    }
                    let bottomStripeInset: CGFloat
                    let bottomStripeOffset: CGFloat
                    switch neighbors.bottom {
                        case .sameSection(false):
                            bottomStripeInset = 0.0
                            bottomStripeOffset = -separatorHeight
                            strongSelf.bottomStripeNode.isHidden = false
                        default:
                            bottomStripeInset = 0.0
                            bottomStripeOffset = 0.0
                            hasBottomCorners = true
                            strongSelf.bottomStripeNode.isHidden = hasCorners
                    }
                    
                    // A Winter conversation can be the first row of the mode group.
                    // Keep the shared edge straight and let ItemList mask the outer corners.
                    // The Settings field sits behind the list. Keep it out of
                    // the chat sample even while its wallpaper loads or fades.
                    if item.wallpaperOverlay != nil || previousItem?.wallpaperOverlay != nil {
                        strongSelf.clippingNode.backgroundColor = item.wallpaperOverlay == nil
                            ? nil : item.theme.list.itemBlocksBackgroundColor.withAlphaComponent(1)
                        strongSelf.clippingNode.layer.cornerRadius = item.wallpaperOverlay != nil && !hasBottomCorners ? 0 : 10
                    }
                    strongSelf.maskNode.image = hasCorners ? PresentationResourcesItemList.cornersImage(item.theme, top: hasTopCorners, bottom: hasBottomCorners, glass: item.systemStyle == .glass) : nil
                    
                    let backgroundFrame = CGRect(origin: CGPoint(x: 0.0, y: -min(insets.top, separatorHeight)), size: CGSize(width: params.width, height: contentSize.height + min(insets.top, separatorHeight) + min(insets.bottom, separatorHeight)))

                    let displayMode: WallpaperDisplayMode
                    if abs(params.availableHeight - params.width) < 100.0, params.availableHeight > 700.0 {
                        displayMode = .halfAspectFill
                    } else {
                        if backgroundFrame.width > backgroundFrame.height * 4.0 {
                            if params.availableHeight < 700.0 {
                                displayMode = .halfAspectFill
                            } else {
                                displayMode = .aspectFill
                            }
                        } else {
                            displayMode = .aspectFill
                        }
                    }
                    
                    if let backgroundNode = strongSelf.backgroundNode {
                        backgroundNode.frame = CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: CGSize(width: backgroundFrame.width, height: 500.0)).insetBy(dx: 0.0, dy: -100.0)
                        backgroundNode.update(wallpaper: item.wallpaper, animated: false)
                        backgroundNode.updateBubbleTheme(bubbleTheme: item.theme, bubbleCorners: item.chatBubbleCorners)
                        backgroundNode.updateLayout(size: backgroundNode.bounds.size, displayMode: displayMode, transition: .immediate)
                    }

                    item.wallpaperOverlay?(strongSelf.clippingNode.view, strongSelf.containerNode.view, strongSelf.showsPreview(strongSelf.visibility))
                    animation.animator.updateFrame(layer: strongSelf.maskNode.layer, frame: backgroundFrame.inset(by: UIEdgeInsets(top: 0.0, left: params.leftInset, bottom: 0.0, right: params.rightInset)), completion: nil)
                    
                    strongSelf.topStripeNode.frame = CGRect(origin: CGPoint(x: 0.0, y: -min(insets.top, separatorHeight)), size: CGSize(width: layoutSize.width, height: separatorHeight))
                    strongSelf.bottomStripeNode.frame = CGRect(origin: CGPoint(x: bottomStripeInset, y: contentSize.height + bottomStripeOffset), size: CGSize(width: layoutSize.width - bottomStripeInset - params.rightInset - separatorRightInset, height: separatorHeight))
                    
                    if let backView = strongSelf.historyBackButton?.view {
                        strongSelf.clippingNode.view.bringSubviewToFront(backView)
                    }

                    if let previousItem = previousItem, previousItem.reaction != item.reaction {
                        strongSelf.beginReactionAnimation()
                    }
                }
            })
        }
    }
    
    override func animateInsertion(_ currentTimestamp: Double, duration: Double, options: ListViewItemAnimationOptions) {
        self.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.4)
    }
    
    override func animateRemoved(_ currentTimestamp: Double, duration: Double) {
        self.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.15, removeOnCompletion: false)
    }
}

// Reuses the actual Quick Reaction item and its node/layout/gesture pipeline.
public func jerkgramQuickReactionPreviewItem(context: AccountContext, presentationData: PresentationData, sectionId: ItemListSectionId, messages: [EngineMessage], wallpaperOverlay: ((UIView, UIView, Bool) -> Void)? = nil, allowsMessageInteraction: Bool = false, closeHistory: (() -> Void)? = nil, contextMenuMessageId: EngineMessage.Id? = nil, contextMenu: ((EngineMessage, Bool, ASDisplayNode, CGRect, UIGestureRecognizer?, CGPoint?) -> Void)? = nil) -> ListViewItem {
    let item = ReactionChatPreviewItem(context: context, theme: presentationData.theme, strings: presentationData.strings, systemStyle: .glass, sectionId: sectionId, fontSize: presentationData.chatFontSize, chatBubbleCorners: presentationData.chatBubbleCorners, wallpaper: presentationData.chatWallpaper, dateTimeFormat: presentationData.dateTimeFormat, nameDisplayOrder: presentationData.nameDisplayOrder, availableReactions: nil, reaction: nil, accountPeer: nil, toggleReaction: {})
    item.wallpaperOverlay = wallpaperOverlay
    item.previewMessages = messages
    item.previewAllowsMessageInteraction = allowsMessageInteraction
    item.closeHistory = closeHistory
    item.previewContextMenuMessageId = contextMenuMessageId
    item.previewContextMenu = contextMenu
    return item
}
