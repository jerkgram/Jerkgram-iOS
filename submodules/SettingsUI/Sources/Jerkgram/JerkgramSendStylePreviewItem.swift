import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import AccountContext
import QuickReactionSetupController

// The original Quick Reaction item owns wallpaper, neighbours, clipping and
// message layout; the real message node handles formatting and spoiler taps.
final class JerkgramSendStylePreviewItem: ListViewItem, ItemListItem {
    private static let sampleTimestamp = Int32(Date().timeIntervalSince1970) - 60

    let context: AccountContext
    let presentationData: PresentationData
    let style: String
    let sectionId: ItemListSectionId

    init(context: AccountContext, presentationData: PresentationData, style: String, sectionId: ItemListSectionId) {
        self.context = context
        self.presentationData = presentationData
        self.style = style
        self.sectionId = sectionId
    }

    private func nativePreview() -> ListViewItem {
        return jerkgramQuickReactionPreviewItem(context: self.context, presentationData: self.presentationData, sectionId: self.sectionId, messages: [self.previewMessage()], allowsMessageInteraction: true)
    }

    private func previewMessage() -> EngineMessage {
        let peerId = EnginePeer.Id(namespace: Namespaces.Peer.CloudUser, id: EnginePeer.Id.Id._internalFromInt64Value(1))
        let authorId = EnginePeer.Id(namespace: Namespaces.Peer.CloudUser, id: EnginePeer.Id.Id._internalFromInt64Value(2))
        let author = TelegramUser(id: authorId, accessHash: nil, firstName: "", lastName: "", username: nil, phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil, subscriberCount: nil, verificationIconFileId: nil)
        var peers = EngineSimpleDictionary<EnginePeer.Id, EngineRawPeer>()
        peers[authorId] = author
        let strings = self.presentationData.strings.jerkgram
        let prefix = strings.sendStyleExamplePrefix
        let body = strings.sendStyleExampleBody
        let range = (prefix as NSString).length ..< ((prefix as NSString).length + (body as NSString).length)
        let type: MessageTextEntityType?
        let version: UInt32
        switch self.style {
        case "bold": type = .Bold; version = 1
        case "italic": type = .Italic; version = 2
        case "monospace": type = .Code; version = 3
        case "strikethrough": type = .Strikethrough; version = 4
        case "underline": type = .Underline; version = 5
        case "spoiler": type = .Spoiler; version = 6
        default: type = nil; version = 0
        }
        let entities = type.map { [MessageTextEntity(range: range, type: $0)] } ?? []
        let attributes: [EngineMessage.Attribute] = entities.isEmpty ? [] : [TextEntitiesMessageAttribute(entities: entities)]
        return EngineMessage(EngineRawMessage(stableId: 901, stableVersion: version,
            id: EngineMessage.Id(peerId: peerId, namespace: 0, id: 901), globallyUniqueId: nil,
            groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: Self.sampleTimestamp, flags: [], tags: [],
            globalTags: [], localTags: [], customTags: [], forwardInfo: nil, author: author,
            text: prefix + body, attributes: attributes, media: [], peers: peers,
            associatedMessages: EngineSimpleDictionary(), associatedMessageIds: [], associatedMedia: [:],
            associatedThreadInfo: nil, associatedStories: [:]))
    }

    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams,
        synchronousLoads: Bool, neighbors: ListViewItemNeighbors,
        completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        self.nativePreview().nodeConfiguredForParams(async: async, params: params, synchronousLoads: synchronousLoads,
            neighbors: neighbors, completion: completion)
    }

    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode,
        params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation,
        completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        self.nativePreview().updateNode(async: async, node: node, params: params, neighbors: neighbors,
            animation: animation, completion: completion)
    }
}
