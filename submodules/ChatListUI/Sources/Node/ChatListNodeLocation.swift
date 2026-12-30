import Foundation
import Postbox
import TelegramCore
import SwiftSignalKit
import Display
import TelegramUIPreferences
import AccountContext

public enum ChatListNodeLocation: Equatable {
    case initial(count: Int, filter: ChatListFilter?)
    case navigation(index: EngineChatList.Item.Index, filter: ChatListFilter?)
    case scroll(index: EngineChatList.Item.Index, sourceIndex: EngineChatList.Item.Index, scrollPosition: ListViewScrollPosition, animated: Bool, filter: ChatListFilter?)
    
    public var filter: ChatListFilter? {
        switch self {
        case let .initial(_, filter):
            return filter
        case let .navigation(_, filter):
            return filter
        case let .scroll(_, _, _, _, filter):
            return filter
        }
    }
}

public struct ChatListNodeViewUpdate {
    public let list: EngineChatList
    public let type: ViewUpdateType
    public let scrollPosition: ChatListNodeViewScrollPosition?
    
    public init(list: EngineChatList, type: ViewUpdateType, scrollPosition: ChatListNodeViewScrollPosition?) {
        self.list = list
        self.type = type
        self.scrollPosition = scrollPosition
    }
}

private func communityPeerId(item: EngineChatList.Item) -> EnginePeer.Id? {
    guard case let .chatList(peerId) = item.id else {
        return nil
    }
    if let peer = item.renderedPeer.peer, case let .community(community) = peer, community.collapsedInDialogs == true {
        return peerId
    } else {
        return nil
    }
}

private func filteredCommunityChatListItems(_ items: [EngineChatList.Item]) -> [EngineChatList.Item] {
    return items.filter { item in
        if let peer = item.renderedPeer.peer, case let .community(community) = peer {
            return community.collapsedInDialogs == true
        } else {
            return true
        }
    }
}

private func chatListNodeViewUpdateWithCommunitySummaries(account: Account, update: ChatListNodeViewUpdate) -> Signal<ChatListNodeViewUpdate, NoError> {
    let baseItems = filteredCommunityChatListItems(update.list.items)
    let baseList = EngineChatList(
        items: baseItems,
        groupItems: update.list.groupItems,
        additionalItems: update.list.additionalItems,
        hasEarlier: update.list.hasEarlier,
        hasLater: update.list.hasLater,
        isLoading: update.list.isLoading
    )
    let baseUpdate = ChatListNodeViewUpdate(list: baseList, type: update.type, scrollPosition: update.scrollPosition)

    let communityIds = baseItems.compactMap { item in
        return communityPeerId(item: item)
    }
    if communityIds.isEmpty {
        return .single(baseUpdate)
    }

    var isFirstSummary = true
    return communityChatListItemSummaries(postbox: account.postbox, communityIds: communityIds)
    |> map { summaries -> ChatListNodeViewUpdate in
        let updatedType: ViewUpdateType
        let updatedScrollPosition: ChatListNodeViewScrollPosition?
        if isFirstSummary {
            updatedType = update.type
            updatedScrollPosition = update.scrollPosition
            isFirstSummary = false
        } else {
            updatedType = .Generic
            updatedScrollPosition = nil
        }

        let items = baseItems.map { item -> EngineChatList.Item in
            guard let communityId = communityPeerId(item: item), let summary = summaries[communityId], summary.hasLinkedPeers else {
                return item
            }
            let messages = summary.topMessage.map { [$0] } ?? item.messages
            return item.withUpdatedCommunitySummary(messages: messages, readCounters: summary.readCounters ?? item.readCounters)
        }

        let list = EngineChatList(
            items: items,
            groupItems: baseList.groupItems,
            additionalItems: baseList.additionalItems,
            hasEarlier: baseList.hasEarlier,
            hasLater: baseList.hasLater,
            isLoading: baseList.isLoading
        )
        return ChatListNodeViewUpdate(list: list, type: updatedType, scrollPosition: updatedScrollPosition)
    }
}

public func chatListFilterPredicate(filter: ChatListFilterData, accountPeerId: EnginePeer.Id) -> ChatListFilterPredicate {
    var includePeers = Set(filter.includePeers.peers)
    var excludePeers = Set(filter.excludePeers)
    
    if !filter.includePeers.pinnedPeers.isEmpty {
        includePeers.subtract(filter.includePeers.pinnedPeers)
        excludePeers.subtract(filter.includePeers.pinnedPeers)
    }
    
    var includeAdditionalPeerGroupIds: [PeerGroupId] = []
    if !filter.excludeArchived {
        includeAdditionalPeerGroupIds.append(Namespaces.PeerGroup.archive)
    }
    
    // A chat with an unread mention counts as unread, and a muted one as unmuted (the counter index's mention key).
    var messageCounterKind: MessageCounterKind?
    if filter.excludeRead || filter.excludeMuted {
        messageCounterKind = .mention
    }
    return ChatListFilterPredicate(includePeerIds: includePeers, excludePeerIds: excludePeers, pinnedPeerIds: filter.includePeers.pinnedPeers, messageCounterKind: messageCounterKind, includeAdditionalPeerGroupIds: includeAdditionalPeerGroupIds, include: { peer, isMuted, isUnread, isContact, messageTagSummaryResult in
        // Saved Messages is a contact in a folder's chat types, as in TDLib (`DialogFilter::need_dialog`), whether or
        // not the contact list holds the account itself: it enters and leaves that list with each user object the
        // server sends for the account (`updateContacts`), so going by it made the folder's list change with it.
        let isContact = isContact || peer.id == accountPeerId
        if filter.excludeRead {
            var effectiveUnread = isUnread
            if let messageTagSummaryResult = messageTagSummaryResult, messageTagSummaryResult {
                effectiveUnread = true
            }
            if !effectiveUnread {
                return false
            }
        }
        if filter.excludeMuted {
            if isMuted {
                if let messageTagSummaryResult = messageTagSummaryResult, messageTagSummaryResult {
                } else {
                    return false
                }
            }
        }
        if !filter.categories.contains(.contacts) && isContact {
            if let user = peer as? TelegramUser {
                if user.botInfo == nil && !user.flags.contains(.isSupport) {
                    return false
                }
            } else if let _ = peer as? TelegramSecretChat {
                return false
            }
        }
        if !filter.categories.contains(.nonContacts) && !isContact {
            if let user = peer as? TelegramUser {
                if user.botInfo == nil {
                    return false
                }
            } else if let _ = peer as? TelegramSecretChat {
                return false
            }
        }
        if !filter.categories.contains(.bots) {
            if let user = peer as? TelegramUser {
                if user.botInfo != nil || user.flags.contains(.isSupport) {
                    return false
                }
            }
        }
        if !filter.categories.contains(.groups) {
            if let _ = peer as? TelegramGroup {
                return false
            } else if let channel = peer as? TelegramChannel {
                if case .group = channel.info {
                    return false
                }
            } else if let _ = peer as? TelegramCommunity {
                return false
            }
        }
        if !filter.categories.contains(.channels) {
            if let channel = peer as? TelegramChannel {
                if case .broadcast = channel.info {
                    return false
                }
            }
        }
        return true
    })
}

/// The chat list's temporary "Show Unread" mode: the chats of `base` (every chat of the group when nil) that have
/// something unread, a mention included. A folder's own `excludeRead` cannot express it: a folder's included and pinned
/// chats bypass its rules (`ChatListFilterPredicate.includes`), so the mode moves them into the `include` closure,
/// where the unread rule applies to them too. Pinned chats lose their pinned place while the mode is on.
func chatListUnreadOnlyFilterPredicate(base: ChatListFilterPredicate?) -> ChatListFilterPredicate {
    return ChatListFilterPredicate(includePeerIds: Set(), excludePeerIds: base?.excludePeerIds ?? Set(), pinnedPeerIds: [], messageCounterKind: .mention, includeAdditionalPeerGroupIds: base?.includeAdditionalPeerGroupIds ?? [], include: { peer, isMuted, isUnread, isContact, messageTagSummaryResult in
        if !isUnread && messageTagSummaryResult != true {
            return false
        }
        guard let base else {
            return true
        }
        let includePeerId: PeerId
        if let associatedPeerId = peer.associatedPeerId, peer.associatedPeerOverridesIdentity {
            includePeerId = associatedPeerId
        } else {
            includePeerId = peer.id
        }
        if base.pinnedPeerIds.contains(peer.id) || base.includePeerIds.contains(includePeerId) {
            return true
        }
        return base.include(peer, isMuted, isUnread, isContact, messageTagSummaryResult)
    })
}

public func chatListViewForLocation(chatListLocation: ChatListControllerLocation, location: ChatListNodeLocation, account: Account, shouldLoadCanMessagePeer: Bool, unreadOnly: Bool = false, navigationCount: Int = 80) -> Signal<ChatListNodeViewUpdate, NoError> {
    let accountPeerId = account.peerId

    switch chatListLocation {
    case let .chatList(groupId):
        var filterPredicate: ChatListFilterPredicate?
        if let filter = location.filter, case let .filter(_, _, _, data) = filter {
            filterPredicate = chatListFilterPredicate(filter: data, accountPeerId: account.peerId)
        } else {
            filterPredicate = nil
        }
        if unreadOnly {
            filterPredicate = chatListUnreadOnlyFilterPredicate(base: filterPredicate)
        }
        
        switch location {
        case let .initial(count, _):
            let signal: Signal<(ChatListView, ViewUpdateType), NoError>
            signal = account.viewTracker.tailChatListView(groupId: groupId._asGroup(), filterPredicate: filterPredicate, count: count, shouldLoadCanMessagePeer: shouldLoadCanMessagePeer)
            return signal
            |> map { view, updateType -> ChatListNodeViewUpdate in
                return ChatListNodeViewUpdate(list: EngineChatList(view, accountPeerId: accountPeerId), type: updateType, scrollPosition: nil)
            }
            |> mapToSignal { update -> Signal<ChatListNodeViewUpdate, NoError> in
                return chatListNodeViewUpdateWithCommunitySummaries(account: account, update: update)
            }
        case let .navigation(index, _):
            guard case let .chatList(index) = index else {
                return .never()
            }
            var first = true
            return account.viewTracker.aroundChatListView(groupId: groupId._asGroup(), filterPredicate: filterPredicate, index: index, count: navigationCount, shouldLoadCanMessagePeer: shouldLoadCanMessagePeer)
            |> map { view, updateType -> ChatListNodeViewUpdate in
                let genericType: ViewUpdateType
                if first {
                    first = false
                    genericType = ViewUpdateType.UpdateVisible
                } else {
                    genericType = updateType
                }
                return ChatListNodeViewUpdate(list: EngineChatList(view, accountPeerId: accountPeerId), type: genericType, scrollPosition: nil)
            }
            |> mapToSignal { update -> Signal<ChatListNodeViewUpdate, NoError> in
                return chatListNodeViewUpdateWithCommunitySummaries(account: account, update: update)
            }
        case let .scroll(index, sourceIndex, scrollPosition, animated, _):
            guard case let .chatList(index) = index else {
                return .never()
            }
            
            let directionHint: ListViewScrollToItemDirectionHint = sourceIndex > .chatList(index) ? .Down : .Up
            let chatScrollPosition: ChatListNodeViewScrollPosition = .index(index: index, position: scrollPosition, directionHint: directionHint, animated: animated)
            var first = true
            return account.viewTracker.aroundChatListView(groupId: groupId._asGroup(), filterPredicate: filterPredicate, index: index, count: navigationCount, shouldLoadCanMessagePeer: shouldLoadCanMessagePeer)
            |> map { view, updateType -> ChatListNodeViewUpdate in
                let genericType: ViewUpdateType
                let scrollPosition: ChatListNodeViewScrollPosition? = first ? chatScrollPosition : nil
                if first {
                    first = false
                    genericType = ViewUpdateType.UpdateVisible
                } else {
                    genericType = updateType
                }
                return ChatListNodeViewUpdate(list: EngineChatList(view, accountPeerId: accountPeerId), type: genericType, scrollPosition: scrollPosition)
            }
            |> mapToSignal { update -> Signal<ChatListNodeViewUpdate, NoError> in
                return chatListNodeViewUpdateWithCommunitySummaries(account: account, update: update)
            }
        }
    case let .forum(peerId):
        let viewKey: PostboxViewKey = .messageHistoryThreadIndex(
            id: peerId,
            summaryComponents: ChatListEntrySummaryComponents(counterKinds: [.mention, .reaction, .pollVote])
        )
        
        let readStateKey: PostboxViewKey = .combinedReadState(peerId: peerId, handleThreads: false)
        
        var isFirst = false
        return account.postbox.combinedView(keys: [viewKey, readStateKey])
        |> map { views -> ChatListNodeViewUpdate in
            guard let view = views.views[viewKey] as? MessageHistoryThreadIndexView else {
                preconditionFailure()
            }
            guard let readStateView = views.views[readStateKey] as? CombinedReadStateView else {
                preconditionFailure()
            }
            
            var maxReadId: Int32 = 0
            if let state = readStateView.state?.states.first(where: { $0.0 == Namespaces.Message.Cloud }) {
                if case let .idBased(maxIncomingReadId, _, _, _, _) = state.1 {
                    maxReadId = maxIncomingReadId
                }
            }
            
            var items: [EngineChatList.Item] = []
            for item in view.items {
                guard let peer = view.peer else {
                    continue
                }
                guard let data = item.info.get(MessageHistoryThreadData.self) else {
                    continue
                }
                
                let defaultPeerNotificationSettings: TelegramPeerNotificationSettings = (view.peerNotificationSettings as? TelegramPeerNotificationSettings) ?? .defaultSettings
                
                var hasUnseenMentions = false
                
                var isMuted = false
                switch data.notificationSettings.muteState {
                case .muted:
                    isMuted = true
                case .unmuted:
                    isMuted = false
                case .default:
                    if case .default = data.notificationSettings.muteState {
                        if case .muted = defaultPeerNotificationSettings.muteState {
                            isMuted = true
                        }
                    }
                }
                
                // The topic's counter keys (a local read has already left them).
                hasUnseenMentions = (item.messageCounters[.mention]?.count ?? 0) > 0
                let hasUnseenReactions = (item.messageCounters[.reaction]?.count ?? 0) > 0
                let hasUnseenPollVotes = (item.messageCounters[.pollVote]?.count ?? 0) > 0
                
                let pinnedIndex: EngineChatList.Item.PinnedIndex
                if let index = item.pinnedIndex {
                    pinnedIndex = .index(index)
                } else {
                    pinnedIndex = .none
                }
                
                var topicMaxIncomingReadId = data.maxIncomingReadId
                if data.maxIncomingReadId == 0 && maxReadId != 0 && Int64(maxReadId) <= item.id {
                    topicMaxIncomingReadId = max(topicMaxIncomingReadId, maxReadId)
                }
                
                let readCounters = EnginePeerReadCounters(state: CombinedPeerReadState(states: [(Namespaces.Message.Cloud, .idBased(maxIncomingReadId: topicMaxIncomingReadId, maxOutgoingReadId: data.maxOutgoingReadId, maxKnownId: 1, count: data.incomingUnreadCount, markedUnread: false))]), isMuted: false)
                
                var draft: EngineChatList.Draft?
                if let embeddedState = item.embeddedInterfaceState, let _ = embeddedState.overrideChatTimestamp {
                    if let opaqueState = _internal_decodeStoredChatInterfaceState(state: embeddedState) {
                        if let text = opaqueState.synchronizeableInputState?.text {
                            draft = EngineChatList.Draft(text: text, entities: opaqueState.synchronizeableInputState?.entities ?? [])
                        }
                    }
                }
                
                items.append(EngineChatList.Item(
                    id: .forum(item.id),
                    index: .forum(pinnedIndex: pinnedIndex, timestamp: item.index.timestamp, threadId: item.id, namespace: item.index.id.namespace, id: item.index.id.id),
                    messages: item.topMessage.flatMap { [EngineMessage($0)] } ?? [],
                    readCounters: readCounters,
                    isMuted: isMuted,
                    draft: draft,
                    threadData: data,
                    renderedPeer: EngineRenderedPeer(peer: EnginePeer(peer)),
                    presence: nil,
                    hasUnseenMentions: hasUnseenMentions,
                    hasUnseenReactions: hasUnseenReactions,
                    hasUnseenPollVotes: hasUnseenPollVotes,
                    forumTopicData: nil,
                    topForumTopicItems: [],
                    hasFailed: false,
                    isContact: false,
                    autoremoveTimeout: nil,
                    storyStats: nil,
                    displayAsTopicList: false,
                    isPremiumRequiredToMessage: false,
                    mediaDraftContentType: nil
                ))
            }
            
            let list = EngineChatList(
                items: items.reversed(),
                groupItems: [],
                additionalItems: [],
                hasEarlier: false,
                hasLater: false,
                isLoading: view.isLoading
            )
            
            let type: ViewUpdateType
            if isFirst {
                type = .Initial
            } else {
                type = .Generic
            }
            isFirst = false
            return ChatListNodeViewUpdate(list: list, type: type, scrollPosition: nil)
        }
    case let .savedMessagesChats(peerId):
        let viewKey: PostboxViewKey = .savedMessagesIndex(peerId: peerId)
        let interfaceStateKey: PostboxViewKey = .chatInterfaceState(peerId: peerId)
        
        var isFirst = true
        return account.postbox.combinedView(keys: [viewKey, interfaceStateKey])
        |> map { views -> ChatListNodeViewUpdate in
            guard let view = views.views[viewKey] as? MessageHistorySavedMessagesIndexView else {
                preconditionFailure()
            }
            
            var draft: EngineChatList.Draft?
            if let interfaceStateView = views.views[interfaceStateKey] as? ChatInterfaceStateView {
                if let embeddedState = interfaceStateView.value, let _ = embeddedState.overrideChatTimestamp {
                    if let opaqueState = _internal_decodeStoredChatInterfaceState(state: embeddedState) {
                        if let text = opaqueState.synchronizeableInputState?.text {
                            draft = EngineChatList.Draft(text: text, entities: opaqueState.synchronizeableInputState?.entities ?? [])
                        }
                    }
                }
            }
             
            var items: [EngineChatList.Item] = []
            for item in view.items {
                guard let sourcePeer = item.peer else {
                    continue
                }
                
                let sourceId = PeerId(item.id)
                
                var messages: [EngineMessage] = []
                if let topMessage = item.topMessage {
                    messages.append(EngineMessage(topMessage))
                }
                
                let mappedMessageIndex = MessageIndex(id: MessageId(peerId: sourceId, namespace: item.index.id.namespace, id: item.index.id.id), timestamp: item.index.timestamp)
                
                let readCounters = EnginePeerReadCounters(state: CombinedPeerReadState(states: [(Namespaces.Message.Cloud, .idBased(maxIncomingReadId: 0, maxOutgoingReadId: 0, maxKnownId: 0, count: Int32(item.unreadCount), markedUnread: item.markedUnread))]), isMuted: false)
                
                var itemDraft: EngineChatList.Draft?
                if let embeddedState = item.embeddedInterfaceState, let _ = embeddedState.overrideChatTimestamp {
                    if let opaqueState = _internal_decodeStoredChatInterfaceState(state: embeddedState) {
                        if let text = opaqueState.synchronizeableInputState?.text {
                            itemDraft = EngineChatList.Draft(text: text, entities: opaqueState.synchronizeableInputState?.entities ?? [])
                        }
                    }
                }
                
                items.append(EngineChatList.Item(
                    id: .chatList(sourceId),
                    index: .chatList(ChatListIndex(pinningIndex: item.pinnedIndex.flatMap(UInt16.init), messageIndex: mappedMessageIndex)),
                    messages: messages,
                    readCounters: readCounters,
                    isMuted: false,
                    draft: sourceId == accountPeerId ? draft : itemDraft,
                    threadData: nil,
                    renderedPeer: EngineRenderedPeer(peer: EnginePeer(sourcePeer)),
                    presence: nil,
                    hasUnseenMentions: false,
                    hasUnseenReactions: false,
                    hasUnseenPollVotes: false,
                    forumTopicData: nil,
                    topForumTopicItems: [],
                    hasFailed: false,
                    isContact: false,
                    autoremoveTimeout: nil,
                    storyStats: nil,
                    displayAsTopicList: false,
                    isPremiumRequiredToMessage: false,
                    mediaDraftContentType: nil
                ))
            }
            
            let list = EngineChatList(
                items: items.reversed(),
                groupItems: [],
                additionalItems: [],
                hasEarlier: false,
                hasLater: false,
                isLoading: view.isLoading
            )
            
            let type: ViewUpdateType
            if isFirst {
                type = .Initial
            } else {
                type = .Generic
            }
            isFirst = false
            return ChatListNodeViewUpdate(list: list, type: type, scrollPosition: nil)
        }
    }
}

/// Marks every chat of `groupId` (and of the groups the folder also includes) read, within `filter` when given: the
/// selection toolbar's Read All and a folder's Read All, on both chat list screens.
public func chatListMarkAllChatsRead(context: AccountContext, groupId: EngineChatList.Group, filter: ChatListFilter?) -> Signal<Never, NoError> {
    let filterPredicate: ChatListFilterPredicate?
    if let filter, case let .filter(_, _, _, data) = filter {
        filterPredicate = chatListFilterPredicate(filter: data, accountPeerId: context.account.peerId)
    } else {
        filterPredicate = nil
    }
    var markItems: [(groupId: EngineChatList.Group, filterPredicate: ChatListFilterPredicate?)] = []
    markItems.append((groupId, filterPredicate))
    if let filterPredicate = filterPredicate {
        for additionalGroupId in filterPredicate.includeAdditionalPeerGroupIds {
            markItems.append((EngineChatList.Group(additionalGroupId), filterPredicate))
        }
    }
    return context.engine.messages.markAllChatsAsReadInteractively(items: markItems)
}

/// A menu can outlive the folder it describes. Stop the lookup if that
/// definition disappears or changes. Only a successful empty response permits
/// creation of a new link, never failure or revocation.
public func chatListFolderLinksForSharing(context: AccountContext, folder: ChatListFilter) -> Signal<[ExportedChatFolderLink], NoError> {
    guard folder.canShareFolderLink else { return .complete() }
    let peers = context.engine.peers
    func allowed(_ position: Int) -> Bool {
        return context.isPremium || position < Int(context.userLimits.maxFoldersCount)
    }
    return peers.updatedChatListFilters()
    |> map { filters -> Int? in
        var position = 0
        for filter in filters {
            guard case let .filter(id, _, _, _) = filter, id >= 0 else { continue }
            if filter == folder { return position }
            position += 1
        }
        return nil
    }
    |> distinctUntilChanged
    |> deliverOnMainQueue
    |> mapToSignal { position -> Signal<[ExportedChatFolderLink]?, NoError> in
        guard let position, allowed(position) else { return .single(nil) }
        return peers.getExportedChatFolderLinks(id: folder.id)
        |> deliverOnMainQueue
        |> map { links in allowed(position) ? links : nil }
    }
    |> take(1)
    |> mapToSignal { links -> Signal<[ExportedChatFolderLink], NoError> in
        guard let links else { return .complete() }
        return .single(links)
    }
}

/// Whether every chat of a folder is muted, and the chats (`ChatListControllerImpl.tabContextGesture`'s Mute All /
/// Unmute All); nil for a folder that is gone.
public func chatListFolderPeersMuteState(context: AccountContext, filterId: Int32?) -> Signal<(areMuted: Bool, peerIds: [EnginePeer.Id])?, NoError> {
    return context.engine.peers.currentChatListFilters()
    |> take(1)
    |> mapToSignal { filters -> Signal<(areMuted: Bool, peerIds: [EnginePeer.Id])?, NoError> in
        guard let filter = filters.first(where: { $0.id == filterId }) else {
            return .single(nil)
        }
        guard case let .filter(_, _, _, data) = filter else {
            return .single(nil)
        }

        let filterPredicate: ChatListFilterPredicate = chatListFilterPredicate(filter: data, accountPeerId: context.account.peerId)
        return context.engine.peers.getChatListPeers(filterPredicate: filterPredicate)
        |> mapToSignal { peers -> Signal<(areMuted: Bool, peerIds: [EnginePeer.Id])?, NoError> in
            let peerIds = peers.map(\.id)
            return context.engine.data.get(
                EngineDataMap(peerIds.map(TelegramEngine.EngineData.Item.Peer.NotificationSettings.init(id:))),
                TelegramEngine.EngineData.Item.NotificationSettings.Global()
            )
            |> map { list, globalSettings -> (areMuted: Bool, peerIds: [EnginePeer.Id])? in
                for peer in peers {
                    switch list[peer.id]?.muteState {
                    case .unmuted:
                        return (false, peerIds)
                    case .default:
                        let globalValue: EngineGlobalNotificationSettings.CategorySettings
                        switch peer {
                        case .user, .secretChat:
                            globalValue = globalSettings.privateChats
                        case .legacyGroup:
                            globalValue = globalSettings.groupChats
                        case let .channel(channel):
                            if case .broadcast = channel.info {
                                globalValue = globalSettings.channels
                            } else {
                                globalValue = globalSettings.groupChats
                            }
                        case .community:
                            globalValue = globalSettings.channels
                        }
                        if globalValue.enabled {
                            return (false, peerIds)
                        }
                    default:
                        break
                    }
                }
                return (true, peerIds)
            }
        }
    }
}

/// The row source for both chat list screens. Engine indices stay attached
/// to the original chats, even when previews change their display order.
public func chatListPageViewForLocation(chatListLocation: ChatListControllerLocation, location: ChatListNodeLocation, context: AccountContext, mode: ChatListNodeMode, queue: Queue, unreadOnly: Bool, navigationCount: Int = 80) -> Signal<ChatListNodeViewUpdate, NoError> {
    let loadCanMessage: Bool
    if case .peers = mode {
        loadCanMessage = true
    } else {
        loadCanMessage = false
    }
    let source = chatListViewForLocation(chatListLocation: chatListLocation, location: location, account: context.account, shouldLoadCanMessagePeer: loadCanMessage, unreadOnly: unreadOnly, navigationCount: navigationCount)
    guard case .chatList = mode else { return source }
    let saved: Bool
    if case .savedMessagesChats = chatListLocation { saved = true } else { saved = false }
    return projectedChatListPage(source, account: context.account, queue: queue, saved: saved,
                                 orderingOnly: false, policy: chatListPreviewPolicy(context))
}

private func chatListPreviewPolicy(_ context: AccountContext) -> Signal<(Bool, JerkgramAuthorRules.Snapshot), NoError> {
    let preference = (context as? JerkgramGroupVisibilityProviding)?.jerkgramGroupVisibility
    let blocked = (preference?.changes ?? .single(.none)) |> map { $0.messages } |> distinctUntilChanged
    return combineLatest(blocked, JerkgramAuthorRules.hidden(account: context.account))
}

private func projectedChatListPage(_ source: Signal<ChatListNodeViewUpdate, NoError>, account: Account, queue: Queue,
                                   saved: Bool, orderingOnly: Bool, policy: Signal<(Bool, JerkgramAuthorRules.Snapshot), NoError>) -> Signal<ChatListNodeViewUpdate, NoError> {
    return Signal { subscriber in
        let page = GroupPreviewPage(account: account, queue: queue, subscriber: subscriber, saved: saved, orderingOnly: orderingOnly)
        let settings = (policy |> deliverOn(queue))
            .start(next: { [weak page] enabled, hidden in page?.setEnabled(enabled, hidden: hidden) })
        let list = (source |> deliverOn(queue)).start(next: { [weak page] in page?.update($0) })
        return ActionDisposable {
            settings.dispose()
            list.dispose()
            page.work.dispose()
        }
    }
}

/// Cmd+Alt+N counts chats from the displayed top, excluding ads and headers.
/// Supply the loaded rows in display order when the top is present. Both
/// callers consume the result in the engine's oldest-first order.
public func chatListNumberedChats<Rows: Sequence>(top: Rows?, location: ChatListControllerLocation, context: AccountContext, mode: ChatListNodeMode, queue: Queue, filter: ChatListFilter?, unreadOnly: Bool) -> Signal<[(index: EngineChatList.Item.Index, peer: EnginePeer?)], NoError> where Rows.Element == ChatListNodeEntry {
    if let top {
        var chats: [(index: EngineChatList.Item.Index, peer: EnginePeer?)] = []
        for case let .PeerEntry(data) in top where data.promoInfo == nil {
            chats.append((data.index, data.peer.peer))
            if chats.count == 10 { break }
        }
        chats.reverse()
        return .single(chats)
    }

    let page: Signal<ChatListNodeViewUpdate, NoError>
    if case .chatList = mode, case .chatList = location {
        let account = context.account
        // A previous preview can fall below the tenth row. Both lists
        // initially display 50 chats. Size and project the same window
        // under one policy, restarting if it changes before delivery.
        page = chatListPreviewPolicy(context)
        |> mapToSignal { blocked, hidden -> Signal<ChatListNodeViewUpdate, NoError> in
            let projected = blocked || !hidden.isEmpty
            let source = chatListViewForLocation(chatListLocation: location, location: .initial(count: projected ? 50 : 10, filter: filter),
                                                 account: account, shouldLoadCanMessagePeer: false, unreadOnly: unreadOnly)
            guard projected else { return source |> deliverOn(queue) }
            return projectedChatListPage(source, account: account, queue: queue, saved: false,
                                         orderingOnly: true, policy: .single((blocked, hidden)))
        }
    } else {
        page = chatListPageViewForLocation(chatListLocation: location, location: .initial(count: 10, filter: filter),
                                           context: context, mode: mode, queue: queue, unreadOnly: unreadOnly)
    }
    return page
    |> take(1)
    |> map { update in
        var items = update.list.items
        if items.contains(where: { $0.previousPreviewOrder != nil }) {
            items.sort { ($0.previousPreviewOrder ?? $0.index) < ($1.previousPreviewOrder ?? $1.index) }
        }
        return items.suffix(10).map { ($0.index, $0.renderedPeer.peer) }
    }
}

private func groupPreviewAuthor(_ message: Message, peerId: PeerId, accountId: PeerId) -> PeerId? {
    guard message.id.peerId == peerId, message.id.namespace == Namespaces.Message.Cloud,
          message.flags.contains(.Incoming), let id = message.author?.id,
          id.namespace == Namespaces.Peer.CloudUser, id != accountId else { return nil }
    return id
}

private func groupPreviewPeerId(_ peer: EnginePeer?) -> PeerId? {
    guard let peer else { return nil }
    switch peer {
    case .legacyGroup:
        return peer.id
    case let .channel(channel):
        guard case .group = channel.info else { return nil }
        return peer.id
    default:
        return nil
    }
}

/// Only touched on the page's serial queue. A request keeps its scroll until
/// the first delivered row set, even when a newer list cancels a pending read.
private final class GroupPreviewPage {
    let account: Account
    let queue: Queue
    let subscriber: Subscriber<ChatListNodeViewUpdate, NoError>
    let work = MetaDisposable()
    private let saved: Bool
    private let orderingOnly: Bool
    private var enabled: Bool?
    private var hidden: JerkgramAuthorRules.Snapshot?
    private var latest: ChatListNodeViewUpdate?
    private var windows: GroupUnreadWindows?

    init(account: Account, queue: Queue, subscriber: Subscriber<ChatListNodeViewUpdate, NoError>, saved: Bool, orderingOnly: Bool) {
        self.saved = saved
        self.orderingOnly = orderingOnly
        self.account = account
        self.queue = queue
        self.subscriber = subscriber
    }

    func setEnabled(_ enabled: Bool, hidden: JerkgramAuthorRules.Snapshot) {
        // Cached replacements and counts belong to exactly one filtering policy.
        self.work.set(nil)
        self.windows = nil
        self.hidden = hidden
        self.enabled = enabled
        self.refresh()
    }

    func update(_ update: ChatListNodeViewUpdate) {
        if let pending = self.latest, update.scrollPosition == nil,
           pending.scrollPosition != nil || (pending.type == .UpdateVisible && update.type == .Generic) {
            self.latest = ChatListNodeViewUpdate(list: update.list, type: pending.type, scrollPosition: pending.scrollPosition)
        } else {
            self.latest = update
        }
        self.refresh()
    }

    private func deliver(_ list: EngineChatList) {
        guard let update = self.latest else { return }
        if update.type != .Generic || update.scrollPosition != nil {
            self.latest = ChatListNodeViewUpdate(list: update.list, type: .Generic, scrollPosition: nil)
        }
        self.subscriber.putNext(ChatListNodeViewUpdate(list: list, type: update.type, scrollPosition: update.scrollPosition))
    }

    private func refresh() {
        guard let enabled = self.enabled, let hidden = self.hidden, let update = self.latest else { return }
        if self.windows != nil {
            self.work.set(nil)
        }
        // OFF passes each input directly, without per-update signals, locks,
        // candidates or a second subscription to the underlying chat list.
        guard enabled || !hidden.isEmpty,
              let job = GroupPreviewRead(list: update.list, accountId: self.account.peerId,
                                         hideBlocked: enabled, hidden: hidden, saved: self.saved, orderingOnly: self.orderingOnly) else {
            self.windows = nil
            self.deliver(update.list)
            return
        }
        let windows = self.windows ?? GroupUnreadWindows { [weak self, queue] originating in
            queue.justDispatch { [weak self, weak originating] in
                guard let self, let originating, self.windows === originating else { return }
                self.refresh()
            }
        }
        self.windows = windows
        let operation = MetaDisposable()
        self.work.set(ActionDisposable {
            _ = job.cancelled.swap(true)
            operation.dispose()
        })
        self.read(job, windows: windows, operation: operation)
    }

    private func read(_ job: GroupPreviewRead, windows: GroupUnreadWindows, operation: MetaDisposable) {
        let step = MetaDisposable()
        operation.set(step)
        let result = self.account.postbox.transaction { [weak windows, weak job] transaction -> GroupPreviewRead.Step in
            guard let windows, let job else { return .cancelled }
            return job.advance(transaction: transaction, windows: windows)
        }
        step.set((result |> deliverOn(self.queue)).start(next: { [weak self, weak windows, weak job] result in
            guard let self, let windows, let job, !job.cancelled.with({ $0 }) else { return }
            switch result {
            case .cancelled:
                break
            case .more:
                self.read(job, windows: windows, operation: operation)
            case let .ready(list):
                self.work.set(nil)
                self.deliver(list)
            }
        }))
    }
}

/// Page-local summaries, mutated only on the Postbox queue. No persistent
/// index, full messages, fetches or holes registered for loading.
private final class GroupUnreadWindows {
    struct Replacement {
        var skipped = Set<PeerId>()
        var id: MessageId?
        var author: PeerId?
    }

    struct Window {
        let index: EngineChatList.Item.Index
        let counters: EnginePeerReadCounters?
        let top: [(MessageIndex, UInt32, PeerId?)]
        let counts: [PeerId: Int]
        let replacement: Replacement?
        var hiddenCount = 0

        func matches(_ item: EngineChatList.Item, peerId: PeerId, accountId: PeerId) -> Bool {
            guard self.index == item.index, self.counters == item.readCounters, self.top.count == item.messages.count else { return false }
            for (slot, message) in item.messages.enumerated() {
                let author = groupPreviewAuthor(message._asMessage(), peerId: peerId, accountId: accountId)
                if self.top[slot] != (message.index, message.stableVersion, author) { return false }
            }
            return true
        }
    }

    var previous: [PeerId: Window] = [:]
    private(set) var generation = 0
    private var histories = Set<PeerId>()
    private var authors = Set<PeerId>()
    private var blocked: Set<PeerId>?
    private var complete = false
    private var observation: Disposable?
    private let refresh: (GroupUnreadWindows) -> Void

    init(refresh: @escaping (GroupUnreadWindows) -> Void) {
        self.refresh = refresh
    }

    deinit {
        self.observation?.dispose()
    }

    func isBlocked(_ id: PeerId, transaction: Transaction) -> Bool {
        if let blocked = self.blocked, self.authors.contains(id) {
            return blocked.contains(id)
        }
        return (transaction.getPeerCachedData(peerId: id) as? CachedUserData)?.isBlocked == true
    }

    // Only a fully observed, unchanged page can reuse its aggregate. Mixed
    // summary pages and interrupted reads still rebuild the observation set.
    func snapshot(items: [EngineChatList.Item], indices: [Int], accountId: PeerId) -> Set<PeerId>? {
        guard self.complete, let blocked = self.blocked, self.previous.count == indices.count else { return nil }
        for index in indices {
            let item = items[index]
            guard case let .chatList(id) = item.id, let window = self.previous[id],
                  window.matches(item, peerId: id, accountId: accountId) else { return nil }
        }
        return blocked
    }

    func observe(transaction: Transaction, histories: Set<PeerId>, authors: Set<PeerId>, blocked: Set<PeerId>, complete: Bool = false) {
        self.complete = complete
        self.blocked = blocked
        guard self.histories != histories || self.authors != authors else { return }
        self.histories = histories
        self.authors = authors
        self.observation?.dispose()
        self.observation = transaction.observeHistoryChanges(peerIds: histories, cachedPeerIds: authors) { [weak self] changed in
            guard let self else { return }
            for peer in changed { self.previous.removeValue(forKey: peer) }
            self.blocked = nil
            self.generation &+= 1
            self.refresh(self)
        }
    }
}

/// The entire page is delivered at once. Bound cold history reads per
/// transaction, observe each prefix before yielding, and discard an incomplete
/// projection on any intervening invalidation. All state except the cancellation
/// flag is used exclusively by serial Postbox transactions.
private final class GroupPreviewRead {
    enum Step {
        case cancelled
        case more
        case ready(EngineChatList)
    }

    // Summaries do not own the group's history or its unread frontier.
    // A previous message could even belong to a different topic.
    private enum Summary {
        case archive(index: Int, peerId: PeerId, author: PeerId)
        case additional(index: Int, peerId: PeerId)
        case item(index: Int, peerId: PeerId)
    }

    let cancelled = Atomic(value: false)
    private let list: EngineChatList
    private let accountId: PeerId
    private let candidates: [Int]
    private var cursor = 0
    private let summaries: [Summary]
    private var summaryCursor = 0
    private var generation: Int?
    private var items: [EngineChatList.Item]
    private var groups: [EngineChatList.GroupItem]
    private var additional: [EngineChatList.AdditionalItem]
    private var next: [PeerId: GroupUnreadWindows.Window] = [:]
    private var histories = Set<PeerId>()
    private var authors = Set<PeerId>()
    private var blocked = Set<PeerId>()
    private var changed = false

    private let hidden: JerkgramAuthorRules.Snapshot
    private let blockedGroups: Set<PeerId>
    private let orderingOnly: Bool

    init?(list: EngineChatList, accountId: PeerId, hideBlocked: Bool, hidden: JerkgramAuthorRules.Snapshot, saved: Bool, orderingOnly: Bool) {
        var blockedGroups = Set<PeerId>()
        func applies(_ peer: EnginePeer?, _ id: PeerId) -> Bool {
            if hideBlocked && groupPreviewPeerId(peer) == id {
                blockedGroups.insert(id)
                return true
            }
            return hidden.applies(to: id)
        }
        var candidates: [Int] = []
        var summaries: [Summary] = []
        func hasAuthor(_ item: EngineChatList.Item, peerId: PeerId) -> Bool {
            return item.messages.contains { groupPreviewAuthor($0._asMessage(), peerId: peerId, accountId: accountId) != nil }
        }
        for (index, item) in list.items.enumerated() {
            guard let peer = item.renderedPeer.peer else { continue }
            if saved, let id = item.messages.first?.id.peerId {
                if applies(peer, id), hasAuthor(item, peerId: id) { summaries.append(.item(index: index, peerId: id)) }
                continue
            }
            switch item.id {
            case let .chatList(peerId):
                guard peer.id == peerId else { continue }
                if case .community = peer, let top = item.messages.first,
                   let linked = top.peers[top.id.peerId], applies(EnginePeer(linked), top.id.peerId),
                   hasAuthor(item, peerId: top.id.peerId) {
                    summaries.append(.item(index: index, peerId: top.id.peerId))
                } else if applies(peer, peerId) {
                    // A global rule about another user cannot change this
                    // private chat's unread count. Still check actual senders
                    // on the supplied preview, including atypical senders.
                    let needsCount = !orderingOnly && (item.readCounters?.count ?? 0) > 0 &&
                        (peerId.namespace != Namespaces.Peer.CloudUser || hidden.matches(authorId: peerId, chatId: peerId))
                    if needsCount || item.messages.contains(where: { message in
                        guard let author = groupPreviewAuthor(message._asMessage(), peerId: peerId, accountId: accountId) else { return false }
                        return blockedGroups.contains(peerId) || hidden.matches(authorId: author, chatId: peerId)
                    }) {
                        candidates.append(index)
                    }
                }
            case .forum:
                if applies(peer, peer.id), hasAuthor(item, peerId: peer.id) {
                    summaries.append(.item(index: index, peerId: peer.id))
                }
            }
        }
        if !list.hasLater {
            for (index, group) in list.groupItems.enumerated() {
                guard let top = group.topMessage,
                      applies(group.items.first(where: { $0.peer.peer?.id == top.id.peerId })?.peer.peer, top.id.peerId),
                      let author = groupPreviewAuthor(top._asMessage(), peerId: top.id.peerId, accountId: accountId) else { continue }
                summaries.append(.archive(index: index, peerId: top.id.peerId, author: author))
            }
            for (index, entry) in list.additionalItems.enumerated() {
                let item = entry.item
                guard case let .chatList(peerId) = item.id, applies(item.renderedPeer.peer, peerId),
                      hasAuthor(item, peerId: peerId) else { continue }
                summaries.append(.additional(index: index, peerId: peerId))
            }
        }
        guard !candidates.isEmpty || !summaries.isEmpty else { return nil }
        self.accountId = accountId
        self.list = list
        self.items = list.items
        self.candidates = candidates
        self.hidden = hidden
        self.blockedGroups = blockedGroups
        self.orderingOnly = orderingOnly
        self.summaries = summaries
        self.groups = list.groupItems
        self.additional = list.additionalItems
    }

    func advance(transaction: Transaction, windows: GroupUnreadWindows) -> Step {
        if let generation = self.generation, generation != windows.generation { return .cancelled }
        self.generation = windows.generation
        let start = self.cursor
        let cached = start == 0 && self.summaries.isEmpty ? windows.snapshot(items: self.list.items, indices: self.candidates, accountId: self.accountId) : nil
        var remaining = 1024
        func blocked(_ id: PeerId) -> Bool {
            if let cached { return cached.contains(id) }
            if self.authors.insert(id).inserted, windows.isBlocked(id, transaction: transaction) {
                self.blocked.insert(id)
            }
            return self.blocked.contains(id)
        }

        func excluded(_ author: PeerId, in peerId: PeerId) -> Bool {
            return self.hidden.matches(authorId: author, chatId: peerId) || (self.blockedGroups.contains(peerId) && blocked(author))
        }

        // A nil result keeps the original array. Single previews are common.
        func filteredMessages(_ item: EngineChatList.Item, peerId: PeerId) -> [EngineMessage]? {
            func hidden(_ message: EngineMessage) -> Bool {
                return groupPreviewAuthor(message._asMessage(), peerId: peerId, accountId: self.accountId).map { excluded($0, in: peerId) } == true
            }
            guard let first = item.messages.firstIndex(where: hidden) else { return nil }
            var result = Array(item.messages[..<first])
            for message in item.messages[(first + 1)...] where !hidden(message) {
                result.append(message)
            }
            return result
        }

        while self.cursor < self.candidates.count {
            guard !self.cancelled.with({ $0 }) else { return .cancelled }
            let index = self.candidates[self.cursor]
            let item = self.list.items[index]
            guard case let .chatList(peerId) = item.id else { return .cancelled }
            let filtered = filteredMessages(item, peerId: peerId)
            let filtersTop = filtered != nil
            var visible = filtered ?? item.messages
            let needsPrevious = filtersTop && visible.isEmpty
            let unread = max(0, Int(item.readCounters?.count ?? 0))
            let historyLimit = unread == 0 ? 0 : min(512, unread + 32)
            // Ordering needs the same replacement horizon as the displayed
            // row, including long hidden runs. It never needs badge counts.
            let countLimit = self.orderingOnly ? 0 : historyLimit
            let limit = needsPrevious ? max(64, historyLimit) : countLimit
            var hiddenCount = 0
            if limit > 0 {
                var window = windows.previous[peerId]
                if cached == nil, window?.matches(item, peerId: peerId, accountId: self.accountId) != true { window = nil }
                if needsPrevious {
                    if let candidate = window?.replacement, cached != nil || candidate.skipped.allSatisfy({ excluded($0, in: peerId) }) {
                        if let id = candidate.id {
                            if let message = transaction.getMessage(id),
                               groupPreviewAuthor(message, peerId: peerId, accountId: self.accountId) == candidate.author,
                               candidate.author.map({ excluded($0, in: peerId) }) != true {
                                visible = [EngineMessage(message)]
                            } else {
                                window = nil
                            }
                        }
                    } else {
                        window = nil
                    }
                }
                var cacheable = true
                if window == nil {
                    if cached != nil {
                        // A replacement disappeared despite the observed version.
                        // Retry without mixing cached and newly observed authors.
                        windows.previous.removeValue(forKey: peerId)
                        self.cursor = 0
                        self.items = self.list.items
                        self.changed = false
                        return .more
                    }
                    guard limit <= remaining else { break }
                    remaining -= limit
                    let view = transaction.getMessagesHistoryViewState(
                        input: .single(peerId: peerId, threadId: nil), ignoreMessagesInTimestampRange: nil,
                        ignoreMessageIds: [], count: limit, clipHoles: true, anchor: .upperBound,
                        namespaces: .just([Namespaces.Message.Cloud]))
                    let upperBound = item.messages.lazy.map(\.index).max()
                    var counts: [PeerId: Int] = [:]
                    var seen = Set<MessageId>()
                    func add(_ message: Message) {
                        guard let author = groupPreviewAuthor(message, peerId: peerId, accountId: self.accountId),
                              item.readCounters?.isIncomingMessageIndexRead(message.index) == false,
                              seen.insert(message.id).inserted else { return }
                        counts[author, default: 0] += 1
                    }
                    if countLimit > 0 {
                        for message in item.messages { add(message._asMessage()) }
                    }
                    var replacement = needsPrevious ? GroupUnreadWindows.Replacement() : nil
                    if !view.isLoading {
                        // The larger fallback window must not widen unread accounting.
                        for (offset, entry) in view.entries.reversed().enumerated() {
                            if offset >= countLimit && (!needsPrevious || !visible.isEmpty) { break }
                            let message = entry.message
                            if let upperBound, message.index > upperBound { continue }
                            if offset < countLimit && !entry.isRead { add(message) }
                            if needsPrevious && visible.isEmpty {
                                let author = groupPreviewAuthor(message, peerId: peerId, accountId: self.accountId)
                                if let id = author, excluded(id, in: peerId) {
                                    replacement?.skipped.insert(id)
                                } else {
                                    replacement?.id = message.id
                                    replacement?.author = author
                                    visible = [EngineMessage(message)]
                                }
                            }
                        }
                    }
                    // An entirely hidden, fully loaded window is also a result.
                    // History, author and scope changes invalidate it just like
                    // a visible replacement. Never cache an unresolved view.
                    cacheable = !view.isLoading
                    let top = item.messages.map { ($0.index, $0.stableVersion, groupPreviewAuthor($0._asMessage(), peerId: peerId, accountId: self.accountId)) }
                    window = GroupUnreadWindows.Window(index: item.index, counters: item.readCounters, top: top, counts: counts, replacement: replacement)
                }
                if var window {
                    if cached == nil {
                        self.histories.insert(peerId)
                        window.hiddenCount = window.counts.reduce(into: 0) { total, pair in
                            if excluded(pair.key, in: peerId) { total += pair.value }
                        }
                        if cacheable { self.next[peerId] = window }
                    }
                    hiddenCount = window.hiddenCount
                }
            }
            if filtersTop || hiddenCount > 0 {
                self.changed = true
                self.items[index] = item.withUpdatedCommunitySummary(messages: visible, readCounters: item.readCounters?.displayingHiddenGroupMessages(hiddenCount), usesPreviousGroupPreview: needsPrevious && !visible.isEmpty)
            }
            self.cursor += 1
        }
        func filtered(_ item: EngineChatList.Item, peerId: PeerId) -> EngineChatList.Item? {
            guard let messages = filteredMessages(item, peerId: peerId) else { return nil }
            return item.withUpdatedCommunitySummary(messages: messages, readCounters: item.readCounters)
        }
        // A full history slice can still include the archive. Bound the
        // number of summary rows independently for long forum lists.
        let summaryEnd = min(self.summaries.count, self.summaryCursor + 1024)
        while self.summaryCursor < summaryEnd {
            guard !self.cancelled.with({ $0 }) else { return .cancelled }
            switch self.summaries[self.summaryCursor] {
            case let .archive(index, peerId, author):
                if excluded(author, in: peerId) {
                    // Both the title and VoiceOver already use chat names for
                    // a nil message. The badge counts chats, not messages.
                    let group = self.groups[index]
                    self.groups[index] = EngineChatList.GroupItem(id: group.id, topMessage: nil, items: group.items, unreadCount: group.unreadCount)
                    self.changed = true
                }
            case let .additional(index, peerId):
                let entry = self.additional[index]
                if let item = filtered(entry.item, peerId: peerId) {
                    self.additional[index] = EngineChatList.AdditionalItem(item: item, promoInfo: entry.promoInfo)
                    self.changed = true
                }
            case let .item(index, peerId):
                if let item = filtered(self.items[index], peerId: peerId) {
                    self.items[index] = item
                    self.changed = true
                }
            }
            self.summaryCursor += 1
        }
        guard !self.cancelled.with({ $0 }) else { return .cancelled }
        if self.cursor < self.candidates.count || self.summaryCursor < self.summaries.count {
            // A busy list can replace the request between every two slices.
            // Reuse already observed rows on restart, without publishing a
            // partial page or retaining rows from an abandoned request.
            if start == 0 && !windows.previous.isEmpty {
                var peers = Set<PeerId>()
                for index in self.candidates {
                    if case let .chatList(id) = self.list.items[index].id { peers.insert(id) }
                }
                windows.previous = windows.previous.filter { peers.contains($0.key) }
            }
            for index in self.candidates[start ..< self.cursor] {
                if case let .chatList(id) = self.list.items[index].id {
                    windows.previous[id] = self.next[id]
                }
            }
            windows.observe(transaction: transaction, histories: self.histories.union(windows.previous.keys), authors: self.authors, blocked: self.blocked)
            return .more
        }
        if cached == nil {
            windows.previous = self.next
            windows.observe(transaction: transaction, histories: self.histories, authors: self.authors, blocked: self.blocked,
                            complete: self.summaries.isEmpty && self.next.count == self.candidates.count)
        }
        if !self.changed { return .ready(self.list) }
        return .ready(EngineChatList(items: self.items, groupItems: self.groups, additionalItems: self.additional,
                                     hasEarlier: self.list.hasEarlier, hasLater: self.list.hasLater, isLoading: self.list.isLoading))
    }
}
