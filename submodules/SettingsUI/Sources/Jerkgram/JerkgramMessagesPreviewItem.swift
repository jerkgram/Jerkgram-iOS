import Foundation
import UIKit
import AsyncDisplayKit
import SwiftSignalKit
import Display
import TelegramCore
import TelegramPresentationData
import ItemListUI
import AccountContext
import QuickReactionSetupController

// Settings-only sample data: never inserted into the account or sent to a peer.
final class JerkgramMessagesPreviewItem: ListViewItem, ItemListItem {
    private static let sampleTimestamp = Int32(Date().timeIntervalSince1970) - 300

    let context: AccountContext
    let presentationData: PresentationData
    let showDeleted: Bool
    let showEditHistory: Bool
    let portableReply: Bool
    let sectionId: ItemListSectionId
    let presentController: (ViewController) -> Void
    let showingHistory: Bool
    let openHistory: () -> Void
    var compactExample = false
    var wallpaperOverlay: ((UIView, UIView, Bool) -> Void)?

    init(context: AccountContext, presentationData: PresentationData, showDeleted: Bool, showEditHistory: Bool, portableReply: Bool, sectionId: ItemListSectionId, presentController: @escaping (ViewController) -> Void, showingHistory: Bool, openHistory: @escaping () -> Void) {
        self.context = context
        self.presentationData = presentationData
        self.showDeleted = showDeleted
        self.showEditHistory = showEditHistory
        self.portableReply = portableReply
        self.sectionId = sectionId
        self.presentController = presentController
        self.showingHistory = showingHistory
        self.openHistory = openHistory
    }

    // Use the original Quick Reaction container, layout and gesture recognizer.
    private func nativePreview() -> ListViewItem {
        if let overlay = self.wallpaperOverlay {
            return jerkgramQuickReactionPreviewItem(context: context, presentationData: presentationData, sectionId: sectionId,
                messages: sampleMessages(), wallpaperOverlay: overlay)
        }
        let samples = self.sampleMessages()
        guard let message = samples.first(where: { $0.id.id == 2 }) else {
            return jerkgramQuickReactionPreviewItem(context: self.context, presentationData: self.presentationData, sectionId: self.sectionId, messages: samples)
        }
        if self.showingHistory {
            let history = self.context.sharedContext.jerkgramPreviewEditHistoryMessages(message: message)
            return jerkgramQuickReactionPreviewItem(context: self.context, presentationData: self.presentationData, sectionId: self.sectionId, messages: history, closeHistory: self.openHistory)
        }
        guard self.showEditHistory else {
            return jerkgramQuickReactionPreviewItem(context: self.context, presentationData: self.presentationData, sectionId: self.sectionId, messages: samples)
        }
        return jerkgramQuickReactionPreviewItem(context: self.context, presentationData: self.presentationData, sectionId: self.sectionId, messages: samples, contextMenuMessageId: message.id, contextMenu: { [self] message, selectAll, node, _, gesture, _ in
            let visibleArea: () -> CGRect? = { [weak node] in
                var current: ASDisplayNode? = node
                while let candidate = current {
                    if let list = candidate as? ListView, let window = list.view.window {
                        return list.view.convert(list.bounds, to: window).intersection(window.bounds)
                    }
                    current = candidate.supernode
                }
                // ItemList may use a different backend. Keep the viewport fresh
                // without making the callback depend on one concrete list class.
                guard let node, let window = node.view.window else { return nil }
                return window.bounds
            }
            guard let controller = self.context.sharedContext.jerkgramMakeSettingsPreviewContextController(presentationData: self.presentationData, message: message, selectAll: selectAll, node: node, recognizer: gesture, visibleArea: visibleArea, historyTitle: self.presentationData.strings.jerkgram.messageHistory, openHistory: self.openHistory) else {
                return
            }
            self.presentController(controller)
        })
    }

    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        self.nativePreview().nodeConfiguredForParams(async: async, params: params, synchronousLoads: synchronousLoads, neighbors: neighbors, completion: completion)
    }

    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        self.nativePreview().updateNode(async: async, node: node, params: params, neighbors: neighbors, animation: animation, completion: completion)
    }

    var russian: Bool { self.presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru") }
    var original: String { self.russian ? "Встречаемся в 18:00." : "Let's meet at 18:00." }
    var edited: String { self.russian ? "Встречаемся в 19:00." : "Let's meet at 19:00." }
    var deleted: String { self.russian ? "Я забронировала столик." : "I booked a table." }
    var reply: String { self.russian ? "Спасибо, до встречи!" : "Thanks, see you there!" }
    var author: String { self.russian ? "Анна" : "Anna" }

    func sampleMessages() -> [EngineMessage] {
        let sampleTimestamp = Self.sampleTimestamp
        let peerId = EnginePeer.Id(namespace: Namespaces.Peer.CloudUser, id: EnginePeer.Id.Id._internalFromInt64Value(1))
        let otherPeerId = EnginePeer.Id(namespace: Namespaces.Peer.CloudUser, id: EnginePeer.Id.Id._internalFromInt64Value(2))
        let authorPeer = TelegramUser(id: peerId, accessHash: nil, firstName: self.author, lastName: "", username: nil, phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil, subscriberCount: nil, verificationIconFileId: nil)
        let outgoingPeer = TelegramUser(id: otherPeerId, accessHash: nil, firstName: "", lastName: "", username: nil, phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil, subscriberCount: nil, verificationIconFileId: nil)
        var peers = EngineSimpleDictionary<EnginePeer.Id, EngineRawPeer>()
        peers[peerId] = authorPeer
        peers[otherPeerId] = outgoingPeer
        func message(id: Int32, text: String, outgoing: Bool = false, attributes: [EngineMessage.Attribute] = [], associated: EngineSimpleDictionary<EngineMessage.Id, EngineRawMessage> = EngineSimpleDictionary()) -> EngineRawMessage {
            return EngineRawMessage(stableId: UInt32(id), stableVersion: 0, id: EngineMessage.Id(peerId: peerId, namespace: 0, id: id), globallyUniqueId: nil, groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: sampleTimestamp + id * 60, flags: outgoing ? [] : [.Incoming], tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: nil, author: outgoing ? outgoingPeer : authorPeer, text: text, attributes: attributes, media: [], peers: peers, associatedMessages: associated, associatedMessageIds: [], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:])
        }
        if self.wallpaperOverlay != nil {
            if compactExample {
                return [EngineMessage(message(id: 1, text: russian ? "Встречаемся в 19:00?" : "See you at 7?"))]
            }
            return [EngineMessage(message(id: 1, text: russian ? "Встречаемся в 19:00?" : "See you at 7?")),
                    EngineMessage(message(id: 2, text: russian ? "Да, до встречи!" : "Yes, see you then!", outgoing: true))]
        }
        let deleted = message(id: 1, text: self.deleted, attributes: [JerkgramMessageAttribute(originalText: self.deleted, editHistoryTexts: [], editHistoryDates: [], isDeleted: true, deletedAt: sampleTimestamp + 120)])
        let edited = message(id: 2, text: self.edited, attributes: [
            EditedMessageAttribute(date: sampleTimestamp + 150, isHidden: false),
            JerkgramMessageAttribute(originalText: self.original, editHistoryTexts: [self.original, self.edited], editHistoryDates: [String(sampleTimestamp + 120), String(sampleTimestamp + 150)], isDeleted: false, deletedAt: 0)
        ])
        var messages: [EngineMessage] = []
        if self.showDeleted { messages.append(EngineMessage(deleted)) }
        messages.append(EngineMessage(edited))
        if self.portableReply {
            // Same native BlockQuote and UTF-16 ranges as a portable reply. The
            // concise demo has one paragraph boundary, not the real transport's
            // additional empty paragraph. Do not change real sending for a sample.
            // No server reply reference, custom height or quote renderer.
            let quote = self.author + "\n" + self.deleted
            let entities = [
                MessageTextEntity(range: 0 ..< (self.author as NSString).length, type: .Bold),
                MessageTextEntity(range: 0 ..< (quote as NSString).length, type: .BlockQuote(isCollapsed: false))
            ]
            messages.append(EngineMessage(message(id: 3, text: quote + "\n" + self.reply, outgoing: true, attributes: [TextEntitiesMessageAttribute(entities: entities)])))
        } else {
            var associated = EngineSimpleDictionary<EngineMessage.Id, EngineRawMessage>()
            associated[deleted.id] = deleted
            messages.append(EngineMessage(message(id: 3, text: self.reply, outgoing: true, attributes: [ReplyMessageAttribute(messageId: deleted.id, threadMessageId: nil, quote: nil, isQuote: false, innerSubject: nil)], associated: associated)))
        }
        return messages
    }

}
