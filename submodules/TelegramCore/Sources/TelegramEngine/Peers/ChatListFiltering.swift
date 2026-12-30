import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi


public struct ChatListFilterPeerCategories: OptionSet, Hashable {
    public var rawValue: Int32
    
    public init(rawValue: Int32) {
        self.rawValue = rawValue
    }
    
    public static let contacts = ChatListFilterPeerCategories(rawValue: 1 << 0)
    public static let nonContacts = ChatListFilterPeerCategories(rawValue: 1 << 1)
    public static let groups = ChatListFilterPeerCategories(rawValue: 1 << 2)
    public static let channels = ChatListFilterPeerCategories(rawValue: 1 << 3)
    public static let bots = ChatListFilterPeerCategories(rawValue: 1 << 4)
    
    public static let all: ChatListFilterPeerCategories = [
        .contacts,
        .nonContacts,
        .groups,
        .channels,
        .bots
    ]
}

private struct ChatListFilterPeerApiCategories: OptionSet {
    var rawValue: Int32
    
    init(rawValue: Int32) {
        self.rawValue = rawValue
    }
    
    static let contacts = ChatListFilterPeerApiCategories(rawValue: 1 << 0)
    static let nonContacts = ChatListFilterPeerApiCategories(rawValue: 1 << 1)
    static let groups = ChatListFilterPeerApiCategories(rawValue: 1 << 2)
    static let channels = ChatListFilterPeerApiCategories(rawValue: 1 << 3)
    static let bots = ChatListFilterPeerApiCategories(rawValue: 1 << 4)
}

extension ChatListFilterPeerCategories {
    init(apiFlags: Int32) {
        let flags = ChatListFilterPeerApiCategories(rawValue: apiFlags)
        var result: ChatListFilterPeerCategories = []
        if flags.contains(.contacts) {
            result.insert(.contacts)
        }
        if flags.contains(.nonContacts) {
            result.insert(.nonContacts)
        }
        if flags.contains(.groups) {
            result.insert(.groups)
        }
        if flags.contains(.channels) {
            result.insert(.channels)
        }
        if flags.contains(.bots) {
            result.insert(.bots)
        }
        self = result
    }
    
    var apiFlags: Int32 {
        var result: ChatListFilterPeerApiCategories = []
        if self.contains(.contacts) {
            result.insert(.contacts)
        }
        if self.contains(.nonContacts) {
            result.insert(.nonContacts)
        }
        if self.contains(.groups) {
            result.insert(.groups)
        }
        if self.contains(.channels) {
            result.insert(.channels)
        }
        if self.contains(.bots) {
            result.insert(.bots)
        }
        return result.rawValue
    }
}

public struct ChatListFilterIncludePeers: Equatable, Hashable {
    public private(set) var peers: [PeerId]
    public private(set) var pinnedPeers: [PeerId]
    
    public init() {
        self.peers = []
        self.pinnedPeers = []
    }
    
    init(peers: [PeerId], pinnedPeers: [PeerId]) {
        self.peers = peers
        self.pinnedPeers = pinnedPeers
    }
    
    public mutating func reorderPinnedPeers(_ pinnedPeers: [PeerId]) {
        if Set(self.pinnedPeers) == Set(pinnedPeers) {
            self.pinnedPeers = pinnedPeers
        }
    }
    
    public mutating func addPinnedPeer(_ peerId: PeerId) -> Bool {
        if self.pinnedPeers.contains(peerId) {
            return false
        }
        if self.peers.contains(peerId) || isLocalOnlyChatListFilterPeer(peerId) {
            // A local-only peer is deliberately not added to `peers`: it is already in the folder
            // implicitly, the server can never be told about it, and making it an explicit member
            // would both surface it in the folder editor and consume a chats-per-folder slot.
            self.pinnedPeers.insert(peerId, at: 0)
            return true
        } else {
            self.peers.insert(peerId, at: 0)
            self.pinnedPeers.insert(peerId, at: 0)
            return true
        }
    }
    
    public mutating func removePinnedPeer(_ peerId: PeerId) {
        if self.pinnedPeers.contains(peerId) {
            self.pinnedPeers.removeAll(where: { $0 == peerId })
        }
    }
    
    public mutating func addPeer(_ peerId: PeerId) -> Bool {
        if self.pinnedPeers.contains(peerId) {
            return false
        }
        if self.peers.contains(peerId) {
            return false
        }
        
        self.peers.insert(peerId, at: 0)
        return true
    }
    
    public mutating func removePeer(_ peerId: PeerId) -> Bool {
        var found = false
        if let index = self.pinnedPeers.firstIndex(of: peerId) {
            self.pinnedPeers.remove(at: index)
            found = true
        }
        if let index = self.peers.firstIndex(of: peerId) {
            self.peers.remove(at: index)
            found = true
        }
        return found
    }
    
    public mutating func setPeers(_ peers: [PeerId]) {
        self.peers = peers
        // Local-only peers are pinned without being members, and the chat pickers that produce
        // `peers` cannot represent them, so they must survive a membership edit.
        self.pinnedPeers = self.pinnedPeers.filter { peers.contains($0) || isLocalOnlyChatListFilterPeer($0) }
    }
}

extension ChatListFilterIncludePeers {
    init(rawPeers: [PeerId], rawPinnedPeers: [PeerId]) {
        self.peers = rawPinnedPeers + rawPeers.filter { !rawPinnedPeers.contains($0) }
        self.pinnedPeers = rawPinnedPeers
    }
}

// Secret chats have no Api.InputPeer representation, so apiInputPeer(_:) drops them from every
// filter we upload and the server can never send one back. A secret chat that a filter references
// locally (currently only by being pinned inside the folder) therefore has to be re-grafted onto
// every server-sourced copy of that filter, or it is silently lost the next time the folder syncs.
// This mirrors what synchronizePinnedChats does for the root chat list's pinned order.
func isLocalOnlyChatListFilterPeer(_ peerId: PeerId) -> Bool {
    return peerId.namespace == Namespaces.Peer.SecretChat
}

private func mergingLocalOnlyPeerIds(remote: [PeerId], local: [PeerId]) -> [PeerId] {
    let localOnly = local.enumerated().filter { isLocalOnlyChatListFilterPeer($0.element) }
    if localOnly.isEmpty {
        return remote.filter { !isLocalOnlyChatListFilterPeer($0) }
    }
    var result = remote.filter { !isLocalOnlyChatListFilterPeer($0) }
    for (index, peerId) in localOnly {
        result.insert(peerId, at: min(index, result.count))
    }
    return result
}

extension ChatListFilter {
    /// Returns `self` (a filter as the server knows it) with the local-only peers of `localFilter`
    /// restored at their previous positions. Returns `self` unchanged when there are none.
    func withLocalOnlyPeers(from localFilter: ChatListFilter?) -> ChatListFilter {
        guard case let .filter(id, title, emoticon, data) = self else {
            return self
        }
        guard let localFilter, case let .filter(_, _, _, localData) = localFilter else {
            return self
        }
        var updatedData = data
        updatedData.includePeers = ChatListFilterIncludePeers(
            peers: mergingLocalOnlyPeerIds(remote: data.includePeers.peers, local: localData.includePeers.peers),
            pinnedPeers: mergingLocalOnlyPeerIds(remote: data.includePeers.pinnedPeers, local: localData.includePeers.pinnedPeers)
        )
        updatedData.excludePeers = mergingLocalOnlyPeerIds(remote: data.excludePeers, local: localData.excludePeers)
        if updatedData == data {
            return self
        }
        return .filter(id: id, title: title, emoticon: emoticon, data: updatedData)
    }
}

public struct ChatListFilterData: Equatable, Hashable {
    public var isShared: Bool
    public var hasSharedLinks: Bool
    public var categories: ChatListFilterPeerCategories
    public var excludeMuted: Bool
    public var excludeRead: Bool
    public var excludeArchived: Bool
    public var includePeers: ChatListFilterIncludePeers
    public var excludePeers: [PeerId]
    public var color: PeerNameColor?
    
    public init(
        isShared: Bool,
        hasSharedLinks: Bool,
        categories: ChatListFilterPeerCategories,
        excludeMuted: Bool,
        excludeRead: Bool,
        excludeArchived: Bool,
        includePeers: ChatListFilterIncludePeers,
        excludePeers: [PeerId],
        color: PeerNameColor?
    ) {
        self.isShared = isShared
        self.hasSharedLinks = hasSharedLinks
        self.categories = categories
        self.excludeMuted = excludeMuted
        self.excludeRead = excludeRead
        self.excludeArchived = excludeArchived
        self.includePeers = includePeers
        self.excludePeers = excludePeers
        self.color = color
    }
    
    public mutating func addIncludePeer(peerId: PeerId) -> Bool {
        if self.includePeers.peers.contains(peerId) || self.includePeers.pinnedPeers.contains(peerId) {
            return false
        }
        if self.includePeers.addPeer(peerId) {
            self.excludePeers.removeAll(where: { $0 == peerId })
            return true
        } else {
            return false
        }
    }
    
    public mutating func addExcludePeer(peerId: PeerId) -> Bool {
        if self.excludePeers.contains(peerId) {
            return false
        }
 
        let _ = self.includePeers.removePeer(peerId)
        self.excludePeers.append(peerId)
        
        return true
    }
}

// Local records must be losslessly editable. Native entity decoding
// deliberately tolerates future discriminators and missing payloads, and
// some recognized sticker packs cannot be encoded again. Check the wire
// spelling before constructing a MessageTextEntity or a packed PeerId.
private typealias FolderFields = PostboxDecoder.PreservedFields<StringCodingKey>

// JSONDecoder reports a duplicate property only once, including when
// the second spelling uses a Unicode escape. Count the fields seen by
// the strict reader once per object. After Foundation validates JSON,
// each colon outside a string must correspond to one decoded field.
private final class PersonalFolderKeys {
    static let key = CodingUserInfoKey(rawValue: "personalFolderKeys")!
    private var count = 0

    static func checked(in fields: KeyedDecodingContainer<StringCodingKey>, from decoder: Decoder) throws -> Set<String> {
        let keys = try FolderFields.checkedKeys(in: fields, from: decoder)
        if let counter = decoder.userInfo[Self.key] as? PersonalFolderKeys {
            counter.count += keys.count
        }
        return keys
    }

    func matches(_ utf8: Data) -> Bool {
        var quoted = false
        var escaped = false
        var remaining = self.count
        for byte in utf8 {
            if byte == 0 { return false }
            if escaped {
                escaped = false
            } else if byte == 0x5c && quoted {
                escaped = true
            } else if byte == 0x22 {
                quoted.toggle()
            } else if byte == 0x3a && !quoted {
                remaining -= 1
            }
        }
        return remaining == 0
    }
}

private struct PersonalFolderTitleMetadata: Decodable {
    private struct StickerPack: Decodable {
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: StringCodingKey.self)
            let actual = try PersonalFolderKeys.checked(in: fields, from: decoder)
            let keys: Set<String>
            switch try fields.decode(Int32.self, forKey: "r") {
            case 0:
                keys = ["r", "i", "h"]
            case 1:
                keys = ["r", "n"]
            case 2, 4, 5:
                keys = ["r"]
            case 3:
                keys = ["r", "e"]
                _ = try fields.decodeIfPresent(String.self, forKey: "e")
            default:
                throw CocoaError(.fileReadUnknown)
            }
            guard actual.isSubset(of: keys) else { throw CocoaError(.fileReadUnknown) }
        }
    }

    private struct Entity: Decodable {
        let start: Int32
        let end: Int32

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: StringCodingKey.self)
            let actual = try PersonalFolderKeys.checked(in: fields, from: decoder)
            var keys: Set<String> = ["start", "end", "_rawValue"]
            switch try fields.decode(Int32.self, forKey: "_rawValue") {
            case 1...8, 12, 13, 15...17, 20:
                break
            case 9:
                keys.insert("language")
                _ = try fields.decodeIfPresent(String.self, forKey: "language")
            case 10:
                keys.insert("url")
                _ = try fields.decode(String.self, forKey: "url")
            case 11:
                keys.insert("peerId")
                guard PersonalFolderTitleMetadata.representable(try fields.decode(Int64.self, forKey: "peerId")) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            case 14:
                keys.insert("cl")
            case 18:
                keys.formUnion(["f", "s"])
                _ = try fields.decodeIfPresent(StickerPack.self, forKey: "s")
            case 19:
                keys.formUnion(["date", "format"])
                if let format = try fields.decodeIfPresent(Int32.self, forKey: "format"),
                   MessageTextEntityType.DateTimeFormat(rawValue: format).rawValue != format {
                    throw CocoaError(.fileReadUnknown)
                }
            case Int32.max:
                keys.insert("type")
                _ = try fields.decode(Int32.self, forKey: "type")
            default:
                throw CocoaError(.fileReadUnknown)
            }
            guard actual.isSubset(of: keys) else { throw CocoaError(.fileReadUnknown) }
            self.start = try fields.decode(Int32.self, forKey: "start")
            self.end = try fields.decode(Int32.self, forKey: "end")
        }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: StringCodingKey.self)
        guard try PersonalFolderKeys.checked(in: fields, from: decoder).isSubset(of: ["text", "entities", "enableAnimations"]) else {
            throw CocoaError(.fileReadUnknown)
        }
        let length = try fields.decode(String.self, forKey: "text").utf16.count
        let entities = try fields.decode([Entity].self, forKey: "entities")
        guard entities.allSatisfy({ $0.start >= 0 && $0.end > $0.start && $0.end <= length }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    static func representable(_ id: Int64) -> Bool {
        // PeerId uses 56 id bits plus three namespace bits. Namespace
        // seven with a zero id has a different legacy sentinel encoding.
        return (id >> 59 == 0 && id != (7 << 32)) || id == 0x7fffffff00000000
    }
}

// A positive id inside the local array is invalid too. Reject it before
// dispatching to the more permissive native folder decoder.
private struct PersonalFolderRecord: Decodable {
    let value: ChatListFilter

    init(from decoder: Decoder) throws {
        self.value = try ChatListFilter(from: decoder, localOnly: true)
    }
}

public struct ChatFolderTitle: Codable, Equatable {
    public let text: String
    public let entities: [MessageTextEntity]
    public var enableAnimations: Bool
    
    public init(text: String, entities: [MessageTextEntity], enableAnimations: Bool) {
        self.text = text
        self.entities = entities
        self.enableAnimations = enableAnimations
    }
    
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: StringCodingKey.self)
        
        self.text = try container.decode(String.self, forKey: "text")
        self.entities = try container.decode([MessageTextEntity].self, forKey: "entities")
        self.enableAnimations = try container.decodeIfPresent(Bool.self, forKey: "enableAnimations") ?? true
    }
    
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)
        
        try container.encode(self.text, forKey: "text")
        try container.encode(self.entities, forKey: "entities")
        try container.encode(self.enableAnimations, forKey: "enableAnimations")
    }
}

public enum ChatListFilter: Codable, Equatable {
    case allChats
    case filter(id: Int32, title: ChatFolderTitle, emoticon: String?, data: ChatListFilterData)

    public var isPersonalFolder: Bool {
        return self.id < -1
    }
    
    public var id: Int32 {
        switch self {
            case .allChats:
                return 0
            case let .filter(id, _, _, _):
                return id
        }
    }
    
    public init(from decoder: Decoder) throws {
        try self.init(from: decoder, localOnly: false)
    }

    fileprivate init(from decoder: Decoder, localOnly: Bool) throws {
        let container = try decoder.container(keyedBy: StringCodingKey.self)
        if localOnly {
            guard try PersonalFolderKeys.checked(in: container, from: decoder).isSubset(of: [
                "t", "id", "title", "titleWithEntities", "emoticon", "isShared", "hasSharedLinks", "categories",
                "excludeMuted", "excludeRead", "excludeArchived", "includePeers", "pinnedPeers", "excludePeers", "color"
            ]) else { throw CocoaError(.fileReadUnknown) }
        }
        let type = try container.decodeIfPresent(Int32.self, forKey: "t") ?? 1
        if type == 0 && !localOnly {
            self = .allChats
        } else {
            let id = try container.decode(Int32.self, forKey: "id")
            if localOnly || id < 0 {
                guard type == 1, id < -1,
                      !container.contains("title") || !container.contains("titleWithEntities") else {
                    throw CocoaError(.fileReadUnknown)
                }
                _ = try container.decodeIfPresent(PersonalFolderTitleMetadata.self, forKey: "titleWithEntities")
            }

            let title: ChatFolderTitle
            if let titleWithEntities = try container.decodeIfPresent(ChatFolderTitle.self, forKey: "titleWithEntities") {
                title = titleWithEntities
            } else {
                title = ChatFolderTitle(text: try container.decode(String.self, forKey: "title"), entities: [], enableAnimations: true)
            }
            
            let emoticon = try container.decodeIfPresent(String.self, forKey: "emoticon")
            
            func peers(_ key: StringCodingKey) throws -> [PeerId] {
                let values = try container.decode([Int64].self, forKey: key)
                if id < 0 && !values.allSatisfy(PersonalFolderTitleMetadata.representable) {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Invalid local folder peer")
                }
                return values.map(PeerId.init)
            }

            func flag(_ key: StringCodingKey) throws -> Bool {
                let value = try container.decode(Int32.self, forKey: key)
                guard id >= 0 || value == 0 || value == 1 else {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Unsupported local folder flag")
                }
                return value != 0
            }

            let data = ChatListFilterData(
                isShared: try container.decodeIfPresent(Bool.self, forKey: "isShared") ?? false,
                hasSharedLinks: try container.decodeIfPresent(Bool.self, forKey: "hasSharedLinks") ?? false,
                categories: ChatListFilterPeerCategories(rawValue: try container.decode(Int32.self, forKey: "categories")),
                excludeMuted: try flag("excludeMuted"),
                excludeRead: try flag("excludeRead"),
                excludeArchived: try flag("excludeArchived"),
                includePeers: ChatListFilterIncludePeers(
                    peers: try peers("includePeers"),
                    pinnedPeers: try peers("pinnedPeers")
                ),
                excludePeers: try peers("excludePeers"),
                color: (try container.decodeIfPresent(Int32.self, forKey: "color")).flatMap(PeerNameColor.init(rawValue:))
            )
            self = .filter(id: id, title: title, emoticon: emoticon, data: data)
        }
    }
    
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)

        switch self {
            case .allChats:
                let type: Int32 = 0
                try container.encode(type, forKey: "t")
            case let .filter(id, title, emoticon, data):
                let type: Int32 = 1
                try container.encode(type, forKey: "t")
               
                try container.encode(id, forKey: "id")
                try container.encode(title, forKey: "titleWithEntities")
                try container.encodeIfPresent(emoticon, forKey: "emoticon")
            
                try container.encode(data.isShared, forKey: "isShared")
                try container.encode(data.hasSharedLinks, forKey: "hasSharedLinks")
                try container.encode(data.categories.rawValue, forKey: "categories")
                try container.encode((data.excludeMuted ? 1 : 0) as Int32, forKey: "excludeMuted")
                try container.encode((data.excludeRead ? 1 : 0) as Int32, forKey: "excludeRead")
                try container.encode((data.excludeArchived ? 1 : 0) as Int32, forKey: "excludeArchived")
                try container.encode(data.includePeers.peers.map { $0.toInt64() }, forKey: "includePeers")
                try container.encode(data.includePeers.pinnedPeers.map { $0.toInt64() }, forKey: "pinnedPeers")
                try container.encode(data.excludePeers.map { $0.toInt64() }, forKey: "excludePeers")
                try container.encodeIfPresent(data.color?.rawValue, forKey: "color")
        }
    }
}

// Both tab bars and their swipe containers lock a positional suffix.
// Keep the unread tuple attached to the folder when moving that suffix.
public func personalFolderTabs(_ items: [(ChatListFilter, Int, Bool)], cloudLimit: Int32?) -> ([(ChatListFilter, Int, Bool)], Int32?) {
    guard let cloudLimit, items.contains(where: { $0.0.isPersonalFolder }) else {
        return (items, cloudLimit)
    }
    var visible: [(ChatListFilter, Int, Bool)] = []
    var locked: [(ChatListFilter, Int, Bool)] = []
    var cloudCount = 0
    var localCount = 0
    visible.reserveCapacity(items.count)
    for item in items {
        if item.0.isPersonalFolder {
            localCount += 1
        } else if item.0.id != 0 {
            cloudCount += 1
            if cloudCount > cloudLimit {
                locked.append(item)
                continue
            }
        }
        visible.append(item)
    }
    visible.append(contentsOf: locked)
    return (visible, locked.isEmpty ? nil : Int32(clamping: Int(cloudLimit) + localCount))
}

extension ChatListFilter {
    init(apiFilter: Api.DialogFilter) {
        switch apiFilter {
        case .dialogFilterDefault:
            self = .allChats
        case let .dialogFilter(dialogFilterData):
            let (flags, id, title, emoticon, color, pinnedPeers, includePeers, excludePeers) = (dialogFilterData.flags, dialogFilterData.id, dialogFilterData.title, dialogFilterData.emoticon, dialogFilterData.color, dialogFilterData.pinnedPeers, dialogFilterData.includePeers, dialogFilterData.excludePeers)
            let titleText: String
            let titleEntities: [MessageTextEntity]
            switch title {
            case let .textWithEntities(textWithEntitiesData):
                let (text, entities) = (textWithEntitiesData.text, textWithEntitiesData.entities)
                titleText = text
                titleEntities = messageTextEntitiesFromApiEntities(entities)
            }
            let disableTitleAnimations = (flags & (1 << 28)) != 0
            self = .filter(
                id: id,
                title: ChatFolderTitle(text: titleText, entities: titleEntities, enableAnimations: !disableTitleAnimations),
                emoticon: emoticon,
                data: ChatListFilterData(
                    isShared: false,
                    hasSharedLinks: false,
                    categories: ChatListFilterPeerCategories(apiFlags: flags),
                    excludeMuted: (flags & (1 << 11)) != 0,
                    excludeRead: (flags & (1 << 12)) != 0,
                    excludeArchived: (flags & (1 << 13)) != 0,
                    includePeers: ChatListFilterIncludePeers(rawPeers: includePeers.compactMap { peer -> PeerId? in
                        switch peer {
                        case let .inputPeerUser(inputPeerUserData):
                            let userId = inputPeerUserData.userId
                            return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                        case let .inputPeerChat(inputPeerChatData):
                            let chatId = inputPeerChatData.chatId
                            return PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                        case let .inputPeerChannel(inputPeerChannelData):
                            let channelId = inputPeerChannelData.channelId
                            return PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                        default:
                            return nil
                        }
                    }, rawPinnedPeers: pinnedPeers.compactMap { peer -> PeerId? in
                        switch peer {
                        case let .inputPeerUser(inputPeerUserData):
                            let userId = inputPeerUserData.userId
                            return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                        case let .inputPeerChat(inputPeerChatData):
                            let chatId = inputPeerChatData.chatId
                            return PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                        case let .inputPeerChannel(inputPeerChannelData):
                            let channelId = inputPeerChannelData.channelId
                            return PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                        default:
                            return nil
                        }
                    }),
                    excludePeers: excludePeers.compactMap { peer -> PeerId? in
                        switch peer {
                        case let .inputPeerUser(inputPeerUserData):
                            let userId = inputPeerUserData.userId
                            return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                        case let .inputPeerChat(inputPeerChatData):
                            let chatId = inputPeerChatData.chatId
                            return PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                        case let .inputPeerChannel(inputPeerChannelData):
                            let channelId = inputPeerChannelData.channelId
                            return PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                        default:
                            return nil
                        }
                    },
                    color: color.flatMap(PeerNameColor.init(rawValue:))
                )
            )
        case let .dialogFilterChatlist(dialogFilterChatlistData):
            let (flags, id, title, emoticon, color, pinnedPeers, includePeers) = (dialogFilterChatlistData.flags, dialogFilterChatlistData.id, dialogFilterChatlistData.title, dialogFilterChatlistData.emoticon, dialogFilterChatlistData.color, dialogFilterChatlistData.pinnedPeers, dialogFilterChatlistData.includePeers)
            let titleText: String
            let titleEntities: [MessageTextEntity]
            switch title {
            case let .textWithEntities(textWithEntitiesData):
                let (text, entities) = (textWithEntitiesData.text, textWithEntitiesData.entities)
                titleText = text
                titleEntities = messageTextEntitiesFromApiEntities(entities)
            }
            let disableTitleAnimations = (flags & (1 << 28)) != 0

            self = .filter(
                id: id,
                title: ChatFolderTitle(text: titleText, entities: titleEntities, enableAnimations: !disableTitleAnimations),
                emoticon: emoticon,
                data: ChatListFilterData(
                    isShared: true,
                    hasSharedLinks: (flags & (1 << 26)) != 0,
                    categories: [],
                    excludeMuted: false,
                    excludeRead: false,
                    excludeArchived: false,
                    includePeers: ChatListFilterIncludePeers(rawPeers: includePeers.compactMap { peer -> PeerId? in
                        switch peer {
                        case let .inputPeerUser(inputPeerUserData):
                            let userId = inputPeerUserData.userId
                            return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                        case let .inputPeerChat(inputPeerChatData):
                            let chatId = inputPeerChatData.chatId
                            return PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                        case let .inputPeerChannel(inputPeerChannelData):
                            let channelId = inputPeerChannelData.channelId
                            return PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                        default:
                            return nil
                        }
                    }, rawPinnedPeers: pinnedPeers.compactMap { peer -> PeerId? in
                        switch peer {
                        case let .inputPeerUser(inputPeerUserData):
                            let userId = inputPeerUserData.userId
                            return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                        case let .inputPeerChat(inputPeerChatData):
                            let chatId = inputPeerChatData.chatId
                            return PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                        case let .inputPeerChannel(inputPeerChannelData):
                            let channelId = inputPeerChannelData.channelId
                            return PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                        default:
                            return nil
                        }
                    }),
                    excludePeers: [],
                    color: color.flatMap(PeerNameColor.init(rawValue:))
                )
            )
        }
    }

    private func apiInputPeerForIncludedFilterPeer(peerId: PeerId, transaction: Transaction) -> Api.InputPeer? {
        guard let peer = transaction.getPeer(peerId) else {
            return nil
        }
        if let community = peer as? TelegramCommunity, community.collapsedInDialogs != true {
            return nil
        }
        return apiInputPeer(peer)
    }

    func apiFilter(transaction: Transaction) -> Api.DialogFilter? {
        switch self {
        case .allChats:
            return nil
        case let .filter(id, title, emoticon, data):
            if data.isShared {
                var flags: Int32 = 0
                if emoticon != nil {
                    flags |= 1 << 25
                }
                if data.color != nil {
                    flags |= 1 << 27
                }
                if !title.enableAnimations {
                    flags |= 1 << 28
                }
                return .dialogFilterChatlist(.init(flags: flags, id: id, title: .textWithEntities(.init(text: title.text, entities: apiEntitiesFromMessageTextEntities(title.entities, associatedPeers: SimpleDictionary()))), emoticon: emoticon, color: data.color?.rawValue, pinnedPeers: data.includePeers.pinnedPeers.compactMap { peerId -> Api.InputPeer? in
                    return self.apiInputPeerForIncludedFilterPeer(peerId: peerId, transaction: transaction)
                }, includePeers: data.includePeers.peers.compactMap { peerId -> Api.InputPeer? in
                    if data.includePeers.pinnedPeers.contains(peerId) {
                        return nil
                    }
                    return self.apiInputPeerForIncludedFilterPeer(peerId: peerId, transaction: transaction)
                }))
            } else {
                var flags: Int32 = 0
                if data.excludeMuted {
                    flags |= 1 << 11
                }
                if data.excludeRead {
                    flags |= 1 << 12
                }
                if data.excludeArchived {
                    flags |= 1 << 13
                }
                flags |= data.categories.apiFlags
                if emoticon != nil {
                    flags |= 1 << 25
                }
                if data.color != nil {
                    flags |= 1 << 27
                }
                if !title.enableAnimations {
                    flags |= 1 << 28
                }
                return .dialogFilter(.init(flags: flags, id: id, title: .textWithEntities(.init(text: title.text, entities: apiEntitiesFromMessageTextEntities(title.entities, associatedPeers: SimpleDictionary()))), emoticon: emoticon, color: data.color?.rawValue, pinnedPeers: data.includePeers.pinnedPeers.compactMap { peerId -> Api.InputPeer? in
                    return self.apiInputPeerForIncludedFilterPeer(peerId: peerId, transaction: transaction)
                }, includePeers: data.includePeers.peers.compactMap { peerId -> Api.InputPeer? in
                    if data.includePeers.pinnedPeers.contains(peerId) {
                        return nil
                    }
                    return self.apiInputPeerForIncludedFilterPeer(peerId: peerId, transaction: transaction)
                }, excludePeers: data.excludePeers.compactMap { peerId -> Api.InputPeer? in
                    return transaction.getPeer(peerId).flatMap(apiInputPeer)
                }))
            }
        }
    }
}

public enum RequestUpdateChatListFilterError {
    case generic
}

/// `retryingTransientErrors`: the folders' sync asks a transient error again with the account's backoff, so only a
/// definite answer fails it (M6's O-6); an interactive call fails on any error, as before.
func _internal_requestUpdateChatListFilter(postbox: Postbox, network: Network, id: Int32, filter: ChatListFilter?, retryingTransientErrors: Bool = false, once: SyncCoreOutboxAttempt? = nil) -> Signal<Never, RequestUpdateChatListFilterError> {
    guard id >= 0, (filter?.id ?? id) >= 0 else { return .fail(.generic) }
    return postbox.transaction { transaction -> Api.DialogFilter? in
        return filter?.apiFilter(transaction: transaction)
    }
    |> castError(RequestUpdateChatListFilterError.self)
    |> mapToSignal { inputFilter -> Signal<Never, RequestUpdateChatListFilterError> in
        var flags: Int32 = 0
        if inputFilter != nil {
            flags |= 1 << 0
        }
        var request = network.request(Api.functions.messages.updateDialogFilter(flags: flags, id: id, filter: inputFilter))
        if retryingTransientErrors {
            request = requestRetryingTransientErrors(request, once: once, logTag: "SynchronizeChatListFilters", describe: {
                return "messages.updateDialogFilter \(id)"
            })
        }
        return request
        |> mapError { _ -> RequestUpdateChatListFilterError in
            return .generic
        }
        |> mapToSignal { _ -> Signal<Never, RequestUpdateChatListFilterError> in
            return .complete()
        }
    }
}

public enum RequestUpdateChatListFilterOrderError {
    case generic
}

func _internal_requestUpdateChatListFilterOrder(account: Account, ids: [Int32]) -> Signal<Never, RequestUpdateChatListFilterOrderError> {
    guard ids.allSatisfy({ $0 >= 0 }) else { return .fail(.generic) }
    return account.network.request(Api.functions.messages.updateDialogFiltersOrder(order: ids))
    |> mapError { _ -> RequestUpdateChatListFilterOrderError in
        return .generic
    }
    |> mapToSignal { _ -> Signal<Never, RequestUpdateChatListFilterOrderError> in
        return .complete()
    }
}

private enum RequestChatListFiltersError {
    case generic
}

private func requestChatListFilters(accountPeerId: PeerId, postbox: Postbox, network: Network, once: SyncCoreOutboxAttempt? = nil) -> Signal<([ChatListFilter], Bool), RequestChatListFiltersError> {
    // The folders' sync's own fetch: a transient error is asked again with the backoff, a definite answer ends the sync,
    // logged (M6's O-6).
    return requestRetryingTransientErrors(network.request(Api.functions.messages.getDialogFilters()), once: once, logTag: "SynchronizeChatListFilters", describe: { "messages.getDialogFilters" })
    |> mapError { _ -> RequestChatListFiltersError in
        return .generic
    }
    |> mapToSignal { result -> Signal<([ChatListFilter], Bool), RequestChatListFiltersError> in
        return postbox.transaction { transaction -> ([ChatListFilter], [Api.InputPeer], [Api.InputPeer], Bool) in
            switch result {
            case let .dialogFilters(dialogFiltersData):
                let (flags, apiFilters) = (dialogFiltersData.flags, dialogFiltersData.filters)
                let tagsEnabled = (flags & (1 << 0)) != 0
                
                var filters: [ChatListFilter] = []
                var missingPeers: [Api.InputPeer] = []
                var missingChats: [Api.InputPeer] = []
                var missingPeerIds = Set<PeerId>()
                var missingChatIds = Set<PeerId>()
                for apiFilter in apiFilters {
                    let filter = ChatListFilter(apiFilter: apiFilter)
                    filters.append(filter)
                    switch apiFilter {
                    case .dialogFilterDefault:
                        break
                    case let .dialogFilter(dialogFilterData):
                        let (pinnedPeers, includePeers, excludePeers) = (dialogFilterData.pinnedPeers, dialogFilterData.includePeers, dialogFilterData.excludePeers)
                        for peer in pinnedPeers + includePeers + excludePeers {
                            var peerId: PeerId?
                            switch peer {
                            case let .inputPeerUser(inputPeerUserData):
                                let userId = inputPeerUserData.userId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                            case let .inputPeerChat(inputPeerChatData):
                                let chatId = inputPeerChatData.chatId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                            case let .inputPeerChannel(inputPeerChannelData):
                                let channelId = inputPeerChannelData.channelId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                            default:
                                break
                            }
                            if let peerId = peerId {
                                if transaction.getPeer(peerId) == nil && !missingPeerIds.contains(peerId) {
                                    missingPeerIds.insert(peerId)
                                    missingPeers.append(peer)
                                }
                            }
                        }

                        for peer in pinnedPeers {
                            var peerId: PeerId?
                            switch peer {
                            case let .inputPeerUser(inputPeerUserData):
                                let userId = inputPeerUserData.userId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                            case let .inputPeerChat(inputPeerChatData):
                                let chatId = inputPeerChatData.chatId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                            case let .inputPeerChannel(inputPeerChannelData):
                                let channelId = inputPeerChannelData.channelId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                            default:
                                break
                            }
                            if let peerId = peerId, !missingChatIds.contains(peerId) {
                                if transaction.getPeerChatListIndex(peerId) == nil {
                                    missingChatIds.insert(peerId)
                                    missingChats.append(peer)
                                }
                            }
                        }
                    case let .dialogFilterChatlist(dialogFilterChatlistData):
                        let (pinnedPeers, includePeers) = (dialogFilterChatlistData.pinnedPeers, dialogFilterChatlistData.includePeers)
                        for peer in pinnedPeers + includePeers {
                            var peerId: PeerId?
                            switch peer {
                            case let .inputPeerUser(inputPeerUserData):
                                let userId = inputPeerUserData.userId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                            case let .inputPeerChat(inputPeerChatData):
                                let chatId = inputPeerChatData.chatId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                            case let .inputPeerChannel(inputPeerChannelData):
                                let channelId = inputPeerChannelData.channelId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                            default:
                                break
                            }
                            if let peerId = peerId {
                                if transaction.getPeer(peerId) == nil && !missingPeerIds.contains(peerId) {
                                    missingPeerIds.insert(peerId)
                                    missingPeers.append(peer)
                                }
                            }
                        }

                        for peer in pinnedPeers {
                            var peerId: PeerId?
                            switch peer {
                            case let .inputPeerUser(inputPeerUserData):
                                let userId = inputPeerUserData.userId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(userId))
                            case let .inputPeerChat(inputPeerChatData):
                                let chatId = inputPeerChatData.chatId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(chatId))
                            case let .inputPeerChannel(inputPeerChannelData):
                                let channelId = inputPeerChannelData.channelId
                                peerId = PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(channelId))
                            default:
                                break
                            }
                            if let peerId = peerId, !missingChatIds.contains(peerId) {
                                if transaction.getPeerChatListIndex(peerId) == nil {
                                    missingChatIds.insert(peerId)
                                    missingChats.append(peer)
                                }
                            }
                        }
                    }
                }
                return (filters, missingPeers, missingChats, tagsEnabled)
            }
        }
        |> castError(RequestChatListFiltersError.self)
        |> mapToSignal { filtersAndMissingPeers -> Signal<([ChatListFilter], Bool), RequestChatListFiltersError> in
            let (filters, missingPeers, missingChats, tagsEnabled) = filtersAndMissingPeers
            
            var missingUsers: [Api.InputUser] = []
            var missingChannels: [Api.InputChannel] = []
            var missingGroups: [Int64] = []
            for peer in missingPeers {
                switch peer {
                case let .inputPeerUser(inputPeerUserData):
                    let (userId, accessHash) = (inputPeerUserData.userId, inputPeerUserData.accessHash)
                    missingUsers.append(.inputUser(.init(userId: userId, accessHash: accessHash)))
                case .inputPeerSelf:
                    missingUsers.append(.inputUserSelf)
                case let .inputPeerChannel(inputPeerChannelData):
                    let (channelId, accessHash) = (inputPeerChannelData.channelId, inputPeerChannelData.accessHash)
                    missingChannels.append(.inputChannel(.init(channelId: channelId, accessHash: accessHash)))
                case let .inputPeerChat(inputPeerChatData):
                    let id = inputPeerChatData.chatId
                    missingGroups.append(id)
                case .inputPeerEmpty:
                    break
                case .inputPeerUserFromMessage:
                    break
                case .inputPeerChannelFromMessage:
                    break
                }
            }
            
            let resolveMissingUsers: Signal<Never, NoError>
            if !missingUsers.isEmpty {
                resolveMissingUsers = network.request(Api.functions.users.getUsers(id: missingUsers))
                |> `catch` { _ -> Signal<[Api.User], NoError> in
                    return .single([])
                }
                |> mapToSignal { users -> Signal<Never, NoError> in
                    return postbox.transaction { transaction -> Void in
                        updatePeers(transaction: transaction, accountPeerId: accountPeerId, peers: AccumulatedPeers(users: users))
                    }
                    |> ignoreValues
                }
            } else {
                resolveMissingUsers = .complete()
            }
            
            let resolveMissingChannels: Signal<Never, NoError>
            if !missingChannels.isEmpty {
                resolveMissingChannels = network.request(Api.functions.channels.getChannels(id: missingChannels))
                |> map(Optional.init)
                |> `catch` { _ -> Signal<Api.messages.Chats?, NoError> in
                    return .single(nil)
                }
                |> mapToSignal { result -> Signal<Never, NoError> in
                    return postbox.transaction { transaction -> Void in
                        if let result = result {
                            let parsedPeers: AccumulatedPeers
                            switch result {
                            case let .chats(chatsData):
                                let chats = chatsData.chats
                                parsedPeers = AccumulatedPeers(transaction: transaction, chats: chats, users: [])
                            case let .chatsSlice(chatsSliceData):
                                let chats = chatsSliceData.chats
                                parsedPeers = AccumulatedPeers(transaction: transaction, chats: chats, users: [])
                            }
                            updatePeers(transaction: transaction, accountPeerId: accountPeerId, peers: parsedPeers)
                        }
                    }
                    |> ignoreValues
                }
            } else {
                resolveMissingChannels = .complete()
            }
            
            let resolveMissingGroups: Signal<Never, NoError>
            if !missingGroups.isEmpty {
                resolveMissingGroups = network.request(Api.functions.messages.getChats(id: missingGroups))
                |> map(Optional.init)
                |> `catch` { _ -> Signal<Api.messages.Chats?, NoError> in
                    return .single(nil)
                }
                |> mapToSignal { result -> Signal<Never, NoError> in
                    return postbox.transaction { transaction -> Void in
                        if let result = result {
                            let parsedPeers: AccumulatedPeers
                            switch result {
                            case let .chats(chatsData):
                                let chats = chatsData.chats
                                parsedPeers = AccumulatedPeers(transaction: transaction, chats: chats, users: [])
                            case let .chatsSlice(chatsSliceData):
                                let chats = chatsSliceData.chats
                                parsedPeers = AccumulatedPeers(transaction: transaction, chats: chats, users: [])
                            }
                            updatePeers(transaction: transaction, accountPeerId: accountPeerId, peers: parsedPeers)
                        }
                    }
                    |> ignoreValues
                }
            } else {
                resolveMissingGroups = .complete()
            }
            
            let loadMissingChats: Signal<Never, NoError>
            if !missingChats.isEmpty {
                loadMissingChats = loadAndStorePeerChatInfos(accountPeerId: accountPeerId, postbox: postbox, network: network, peers: missingChats)
            } else {
                loadMissingChats = .complete()
            }
            
            return (
                resolveMissingUsers
            )
            |> then(
                resolveMissingChannels
            )
            |> then(
                resolveMissingGroups
            )
            |> then(
                loadMissingChats
            )
            |> castError(RequestChatListFiltersError.self)
            |> mapToSignal { _ -> Signal<([ChatListFilter], Bool), RequestChatListFiltersError> in
            }
            |> then(
                Signal<([ChatListFilter], Bool), RequestChatListFiltersError>.single((filters, tagsEnabled))
            )
        }
    }
}

private func loadAndStorePeerChatInfos(accountPeerId: PeerId, postbox: Postbox, network: Network, peers: [Api.InputPeer]) -> Signal<Never, NoError> {
    // The counter changes noted before the request goes out: a key changed since takes nothing from the answer.
    let counterMark = Atomic<Int64?>(value: nil)
    return postbox.transaction { transaction -> [Api.InputDialogPeer] in
        let _ = counterMark.swap(transaction.messageCounterChangeMark())
        return peers.map { peer -> Api.InputDialogPeer in
            if case let .inputPeerChannel(inputPeerChannelData) = peer {
                let peerId = peerIdFromApiCommunityId(inputPeerChannelData.channelId)
                if let peer = transaction.getPeer(peerId) as? TelegramCommunity, let inputChannel = apiInputChannel(peer) {
                    return .inputDialogPeerCommunity(.init(community: inputChannel))
                }
            }
            return .inputDialogPeer(.init(peer: peer))
        }
    }
    |> mapToSignal { inputDialogPeers -> Signal<Api.messages.PeerDialogs?, NoError> in
        return network.request(Api.functions.messages.getPeerDialogs(peers: inputDialogPeers))
        |> map(Optional.init)
        |> `catch` { _ -> Signal<Api.messages.PeerDialogs?, NoError> in
            return .single(nil)
        }
    }
    |> mapToSignal { result -> Signal<Never, NoError> in
        guard let result = result else {
            return .complete()
        }
        
        return postbox.transaction { transaction -> Void in
            var notificationSettings: [PeerId: PeerNotificationSettings] = [:]
            var ttlPeriods: [PeerId: CachedPeerAutoremoveTimeout] = [:]
            var channelStates: [PeerId: Int32] = [:]
            // The channels this answer gives their first state: written once their tops are stored (R1).
            var newChannelStates: [PeerId: (pts: Int32, top: Int32)] = [:]
            
            let parsedPeers: AccumulatedPeers
            
            switch result {
            case let .peerDialogs(peerDialogsData):
                let (dialogs, messages, chats, users, _) = (peerDialogsData.dialogs, peerDialogsData.messages, peerDialogsData.chats, peerDialogsData.users, peerDialogsData.state)
                parsedPeers = AccumulatedPeers(transaction: transaction, chats: chats, users: users)
                
                var topMessageIds = Set<MessageId>()
                
                for dialog in dialogs {
                    switch dialog {
                    case let .dialog(dialogData):
                        let (peer, topMessage, readInboxMaxId, readOutboxMaxId, unreadCount, unreadMentionsCount, unreadReactionsCount, unreadPollVoteCount, notifySettings, pts, folderId, ttlPeriod) = (dialogData.peer, dialogData.topMessage, dialogData.readInboxMaxId, dialogData.readOutboxMaxId, dialogData.unreadCount, dialogData.unreadMentionsCount, dialogData.unreadReactionsCount, dialogData.unreadPollVotesCount, dialogData.notifySettings, dialogData.pts, dialogData.folderId, dialogData.ttlPeriod)
                        let peerId = peer.peerId
                        
                        if topMessage != 0 {
                            topMessageIds.insert(MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: topMessage))
                        }
                        
                        var isExcludedFromChatList = false
                        for chat in chats {
                            if chat.peerId == peerId {
                                if let groupOrChannel = parseTelegramGroupOrChannel(chat: chat) {
                                    if let group = groupOrChannel as? TelegramGroup {
                                        if group.flags.contains(.deactivated) {
                                            isExcludedFromChatList = true
                                        } else {
                                            switch group.membership {
                                            case .Member:
                                                break
                                            default:
                                                isExcludedFromChatList = true
                                            }
                                        }
                                    } else if let channel = groupOrChannel as? TelegramChannel {
                                        switch channel.participationStatus {
                                        case .member:
                                            break
                                        default:
                                            isExcludedFromChatList = true
                                        }
                                    }
                                }
                                break
                            }
                        }
                        
                        if !isExcludedFromChatList {
                            let groupId = PeerGroupId(rawValue: folderId ?? 0)
                            let currentInclusion = transaction.getPeerChatListInclusion(peerId)
                            var currentPinningIndex: UInt16?
                            var currentMinTimestamp: Int32?
                            switch currentInclusion {
                                case let .ifHasMessagesOrOneOf(currentGroupId, pinningIndex, minTimestamp):
                                    if currentGroupId == groupId {
                                        currentPinningIndex = pinningIndex
                                    }
                                    currentMinTimestamp = minTimestamp
                                default:
                                    break
                            }
                            transaction.updatePeerChatListInclusion(peerId, inclusion: .ifHasMessagesOrOneOf(groupId: groupId, pinningIndex: currentPinningIndex, minTimestamp: currentMinTimestamp))
                        }
                        
                        notificationSettings[peer.peerId] = TelegramPeerNotificationSettings(apiSettings: notifySettings)
                        
                        ttlPeriods[peer.peerId] = .known(ttlPeriod.flatMap(CachedPeerAutoremoveTimeout.Value.init(peerValue:)))
                        
                        // A channel the account is not a member of keeps no read state (NonMemberChannelReadState.swift).
                        if dialogReadStateIsKept(peerId: peerId, responseChats: chats, storedPeer: transaction.getPeer(peerId)) {
                            // A local read the server has not got yet is kept, and pushed (R-3).
                            resetIncomingReadStatesKeepingLocalMarks(transaction: transaction, [peerId: [Namespaces.Message.Cloud: .idBased(maxIncomingReadId: readInboxMaxId, maxOutgoingReadId: readOutboxMaxId, maxKnownId: topMessage, count: unreadCount, markedUnread: false)]], context: "chat filter dialogs")
                        }
                        
                        writeServerMessageCounters(transaction: transaction, peerId: peerId, threadId: nil, topMessageId: topMessage, counters: ServerMessageCounters(mentions: unreadMentionsCount, reactions: unreadReactionsCount, pollVotes: unreadPollVoteCount), kind: .page, pageMark: counterMark.with { $0 }, aheadPts: messageCounterAheadPts(transaction: transaction, peerId: peerId, answerPts: pts))
                        
                        if let pts = pts {
                            if transaction.getPeerChatState(peerId) == nil {
                                newChannelStates[peerId] = (pts, topMessage)
                            }
                            channelStates[peer.peerId] = pts
                        }
                    case let .dialogCommunity(dialogCommunityData):
                        let peerId = peerIdFromApiCommunityId(dialogCommunityData.communityId)
                        notificationSettings[peerId] = TelegramPeerNotificationSettings(apiSettings: dialogCommunityData.notifySettings)
                    case .dialogFolder:
                        assertionFailure()
                        break
                    }
                }
                
                var storeMessages: [StoreMessage] = []
                for message in messages {
                    var peerIsForum = false
                    if let peerId = message.peerId, let peer = parsedPeers.get(peerId), peer.isForumOrMonoForum {
                        peerIsForum = true
                    }
                    if let storeMessage = StoreMessage(apiMessage: message, accountPeerId: accountPeerId, peerIsForum: peerIsForum) {
                        var updatedStoreMessage = storeMessage
                        if case let .Id(id) = storeMessage.id {
                            if let channelPts = channelStates[id.peerId] {
                                var updatedAttributes = storeMessage.attributes
                                updatedAttributes.append(ChannelMessageStateVersionAttribute(pts: channelPts))
                                updatedStoreMessage = updatedStoreMessage.withUpdatedAttributes(updatedAttributes)
                            }
                        }
                        storeMessages.append(updatedStoreMessage)
                    }
                }
                
                for message in storeMessages {
                    if case let .Id(id) = message.id {
                        let _ = transaction.addMessages([message], location: topMessageIds.contains(id) ? .UpperHistoryBlock : .Random)
                    }
                }

                for (peerId, state) in newChannelStates {
                    // The dialog's top is the channel's anchor (F-1), its history below unknown (R1). Written after the
                    // top's store, which would otherwise read the anchor as already there and hole nothing below it.
                    transaction.setPeerChatState(peerId, state: ChannelState(pts: state.pts, invalidatedPts: nil, synchronizedUntilMessageId: state.top == 0 ? nil : state.top))
                    if state.top != 0 {
                        setHistoryAnchorFromDialogTop(transaction: transaction, peerId: peerId, topMessageId: state.top)
                    }
                }
                // A private chat or basic group without an anchor takes its dialog's top (R1).
                setFirstHistoryAnchorsFromDialogTops(transaction: transaction, tops: Dictionary(topMessageIds.map { ($0.peerId, $0.id) }, uniquingKeysWith: max))
            }
            
            updatePeers(transaction: transaction, accountPeerId: accountPeerId, peers: parsedPeers)
            
            transaction.updateCurrentPeerNotificationSettings(notificationSettings)
            
            for (peerId, autoremoveValue) in ttlPeriods {
                transaction.updatePeerCachedData(peerIds: Set([peerId]), update: { _, current in
                    if peerId.namespace == Namespaces.Peer.CloudUser {
                        let current = (current as? CachedUserData) ?? CachedUserData()
                        return current.withUpdatedAutoremoveTimeout(autoremoveValue)
                    } else if peerId.namespace == Namespaces.Peer.CloudChannel {
                        let current = (current as? CachedChannelData) ?? CachedChannelData()
                        return current.withUpdatedAutoremoveTimeout(autoremoveValue)
                    } else if peerId.namespace == Namespaces.Peer.CloudGroup {
                        let current = (current as? CachedGroupData) ?? CachedGroupData()
                        return current.withUpdatedAutoremoveTimeout(autoremoveValue)
                    } else {
                        return current
                    }
                })
            }
        }
        |> ignoreValues
    }
}

struct ChatListFiltersState: Codable, Equatable {
    struct ChatListFilterUpdates: Codable, Equatable {
        struct MemberCount: Codable, Equatable {
            var id: PeerId
            var count: Int32
        }
        
        var folderId: Int32
        var timestamp: Int32
        var peerIds: [PeerId]
        var memberCounts: [MemberCount]
        
        init(folderId: Int32, timestamp: Int32, peerIds: [PeerId], memberCounts: [MemberCount]) {
            self.folderId = folderId
            self.timestamp = timestamp
            self.peerIds = peerIds
            self.memberCounts = memberCounts
        }
    }
    
    // Build 203 kept personal records beside the native list. They must
    // survive a cloud refresh and count towards visible folder limits,
    // but never enter a cloud request or shared link.
    struct PersonalFolders: Codable, Equatable {
        let folders: [ChatListFilter]
        let visibleOrder: [Int32]

        init(folders: [ChatListFilter], visibleOrder: [Int32]) {
            self.folders = folders
            self.visibleOrder = visibleOrder
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: StringCodingKey.self)
            guard try PersonalFolderKeys.checked(in: fields, from: decoder).isSubset(of: ["folders", "visibleOrder"]) else {
                throw CocoaError(.fileReadUnknown)
            }
            self.folders = try fields.decode([PersonalFolderRecord].self, forKey: "folders").map(\.value)
            self.visibleOrder = try fields.decode([Int32].self, forKey: "visibleOrder")
        }

        // Editors also construct models directly. Reject values that
        // would trap inside the native encoder or produce an unreadable
        // local block on the next launch.
        private static func writable(_ title: ChatFolderTitle) -> Bool {
            guard !title.text.isEmpty else { return false }
            guard !title.entities.isEmpty else { return true }
            let length = title.text.utf16.count
            return title.entities.allSatisfy { entity in
                guard !entity.range.isEmpty, entity.range.lowerBound >= 0,
                      entity.range.upperBound <= length, entity.range.upperBound <= Int32.max else { return false }
                switch entity.type {
                case .Unknown:
                    return false
                case let .CustomEmoji(pack?, _):
                    switch pack {
                    case .id, .name, .animatedEmoji, .dice, .animatedEmojiAnimations, .premiumGifts:
                        return true
                    default:
                        return false
                    }
                default:
                    return true
                }
            }
        }

        var valid: Bool {
            let ids = Set(self.folders.map(\.id))
            let order = Set(self.visibleOrder)
            return ids.count == self.folders.count && order.count == self.visibleOrder.count
                && ids.isSubset(of: order) && self.folders.allSatisfy { folder in
                    guard case let .filter(id, title, _, data) = folder else { return false }
                    return id < -1 && Self.writable(title) && !data.isShared && !data.hasSharedLinks && data.categories.isSubset(of: .all)
                }
        }

        // Only the trusted on-device legacy field may have an incomplete
        // order. Build 203 used the last occurrence as the surviving anchor
        // and appended unlisted folders. Portable input stays strict.
        static func restoring(_ folders: [ChatListFilter], order: [Int32]) -> Self? {
            let localIds = Set(folders.map(\.id))
            var seen = Set<Int32>()
            var reversed: [Int32] = []
            for id in order.reversed() where (id >= 0 || localIds.contains(id)) && seen.insert(id).inserted {
                reversed.append(id)
            }
            var ids = Array(reversed.reversed())
            for folder in folders where !seen.contains(folder.id) {
                ids.append(folder.id)
            }
            let result = Self(folders: folders, visibleOrder: ids)
            return result.valid ? result : nil
        }

        // Anchor personal records to their next surviving native neighbour.
        // Never reorder the native list when an old anchor disappears.
        func rebased(on filters: [ChatListFilter]) -> [Int32] {
            let native = Set(filters.map(\.id))
            let local = Set(self.folders.map(\.id))
            var before: [Int32: [Int32]] = [:]
            var anchor: Int32 = -1
            for id in self.visibleOrder.reversed() {
                if native.contains(id) {
                    anchor = id
                } else if local.contains(id) {
                    before[anchor, default: []].append(id)
                }
            }
            var result: [Int32] = []
            for folder in filters {
                result.append(contentsOf: (before[folder.id] ?? []).reversed())
                result.append(folder.id)
            }
            result.append(contentsOf: (before[-1] ?? []).reversed())
            return result
        }
    }

    private static let localKey = "jerkgramLocalFolders"
    private static let orderKey = "jerkgramVisibleFolderOrder"
    private var preserved: FolderFields?
    private var writeOrder = false
    private(set) var canReplacePersonalFolders = true

    // A cloud rewrite never migrates personal records. Only a local
    // mutation takes ownership of that field. Reordering alone need not
    // touch the folder array (it may still use the legacy title spelling).
    fileprivate(set) var personalFolders: PersonalFolders? {
        didSet {
            if oldValue != self.personalFolders {
                if oldValue?.folders != self.personalFolders?.folders {
                    self.preserved?.remove([Self.localKey])
                }
                self.preserved?.remove([Self.orderKey])
                self.writeOrder = true
            }
        }
    }

    // A failure of the whole native record is not a new account. A writer
    // must return the original entry if we cannot even read its cloud keys.
    static func editable(_ entry: PreferencesEntry?) -> Self? {
        guard let entry else { return .default }
        guard PostboxDecoder.isSingleObject(entry.data, forKey: "_") else { return nil }
        return entry.get(Self.self)
    }

    // Only list consumers see the combined order. Reconciliation, server
    // updates and sync retries continue to read the native filters alone.
    var visibleFilters: [ChatListFilter] {
        guard let personal = self.personalFolders else { return self.filters }
        var values: [Int32: ChatListFilter] = [:]
        for folder in self.filters { values[folder.id] = folder }
        for folder in personal.folders { values[folder.id] = folder }
        return personal.rebased(on: self.filters).compactMap { values[$0] }
    }

    func hasCloudFolderSlot(limit: Int32) -> Bool {
        // The native id allocator draws from 2 ... 254.
        return self.filters.lazy.filter { $0.id > 0 }.count < min(Int(limit), 253)
    }

    // Only the explicit create action may add a new device-local identity.
    // Reordering and stale editors still cannot introduce an unknown id.
    mutating func appendPersonalFolder(title: ChatFolderTitle, data: ChatListFilterData, limit: Int32) -> ChatListFilter? {
        guard self.canReplacePersonalFolders, !self.hasCloudFolderSlot(limit: limit),
              !data.isShared, !data.hasSharedLinks else { return nil }
        var local = self.personalFolders?.folders ?? []
        let used = Set(local.map(\.id))
        var id = Int32.random(in: Int32.min ... -2)
        while used.contains(id) {
            id = id == -2 ? Int32.min : id + 1
        }
        let folder = ChatListFilter.filter(id: id, title: title, emoticon: nil, data: data)
        local.append(folder)
        let block = PersonalFolders(folders: local, visibleOrder: self.visibleFilters.map(\.id) + [id])
        guard block.valid else { return nil }
        self.personalFolders = block
        return folder
    }

    // An interactive edit may change or remove an existing personal folder,
    // never manufacture one from a stale editor. Return only the sync decision.
    mutating func applyVisible(_ updated: [ChatListFilter]) -> Bool {
        if self.personalFolders == nil {
            guard updated != self.filters, !updated.contains(where: { $0.id < 0 }) else { return false }
            self.filters = updated
            return true
        }
        guard let existing = self.personalFolders else { return false }
        let native = updated.filter { $0.id >= 0 }
        let previous = Dictionary(uniqueKeysWithValues: existing.folders.map { ($0.id, $0) })
        let local = updated.filter { $0.id < 0 }
        guard local.allSatisfy({ previous[$0.id] != nil }) else { return false }
        let sameContent = local.count == previous.count && local.allSatisfy({ previous[$0.id] == $0 })
        let personal = PersonalFolders(folders: sameContent ? existing.folders : local, visibleOrder: updated.map(\.id))
        guard personal.valid else { return false }
        if !sameContent || personal.visibleOrder != existing.rebased(on: native) {
            self.personalFolders = local.isEmpty ? nil : personal
        }
        guard native != self.filters else { return false }
        self.filters = native
        return true
    }
    var filters: [ChatListFilter]
    var remoteFilters: [ChatListFilter]?
    
    var updates: [ChatListFilterUpdates]
    
    var remoteDisplayTags: Bool?
    var displayTags: Bool
    
    static var `default` = ChatListFiltersState(filters: [], remoteFilters: nil, updates: [], remoteDisplayTags: nil, displayTags: false)
    
    fileprivate init(filters: [ChatListFilter], remoteFilters: [ChatListFilter]?, updates: [ChatListFilterUpdates], remoteDisplayTags: Bool?, displayTags: Bool) {
        self.filters = filters
        self.remoteFilters = remoteFilters
        self.updates = updates
        self.remoteDisplayTags = remoteDisplayTags
        self.displayTags = displayTags
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StringCodingKey.self)

        let native: Set<String> = ["filters", "remoteFilters", "updates", "remoteDisplayTags", "displayTags"]
        let preserved = try FolderFields(from: decoder, excluding: native)
        let extra = preserved?.keys ?? container.allKeys.map(\.stringValue).filter { !native.contains($0) }
        self.preserved = extra.isEmpty ? nil : preserved
        self.filters = try container.decode([ChatListFilter].self, forKey: "filters")
        let localKeys = extra.filter { $0.hasPrefix("jerkgram") }
        if !localKeys.isEmpty {
            do {
                // Build 203 has no version discriminator. An extension,
                // even next to a recognizable list, needs its own reader.
                guard localKeys.allSatisfy({ $0 == Self.localKey || $0 == Self.orderKey }) else {
                    throw CocoaError(.fileReadUnknown)
                }
                let folders = try container.decode([PersonalFolderRecord].self, forKey: StringCodingKey(Self.localKey)).map(\.value)
                let order = try container.decodeIfPresent([Int32].self, forKey: StringCodingKey(Self.orderKey)) ?? folders.map(\.id)
                guard let restored = PersonalFolders.restoring(folders, order: order) else { throw CocoaError(.fileReadCorruptFile) }
                self.personalFolders = folders.isEmpty ? nil : restored
            } catch {
                // Only Postbox can replay an unsupported record verbatim.
                guard preserved != nil else { throw error }
                self.canReplacePersonalFolders = false
            }
        }
        self.remoteFilters = try container.decodeIfPresent([ChatListFilter].self, forKey: "remoteFilters")
        self.updates = try container.decodeIfPresent([ChatListFilterUpdates].self, forKey: "updates") ?? []
        self.remoteDisplayTags = try container.decodeIfPresent(Bool.self, forKey: "remoteDisplayTags")
        self.displayTags = try container.decodeIfPresent(Bool.self, forKey: "displayTags") ?? false
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)

        try container.encode(self.filters, forKey: "filters")
        try self.preserved?.encode(to: encoder)
        if let personal = self.personalFolders {
            let writeFolders = self.preserved?.keys.contains(Self.localKey) != true
            if writeFolders {
                try container.encode(personal.folders, forKey: StringCodingKey(Self.localKey))
            }
            if writeFolders || self.writeOrder {
                try container.encode(personal.visibleOrder, forKey: StringCodingKey(Self.orderKey))
            }
        }
        try container.encodeIfPresent(self.remoteFilters, forKey: "remoteFilters")
        try container.encode(self.updates, forKey: "updates")
        try container.encodeIfPresent(self.remoteDisplayTags, forKey: "remoteDisplayTags")
        try container.encode(self.displayTags, forKey: "displayTags")
    }
    
    mutating func assignMissingFolderColors(_ color: () -> PeerNameColor) {
        var visible = self.visibleFilters
        var changed = false
        for index in visible.indices {
            guard case let .filter(id, title, emoticon, data) = visible[index], data.color == nil else { continue }
            var updated = data
            updated.color = color()
            visible[index] = .filter(id: id, title: title, emoticon: emoticon, data: updated)
            changed = true
        }
        if changed { _ = self.applyVisible(visible) }
    }

    mutating func normalize() {
        if self.updates.isEmpty {
            return
        }
        self.updates.removeAll(where: { update in !self.filters.contains(where: { $0.id == update.folderId }) })
    }
}

/// Build 203 stores the folder list as a Data field inside one account's
/// settings. Only ordinary cloud peer references can travel between devices.
public struct PersonalFolderTransfer: Codable, Equatable {
    fileprivate let value: ChatListFiltersState.PersonalFolders
    public var count: Int { self.value.folders.count }

    fileprivate init(state: ChatListFiltersState) {
        self.value = .init(folders: state.personalFolders?.folders ?? [], visibleOrder: state.visibleFilters.map(\.id))
    }

    // PersonalFolderRecord validates the packed representation before
    // PeerId.init. The portable subset excludes device-specific peers.
    private static func portable(_ id: Int64) -> Bool {
        guard id > 0, id >> 58 == 0, ((id >> 32) & 7) <= 2 else { return false }
        return id >> 35 != 0 || (id & 0xffffffff) != 0
    }

    private static func checked(_ bytes: Data) throws -> ChatListFiltersState.PersonalFolders {
        guard bytes.count <= 8 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        let fields = PersonalFolderKeys()
        decoder.userInfo[PersonalFolderKeys.key] = fields
        let value = try decoder.decode(ChatListFiltersState.PersonalFolders.self, from: bytes)
        guard fields.matches(bytes), value.valid, !value.visibleOrder.contains(-1),
              value.visibleOrder.filter({ $0 < 0 }).count == value.folders.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for folder in value.folders {
            guard case let .filter(_, title, emoticon, data) = folder else { throw CocoaError(.fileReadCorruptFile) }
            let included = Set(data.includePeers.peers)
            let pinned = Set(data.includePeers.pinnedPeers)
            let length = title.text.utf16.count
            guard length <= 1024, title.text.count <= 12, (emoticon?.utf16.count ?? 0) <= 128,
                  title.entities.count <= length, title.entities.allSatisfy({ entity in
                      if case let .TextMention(id) = entity.type, !portable(id.toInt64()) { return false }
                      return entity.range.lowerBound >= 0 && !entity.range.isEmpty && entity.range.upperBound <= length
                          && Range(NSRange(location: entity.range.lowerBound, length: entity.range.count), in: title.text) != nil
                  }), included.allSatisfy({ portable($0.toInt64()) }),
                  data.excludePeers.allSatisfy({ portable($0.toInt64()) }),
                  included.count == data.includePeers.peers.count, pinned.count == data.includePeers.pinnedPeers.count,
                  pinned.isSubset(of: included), included.isDisjoint(with: data.excludePeers),
                  Set(data.excludePeers).count == data.excludePeers.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return value
    }

    public init(from decoder: Decoder) throws {
        self.value = try Self.checked(decoder.singleValueContainer().decode(Data.self))
    }

    public func encode(to encoder: Encoder) throws {
        let bytes = try JSONEncoder().encode(self.value)
        guard try Self.checked(bytes) == self.value else { throw CocoaError(.fileWriteUnknown) }
        var container = encoder.singleValueContainer()
        try container.encode(bytes)
    }

    fileprivate func fits(_ state: ChatListFiltersState, limits: UserLimitsConfiguration) -> Bool {
        let nativeCount = state.filters.filter { $0.id != 0 }.count
        guard state.canReplacePersonalFolders else { return false }
        if self.count == 0 { return true }
        guard nativeCount + self.count <= Int(limits.maxFoldersCount) else { return false }
        return self.value.folders.allSatisfy { folder in
            guard case let .filter(_, _, _, data) = folder else { return false }
            return data.includePeers.peers.count <= Int(limits.maxFolderChatsCount)
                && data.excludePeers.count <= Int(limits.maxFolderChatsCount)
        }
    }
}

/// Opaque per-account metadata, independent of Telegram reactions and
/// entitlements. Export and merge never request or create Saved Messages.
public struct PersonalSavedTags: Codable, Equatable {
    fileprivate let payload: PersonalTagPayload
    public var owner: Int64 { self.payload.owner }
    public var count: Int { self.payload.tagCount }
    public var links: Int { self.payload.linkCount }

    fileprivate init(_ payload: PersonalTagPayload) { self.payload = payload }
    public init(from decoder: Decoder) throws { self.payload = try PersonalTagPayload(from: decoder) }
    public func encode(to encoder: Encoder) throws { try self.payload.encode(to: encoder) }
}

// Retain the exact source entries, including the distinction between an
// absent setting, a legacy receipt and an explicitly saved default style.
fileprivate struct PersonalAppearanceSelection {
    let current: PreferencesEntry?
    let legacy: PreferencesEntry?
    let settings: JerkgramLocalAppearanceSettings
    let stored: Bool

    init?(current: PreferencesEntry?, legacy: PreferencesEntry?, account: AccountRecordId, peer: PeerId) {
        guard let settings = JerkgramLocalAppearanceStore.read(current: current, legacy: legacy,
            owner: account.int64, peer: peer.toInt64(), testing: false) else { return nil }
        self.current = current
        self.legacy = legacy
        self.settings = settings
        self.stored = current != nil || legacy?.get(JerkgramLocalAppearanceSettings.self) != nil
    }

    func unchanged(_ current: PreferencesEntry?, _ legacy: PreferencesEntry?) -> Bool {
        self.current == current && self.legacy == legacy
    }
}

/// A complete export includes explicit empty inventories. An absent
/// result means that at least one of the source stores could not be read.
public struct PersonalOrganizationExport {
    public let folders: PersonalFolderTransfer
    public let tags: PersonalSavedTags
    public let appearance: JerkgramLocalAppearanceBackup?
}

public struct PersonalOrganizationPreview {
    fileprivate let account: AccountRecordId
    fileprivate let peer: PeerId
    fileprivate let incomingFolders: PersonalFolderTransfer?
    fileprivate let incomingTags: PersonalSavedTags?
    fileprivate let appearance: PersonalAppearanceSelection?
    fileprivate let incomingAppearance: JerkgramLocalAppearanceBackup?
    public var appearanceForExport: JerkgramLocalAppearanceBackup? {
        guard self.incomingFolders == nil, self.incomingTags == nil, self.incomingAppearance == nil,
              let appearance = self.appearance, appearance.stored else { return nil }
        return JerkgramLocalAppearanceBackup(settings: appearance.settings)
    }
    public let folders: PersonalFolderTransfer
    fileprivate let exportedFolderEntry: PreferencesEntry?
    fileprivate let inventory: PersonalTagInventory?
    public var linkCount: Int { self.inventory?.links ?? 0 }
    public var projectedLinks: Int { self.merge?.resultingLinks ?? self.linkCount }
    public var exceedsTagLimit: Bool { !(self.merge?.withinExportLimit ?? self.inventory?.withinExportLimit ?? true) }
    fileprivate let merge: PersonalTagMerge?

    public var newTags: Int { self.merge?.names ?? 0 }
    public var newLinks: Int { self.merge?.links ?? 0 }
    public var skipped: Int { self.merge?.unavailable ?? 0 }
    public var preserved: Int { self.merge?.retainedNames ?? 0 }
}

/// The most recent confirmed import, committed with the local organization in
/// the account Postbox. The operation id identifies the exact journal intent.
/// Version 2 retains only the confirmed portable targets for an explicit retry.
/// Version 3 is written exclusively by the checked SQL import path.
/// Never store previous values, source URLs or folder/tag contents here.
public struct PersonalImportReceipt: Codable, Equatable {
    static func key(legacy: PreferencesEntry?, current: PreferencesEntry?, recordId: Int64, peer: Int64, testing: Bool) -> ValueBoxKey? {
        if let legacy {
            if case .committed = Self.read(legacy, recordId: recordId, peer: peer) {
                guard current == nil else { return nil }
                // Continue an existing Foundation operation in its original slot.
                return JerkgramLocalAppearanceStore.legacyKey
            }
            guard JerkgramLocalAppearanceStore.decode(legacy, owner: recordId, peer: peer, testing: testing) != nil else { return nil }
        }
        return JerkgramLocalAppearanceStore.receiptKey
    }

    let version: Int32
    public let recordId: Int64
    let peer: Int64
    public let operationId: String
    public let manifestSHA256: String
    public let keys: [String]
    public let settingsDigest: Data
    public let foldersApplied: Bool
    public let tagRevision: Int64?
    public internal(set) var settingsValues: [String]? = nil

    public internal(set) var appearanceRevision: Int64? = nil

    public var confirmsOrganization: Bool { self.version == 3 || self.version == 4 || self.version == 5 || (!self.foldersApplied && self.tagRevision == nil) }

    private func valid(recordId: Int64, peer: Int64) -> Bool {
        guard (self.version == 5) == (self.appearanceRevision != nil),
              (self.appearanceRevision ?? 0) >= 0 else { return false }
        switch (self.version, self.settingsValues) {
        case (1, nil): break
        case let (2, .some(values)), let (3, .some(values)):
            guard values.count == self.keys.count, values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }) else { return false }
        case let (4, .some(values)), let (5, .some(values)):
            guard values.count == self.keys.count, self.keys.count <= 64,
                  self.version == 5 || self.keys.contains(JerkgramGhostExceptionsSnapshot.key) || self.keys.contains(JerkgramRetentionPreferences.importKey) || self.keys.contains("jerkgram.seasonalEffects.v1") else { return false }
            for (key, value) in zip(self.keys, values) {
                if key == JerkgramGhostExceptionsSnapshot.key {
                    guard JerkgramGhostExceptionsSnapshot.recover(value) != nil else { return false }
                } else if key == JerkgramRetentionPreferences.importKey {
                    guard JerkgramRetentionPreferences.recover(value, account: peer) != nil else { return false }
                } else if key == "jerkgram.seasonalEffects.v1" {
                    // Same bound as the settings payload. SettingsUI validates
                    // the closed v1 schema and projects only the receiving owner.
                    guard !value.isEmpty, value.utf8.count <= 18 * 1024 * 1024,
                          let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)),
                          object is [String: Any] else { return false }
                } else if value.isEmpty || value.utf8.count > 64 {
                    return false
                }
            }
        default: return false
        }
        return self.recordId == recordId && self.peer == peer
            && UUID(uuidString: self.operationId)?.uuidString == self.operationId
            && self.manifestSHA256.utf8.count == 64 && self.manifestSHA256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && self.settingsDigest.count == 32 && self.keys.count <= 64 && self.keys == Set(self.keys).sorted()
            && self.keys.allSatisfy { $0.hasPrefix("jerkgram.") && $0.utf8.count <= 128 }
            && (!self.keys.isEmpty || self.foldersApplied || self.tagRevision != nil || self.appearanceRevision != nil)
    }

    public func matches(recordId: Int64, peer: Int64, operation: UUID, manifestSHA256: String) -> Bool {
        self.valid(recordId: recordId, peer: peer) && self.operationId == operation.uuidString && self.manifestSHA256 == manifestSHA256
    }

    static func read(_ entry: PreferencesEntry?, recordId: Int64, peer: Int64) -> PersonalImportStatus {
        guard let entry else { return .none }
        guard let value = entry.get(Self.self), value.valid(recordId: recordId, peer: peer), PreferencesEntry(value) == entry else { return .unavailable }
        return .committed(value)
    }
}

public enum PersonalImportStatus: Equatable {
    case none
    case unavailable
    case committed(PersonalImportReceipt)
}

// TelegramMediaAction.id is nil, so Postbox always embeds this placeholder.
// Its id can equal that of the last real message in an older archive.
func isPersonalTagPlaceholder(_ media: Media) -> Bool {
    guard let action = media as? TelegramMediaAction, case .historyCleared = action.action else { return false }
    return true
}

public extension Account {
    internal var personalOrganization: PersonalOrganizationStore {
        return PersonalOrganizationStore(postbox: self.postbox, id: self.id, peerId: self.peerId, testingEnvironment: self.testingEnvironment)
    }

    func personalOrganizationPreview(folders: PersonalFolderTransfer?, tags: PersonalSavedTags?, appearance: JerkgramLocalAppearanceBackup? = nil, allowed: @escaping () -> Bool) -> Signal<PersonalOrganizationPreview?, NoError> {
        return self.personalOrganization.personalOrganizationPreview(folders: folders, tags: tags, appearance: appearance, allowed: allowed)
    }

    func exportPersonalOrganization(allowed: @escaping () -> Bool) -> Signal<PersonalOrganizationExport?, NoError> {
        let store = self.personalOrganization
        return store.personalOrganizationPreview(folders: nil, tags: nil, allowed: allowed)
        |> mapToSignal { preview -> Signal<PersonalOrganizationExport?, NoError> in
            guard let preview, allowed() else { return .single(nil) }
            return store.confirmPersonalExport(preview, allowed: allowed)
        }
    }

    func personalImportStatus(allowed: @escaping () -> Bool) -> Signal<PersonalImportStatus, NoError> {
        return self.personalOrganization.personalImportStatus(allowed: allowed)
    }

    func restorePersonalOrganization(_ preview: PersonalOrganizationPreview?, operation: UUID, manifestSHA256: String,
                                     keys: [String], settingsValues: [String], settingsDigest: Data, allowed: @escaping () -> Bool) -> Signal<PersonalImportReceipt?, NoError> {
        return self.personalOrganization.restorePersonalOrganization(preview, operation: operation, manifestSHA256: manifestSHA256,
            keys: keys, settingsValues: settingsValues, settingsDigest: settingsDigest, allowed: allowed)
    }
}

/// Keep the same account identity and real Postbox across preview, import and recovery.
struct PersonalOrganizationStore {
    let postbox: Postbox
    let id: AccountRecordId
    let peerId: PeerId
    let testingEnvironment: Bool

    private func personalImportAuthorized(_ transaction: PersonalImportTransaction) -> Bool {
        guard !self.testingEnvironment, let state = transaction.getState() as? AuthorizedAccountState else { return false }
        return !state.isTestingEnvironment && state.peerId == self.peerId
    }

    private func folderTransferLimits(_ transaction: PersonalImportTransaction) -> UserLimitsConfiguration? {
        guard self.personalImportAuthorized(transaction), let peer = transaction.getPeer(self.peerId), peer.id == self.peerId else { return nil }
        let configuration: AppConfiguration
        if let entry = transaction.getPreferencesEntry(key: PreferencesKeys.appConfiguration) {
            guard let stored = entry.get(AppConfiguration.self) else { return nil }
            configuration = stored
        } else {
            configuration = .defaultValue
        }
        return UserLimitsConfiguration(appConfiguration: configuration, isPremium: peer.isPremium)
    }

    private func personalImportAuthorized(_ transaction: Transaction) -> Bool {
        guard !self.testingEnvironment, let state = transaction.getState() as? AuthorizedAccountState else { return false }
        return !state.isTestingEnvironment && state.peerId == self.peerId
    }

    private func folderTransferLimits(_ transaction: Transaction) -> UserLimitsConfiguration? {
        guard self.personalImportAuthorized(transaction), let peer = transaction.getPeer(self.peerId) else { return nil }
        return UserLimitsConfiguration(appConfiguration: currentAppConfiguration(transaction: transaction), isPremium: peer.isPremium)
    }

    func personalOrganizationPreview(folders: PersonalFolderTransfer?, tags: PersonalSavedTags?, appearance: JerkgramLocalAppearanceBackup? = nil, allowed: @escaping () -> Bool) -> Signal<PersonalOrganizationPreview?, NoError> {
        return self.postbox.transaction { transaction -> PersonalOrganizationPreview? in
            guard allowed(), let limits = self.folderTransferLimits(transaction) else { return nil }
            let folderEntry = transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)
            guard let state = ChatListFiltersState.editable(folderEntry) else { return nil }
            if let folders, !folders.fits(state, limits: limits) { return nil }
            let exporting = folders == nil && tags == nil && appearance == nil
            var selection: PersonalAppearanceSelection?
            if exporting || appearance != nil {
                guard let user = transaction.getPeer(self.peerId) as? TelegramUser, user.id == self.peerId,
                      let snapshot = PersonalAppearanceSelection(
                        current: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.key),
                        legacy: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.legacyKey),
                        account: self.id, peer: self.peerId) else { return nil }
                if let appearance {
                    guard user.botInfo == nil, appearance.replacing(snapshot.settings) != nil else { return nil }
                }
                selection = snapshot
            }
            var plan: PersonalTagMerge?
            var inventory: PersonalTagInventory?
            if let tags {
                guard let result = try? transaction.mergePersonalTagMetadata(owner: self.peerId, payload: tags.payload,
                    excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: allowed) else { return nil }
                plan = result
            } else if exporting {
                guard state.canReplacePersonalFolders,
                      let current = try? transaction.personalTagInventory(owner: self.peerId),
                      current.withinExportLimit else { return nil }
                inventory = current
            }
            guard allowed() else { return nil }
            return PersonalOrganizationPreview(account: self.id, peer: self.peerId, incomingFolders: folders, incomingTags: tags,
                                               appearance: selection, incomingAppearance: appearance,
                                               folders: PersonalFolderTransfer(state: state), exportedFolderEntry: exporting ? folderEntry : nil,
                                               inventory: inventory, merge: plan)
        }
    }

    func confirmPersonalExport(_ preview: PersonalOrganizationPreview, allowed: @escaping () -> Bool) -> Signal<PersonalOrganizationExport?, NoError> {
        guard preview.account == self.id, preview.peer == self.peerId, preview.incomingFolders == nil,
              preview.incomingTags == nil, preview.incomingAppearance == nil, let appearance = preview.appearance,
              let inventory = preview.inventory else { return .single(nil) }
        enum Page {
            case more
            case finished(PersonalOrganizationExport?)
        }
        return Signal { subscriber in
            // A cursor belongs to one subscription. Revalidate each page,
            // including the last page of an initially empty catalogue.
            var cursor = PersonalTagExport(matching: inventory)
            let step = self.postbox.transaction { transaction -> Page in
                guard allowed(), self.personalImportAuthorized(transaction), transaction.getPeer(self.peerId)?.id == self.peerId,
                      appearance.unchanged(transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.key),
                        transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.legacyKey)),
                      preview.exportedFolderEntry == transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)
                else { return .finished(nil) }
                do {
                    guard let payload = try transaction.exportPersonalTagPage(owner: self.peerId, cursor: &cursor,
                        excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: allowed) else { return .more }
                    guard allowed() else { return .finished(nil) }
                    return .finished(PersonalOrganizationExport(folders: preview.folders, tags: PersonalSavedTags(payload),
                        appearance: preview.appearanceForExport))
                } catch {
                    return .finished(nil)
                }
            }
            // Only a non-final page can request more work. Install the slot
            // before starting, even when a transaction answers synchronously.
            let current = MetaDisposable()
            func advance() {
                let slot = MetaDisposable()
                current.set(slot)
                slot.set(step.start(next: { page in
                    switch page {
                    case .more:
                        advance()
                    case let .finished(value):
                        subscriber.putNext(value)
                        subscriber.putCompletion()
                    }
                }))
            }
            advance()
            return current
        }
    }

    func personalImportStatus(allowed: @escaping () -> Bool) -> Signal<PersonalImportStatus, NoError> {
        return self.postbox.personalImport(allowed: allowed) { transaction -> PersonalImportStatus? in
            guard allowed(), self.personalImportAuthorized(transaction) else { return .unavailable }
            guard let key = PersonalImportReceipt.key(
                legacy: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.legacyKey),
                current: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.receiptKey),
                recordId: self.id.int64, peer: self.peerId.toInt64(), testing: self.testingEnvironment) else { return .unavailable }
            let status = PersonalImportReceipt.read(transaction.getPreferencesEntry(key: key),
                recordId: self.id.int64, peer: self.peerId.toInt64())
            if case let .committed(receipt) = status, let revision = receipt.appearanceRevision {
                guard let selection = PersonalAppearanceSelection(
                    current: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.key),
                    legacy: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.legacyKey),
                    account: self.id, peer: self.peerId), selection.stored,
                    selection.settings.revision == revision else { return .unavailable }
            }
            return status
        } |> map { $0 ?? .unavailable }
    }

    func restorePersonalOrganization(_ preview: PersonalOrganizationPreview?, operation: UUID, manifestSHA256: String,
                                     keys: [String], settingsValues: [String], settingsDigest: Data, allowed: @escaping () -> Bool) -> Signal<PersonalImportReceipt?, NoError> {
        return self.postbox.personalImport(allowed: allowed) { transaction -> PersonalImportReceipt? in
            guard allowed(), self.personalImportAuthorized(transaction) else { return nil }
            let record = self.id.int64
            let peer = self.peerId.toInt64()
            guard let key = PersonalImportReceipt.key(
                legacy: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.legacyKey),
                current: transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.receiptKey),
                recordId: record, peer: peer, testing: self.testingEnvironment) else { return nil }
            let previous = PersonalImportReceipt.read(transaction.getPreferencesEntry(key: key), recordId: record, peer: peer)
            guard previous != .unavailable else { return nil }
            let folders = preview?.incomingFolders
            let tags = preview?.incomingTags
            if let preview {
                // An export preview never grants a mutation.
                guard preview.account == self.id, preview.peer == self.peerId, !preview.exceedsTagLimit,
                      folders != nil || tags != nil || preview.incomingAppearance != nil else { return nil }
            }
            let hasStructuredSettings = keys.contains(JerkgramGhostExceptionsSnapshot.key) || keys.contains(JerkgramRetentionPreferences.importKey) || keys.contains("jerkgram.seasonalEffects.v1")
            var appearanceEntry: PreferencesEntry?
            var appearanceRevision: Int64?
            if let incoming = preview?.incomingAppearance {
                guard let user = transaction.getPeer(self.peerId) as? TelegramUser,
                      user.id == self.peerId, user.botInfo == nil, let selection = preview?.appearance,
                      selection.unchanged(transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.key),
                        transaction.getPreferencesEntry(key: JerkgramLocalAppearanceStore.legacyKey)),
                      let next = incoming.replacing(selection.settings) else { return nil }
                if !selection.stored || next != selection.settings {
                    guard let entry = PreferencesEntry(next),
                          JerkgramLocalAppearanceStore.decode(entry, owner: record, peer: peer, testing: false) == next else { return nil }
                    appearanceEntry = entry
                }
                appearanceRevision = next.revision
            }
            let version: Int32 = appearanceRevision != nil ? 5 : (hasStructuredSettings ? 4 : 3)
            var receipt = PersonalImportReceipt(version: version, recordId: record, peer: peer, operationId: operation.uuidString,
                manifestSHA256: manifestSHA256, keys: keys, settingsDigest: settingsDigest,
                foldersApplied: folders != nil, tagRevision: preview?.merge?.resultingRevision, settingsValues: settingsValues)
            receipt.appearanceRevision = appearanceRevision
            guard let entry = PreferencesEntry(receipt),
                  PersonalImportReceipt.read(entry, recordId: record, peer: peer) == .committed(receipt) else { return nil }

            // Resolve every ownership and merge constraint before mutation.
            // A later refusal or SQL failure rolls back the complete batch.
            var folderEntry: PreferencesEntry?
            if let folders, let preview {
                guard let limits = self.folderTransferLimits(transaction), var updated = ChatListFiltersState.editable(transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)),
                      PersonalFolderTransfer(state: updated) == preview.folders,
                      folders.fits(updated, limits: limits) else { return nil }
                // Only an explicitly present, reviewed inventory can replace
                // the local folder set. Never rewrite the native filter order.
                updated.personalFolders = folders.count == 0 ? nil : folders.value
                guard let entry = PreferencesEntry(updated) else { return nil }
                folderEntry = entry
            }
            if let tags {
                guard let plan = preview?.merge,
                      (try? transaction.mergePersonalTagMetadata(owner: self.peerId, payload: tags.payload, over: plan,
                        excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: allowed)) != nil else { return nil }
            } else if preview?.merge != nil || !allowed() {
                return nil
            }
            if let folderEntry {
                transaction.setPreferencesEntry(key: PreferencesKeys.chatListFilters, value: folderEntry)
            }
            if let appearanceEntry {
                transaction.setPreferencesEntry(key: JerkgramLocalAppearanceStore.key, value: appearanceEntry)
            }
            transaction.setPreferencesEntry(key: key, value: entry)
            return receipt
        }
    }
}

func _internal_generateNewChatListFilterId(filters: [ChatListFilter]) -> Int32 {
    while true {
        let id = Int32(2 + arc4random_uniform(255 - 2))
        if !filters.contains(where: { $0.id == id }) {
            return id
        }
    }
}

private enum FolderSave {
    case cloud(ChatListFilter)
    case personal
}

extension PersonalOrganizationStore {
    // The creation limit comes from the real account, never the projected
    // profile. The native operation and its sync request stay in one transaction.
    func saveFolder(original: ChatListFilter?, title: ChatFolderTitle, data: ChatListFilterData) -> Signal<[ChatListFilter]?, NoError> {
        let prepare: Signal<FolderSave?, NoError>
        if original?.isPersonalFolder == true {
            prepare = .single(.personal)
        } else {
            prepare = self.postbox.transaction { transaction -> FolderSave? in
                let key = PreferencesKeys.chatListFilters
                guard let auth = transaction.getState() as? AuthorizedAccountState,
                      auth.peerId == self.peerId, auth.isTestingEnvironment == self.testingEnvironment,
                      var state = ChatListFiltersState.editable(transaction.getPreferencesEntry(key: key)) else { return nil }
                let folder: ChatListFilter
                var visible = state.visibleFilters
                if let original {
                    guard original.id > 0, let index = visible.firstIndex(where: { $0.id == original.id }),
                          case let .filter(id, _, emoticon, live) = visible[index] else { return nil }
                    // Pinned peers and link state may have changed outside the editor.
                    var updated = data
                    updated.isShared = live.isShared
                    updated.hasSharedLinks = live.hasSharedLinks
                    updated.includePeers = live.includePeers
                    updated.includePeers.setPeers(data.includePeers.peers)
                    folder = .filter(id: id, title: title, emoticon: emoticon, data: updated)
                    if visible[index] == folder { return .cloud(folder) }
                    visible[index] = folder
                } else {
                    guard !data.isShared, !data.hasSharedLinks,
                          let peer = transaction.getPeer(self.peerId), peer.id == self.peerId else { return nil }
                    let limit = UserLimitsConfiguration(appConfiguration: currentAppConfiguration(transaction: transaction), isPremium: peer.isPremium).maxFoldersCount
                    guard state.hasCloudFolderSlot(limit: limit) else { return .personal }
                    let id = _internal_generateNewChatListFilterId(filters: state.filters)
                    folder = .filter(id: id, title: title, emoticon: nil, data: data)
                    visible.append(folder)
                }
                guard state.applyVisible(visible) else { return nil }
                state.normalize()
                guard let entry = PreferencesEntry(state) else { return nil }
                transaction.updatePreferencesEntry(key: key, { _ in entry })
                requestChatListFiltersSync(transaction: transaction)
                return .cloud(folder)
            }
        }
        return prepare
        |> mapToSignal { plan -> Signal<[ChatListFilter]?, NoError> in
            guard let plan else { return .single(nil) }
            // Read committed data without the ordinary preferences cache.
            // For a local insert the same checked transaction revalidates the
            // limit and owner and only publishes after the write commits.
            return self.postbox.personalImport(allowed: { true }) { transaction -> [ChatListFilter]? in
                let key = PreferencesKeys.chatListFilters
                guard let auth = transaction.getState() as? AuthorizedAccountState,
                      auth.peerId == self.peerId, auth.isTestingEnvironment == self.testingEnvironment,
                      var state = ChatListFiltersState.editable(transaction.getPreferencesEntry(key: key)) else { return nil }
                switch plan {
                case let .cloud(folder):
                    let visible = state.visibleFilters
                    return visible.contains(folder) ? visible : nil
                case .personal:
                    guard state.canReplacePersonalFolders else { return nil }
                    let visible: [ChatListFilter]
                    if let original {
                        // Reject a stale editor even after an import reused the same id.
                        guard original.isPersonalFolder, case let .filter(id, _, emoticon, _) = original else { return nil }
                        var proposed = state.visibleFilters
                        guard let index = proposed.firstIndex(of: original) else { return nil }
                        proposed[index] = .filter(id: id, title: title, emoticon: emoticon, data: data)
                        if original == proposed[index] { return proposed }
                        guard !state.applyVisible(proposed) else { return nil }
                        visible = proposed
                    } else {
                        guard let peer = transaction.getPeer(self.peerId), peer.id == self.peerId else { return nil }
                        var config = AppConfiguration.defaultValue
                        if let entry = transaction.getPreferencesEntry(key: PreferencesKeys.appConfiguration) {
                            guard let stored = entry.get(AppConfiguration.self) else { return nil }
                            config = stored
                        }
                        let limit = UserLimitsConfiguration(appConfiguration: config, isPremium: peer.isPremium).maxFoldersCount
                        guard let inserted = state.appendPersonalFolder(title: title, data: data, limit: limit) else { return nil }
                        visible = state.visibleFilters
                        guard visible.last == inserted else { return nil }
                    }
                    guard let entry = PreferencesEntry(state), let saved = ChatListFiltersState.editable(entry),
                          saved.visibleFilters == visible, saved.filters == state.filters,
                          saved.personalFolders == state.personalFolders else { return nil }
                    transaction.setPreferencesEntry(key: key, value: entry)
                    return visible
                }
            }
        }
    }
}

func _internal_updateChatListFiltersInteractively(postbox: Postbox, _ f: @escaping ([ChatListFilter]) -> [ChatListFilter]) -> Signal<[ChatListFilter], NoError> {
    return postbox.transaction { transaction -> [ChatListFilter] in
        var updated: [ChatListFilter] = []
        var hasUpdates = false
        transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFilters, { entry in
            guard var state = ChatListFiltersState.editable(entry) else { return entry }
            let visible = state.visibleFilters
            let updatedFilters = f(visible)
            if updatedFilters != visible {
                hasUpdates = state.applyVisible(updatedFilters)
            }
            updated = state.personalFolders == nil ? state.filters : state.visibleFilters
            state.normalize()
            
            return PreferencesEntry(state)
        })
        if hasUpdates {
            requestChatListFiltersSync(transaction: transaction)
        }
        return updated
    }
}

func _internal_updateChatListFiltersDisplayTagsInteractively(postbox: Postbox, displayTags: Bool) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Void in
        var hasUpdates = false
        transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFilters, { entry in
            guard var state = ChatListFiltersState.editable(entry) else { return entry }
            if displayTags != state.displayTags {
                state.displayTags = displayTags
                
                if state.displayTags {
                    state.assignMissingFolderColors { PeerNameColor(rawValue: Int32.random(in: 0 ... 7)) }
                }

                hasUpdates = true
            }
            
            state.normalize()
            
            return PreferencesEntry(state)
        })
        if hasUpdates {
            requestChatListFiltersSync(transaction: transaction)
        }
    }
    |> ignoreValues
}

func _internal_updateChatListFiltersInteractively(transaction: Transaction, _ f: ([ChatListFilter]) -> [ChatListFilter]) {
    var hasUpdates = false
    transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFilters, { entry in
        guard var state = ChatListFiltersState.editable(entry) else { return entry }
        let visible = state.visibleFilters
        let updatedFilters = f(visible)
        if updatedFilters != visible {
            hasUpdates = state.applyVisible(updatedFilters)
        }
        state.normalize()
        return PreferencesEntry(state)
    })
    if hasUpdates {
        requestChatListFiltersSync(transaction: transaction)
    }
}

func _internal_updatedChatListFilters(postbox: Postbox, hiddenIds: Signal<Set<Int32>, NoError> = .single(Set())) -> Signal<[ChatListFilter], NoError> {
    return combineLatest(
        postbox.preferencesView(keys: [PreferencesKeys.chatListFilters]),
        hiddenIds
    )
    |> map { preferences, hiddenIds -> [ChatListFilter] in
        let filtersState = preferences.values[PreferencesKeys.chatListFilters]?.get(ChatListFiltersState.self) ?? ChatListFiltersState.default
        return filtersState.visibleFilters.filter { filter in
            if hiddenIds.contains(filter.id) {
                return false
            } else {
                return true
            }
        }
    }
    |> distinctUntilChanged
}

func _internal_updatedChatListFiltersState(postbox: Postbox) -> Signal<ChatListFiltersState, NoError> {
    return postbox.preferencesView(keys: [PreferencesKeys.chatListFilters])
    |> map { preferences -> ChatListFiltersState in
        let filtersState = preferences.values[PreferencesKeys.chatListFilters]?.get(ChatListFiltersState.self) ?? ChatListFiltersState.default
        return filtersState
    }
    |> distinctUntilChanged
}

func _internal_updatedChatListFiltersInfo(postbox: Postbox) -> Signal<(filters: [ChatListFilter], synchronized: Bool), NoError> {
    return postbox.preferencesView(keys: [PreferencesKeys.chatListFilters])
    |> map { preferences -> (filters: [ChatListFilter], synchronized: Bool) in
        let filtersState = preferences.values[PreferencesKeys.chatListFilters]?.get(ChatListFiltersState.self) ?? ChatListFiltersState.default
        return (filtersState.visibleFilters, filtersState.remoteFilters != nil)
    }
    |> distinctUntilChanged(isEqual: { lhs, rhs -> Bool in
        if lhs.filters != rhs.filters {
            return false
        }
        if lhs.synchronized != rhs.synchronized {
            return false
        }
        return true
    })
}

func _internal_currentChatListFilters(postbox: Postbox) -> Signal<[ChatListFilter], NoError> {
    return postbox.transaction { transaction -> [ChatListFilter] in
        let settings = transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)?.get(ChatListFiltersState.self) ?? ChatListFiltersState.default
        return settings.visibleFilters
    }
}

func _internal_currentChatListFilters(transaction: Transaction) -> [ChatListFilter] {
    let settings = transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)?.get(ChatListFiltersState.self) ?? ChatListFiltersState.default
    return settings.visibleFilters
}

func _internal_currentChatListFiltersState(transaction: Transaction) -> ChatListFiltersState {
    let settings = transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)?.get(ChatListFiltersState.self) ?? ChatListFiltersState.default
    return settings
}

func updateChatListFiltersState(transaction: Transaction, _ f: (ChatListFiltersState) -> ChatListFiltersState) -> ChatListFiltersState {
    var result: ChatListFiltersState?
    transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFilters, { entry in
        guard let settings = ChatListFiltersState.editable(entry) else { return entry }
        var updated = f(settings)
        updated.normalize()
        result = updated
        return PreferencesEntry(updated)
    })
    return result ?? .default
}

/// The account's folders a first launch's batch carried (M8b; the owner, 2026-11-10: "First load the folder tabs in
/// that batch"), so the chat list's folder tabs show with its first page.
struct FirstLaunchFolders {
    let filters: [ChatListFilter]
    let displayTags: Bool

    init(_ answer: Api.messages.DialogFilters) {
        switch answer {
        case let .dialogFilters(data):
            self.filters = data.filters.map(ChatListFilter.init(apiFilter:))
            self.displayTags = (data.flags & (1 << 0)) != 0
        }
    }
}

/// Stores a first launch's folders in its write's transaction, as the folders' sync stores an answer into a store that
/// never synced them (`synchronizeChatListFilters`: the server's folders, and the same as the stored base). A store
/// that synced them, or has folders of its own, is left to that sync, which merges against its base. The peers the
/// folders name are not resolved first: the folders' sync, which still runs, does it.
func storeFirstLaunchFolders(transaction: Transaction, _ folders: FirstLaunchFolders) {
    let _ = updateChatListFiltersState(transaction: transaction, { state in
        guard state.remoteFilters == nil, state.filters.isEmpty else {
            return state
        }
        var state = state
        state.filters = folders.filters
        state.remoteFilters = folders.filters
        state.displayTags = folders.displayTags
        state.remoteDisplayTags = folders.displayTags
        return state
    })
}

public struct ChatListFeaturedFilter: Codable, Equatable {
    public var title: ChatFolderTitle
    public var description: String
    public var data: ChatListFilterData
    
    fileprivate init(
        title: ChatFolderTitle,
        description: String,
        data: ChatListFilterData
    ) {
        self.title = title
        self.description = description
        self.data = data
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StringCodingKey.self)

        if let title = try container.decodeIfPresent(ChatFolderTitle.self, forKey: "titleWithEntities") {
            self.title = title
        } else {
            self.title = ChatFolderTitle(text: try container.decode(String.self, forKey: "title"), entities: [], enableAnimations: true)
        }
        self.description = try container.decode(String.self, forKey: "description")
        self.data = ChatListFilterData(
            isShared: false,
            hasSharedLinks: false,
            categories: ChatListFilterPeerCategories(rawValue: try container.decode(Int32.self, forKey: "categories")),
            excludeMuted: (try container.decode(Int32.self, forKey: "excludeMuted")) != 0,
            excludeRead: (try container.decode(Int32.self, forKey: "excludeRead")) != 0,
            excludeArchived: (try container.decode(Int32.self, forKey: "excludeArchived")) != 0,
            includePeers: ChatListFilterIncludePeers(
                peers: (try container.decode([Int64].self, forKey: ("includePeers"))).map(PeerId.init),
                pinnedPeers: (try container.decode([Int64].self, forKey: ("pinnedPeers"))).map(PeerId.init)
            ),
            excludePeers: (try container.decode([Int64].self, forKey: ("excludePeers"))).map(PeerId.init),
            color: nil
        )
    }
    
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)

        try container.encode(self.title, forKey: "titleWithEntities")
        try container.encode(self.description, forKey: "description")
        try container.encode(self.data.categories.rawValue, forKey: "categories")
        try container.encode((self.data.excludeMuted ? 1 : 0) as Int32, forKey: "excludeMuted")
        try container.encode((self.data.excludeRead ? 1 : 0) as Int32, forKey: "excludeRead")
        try container.encode((self.data.excludeArchived ? 1 : 0) as Int32, forKey: "excludeArchived")
        try container.encode(self.data.includePeers.peers.map { $0.toInt64() }, forKey: "includePeers")
        try container.encode(self.data.includePeers.pinnedPeers.map { $0.toInt64() }, forKey: "pinnedPeers")
        try container.encode(self.data.excludePeers.map { $0.toInt64() }, forKey: "excludePeers")
    }
}

public struct ChatListFiltersFeaturedState: Codable, Equatable {
    public var filters: [ChatListFeaturedFilter]
    public var isSeen: Bool
    
    fileprivate init(filters: [ChatListFeaturedFilter], isSeen: Bool) {
        self.filters = filters
        self.isSeen = isSeen
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StringCodingKey.self)

        self.filters = try container.decode([ChatListFeaturedFilter].self, forKey: "filters")
        self.isSeen = (try container.decode(Int32.self, forKey: "isSeen")) != 0
    }
    
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)

        try container.encode(self.filters, forKey: "filters")
        try container.encode((self.isSeen ? 1 : 0) as Int32, forKey: "isSeen")
    }
}

func _internal_markChatListFeaturedFiltersAsSeen(postbox: Postbox) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Void in
        transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFiltersFeaturedState, { entry in
            guard var state = entry?.get(ChatListFiltersFeaturedState.self) else {
                return entry
            }
            state.isSeen = true
            return PreferencesEntry(state)
        })
    }
    |> ignoreValues
}

func _internal_unmarkChatListFeaturedFiltersAsSeen(transaction: Transaction) {
    transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFiltersFeaturedState, { entry in
        guard var state = entry?.get(ChatListFiltersFeaturedState.self) else {
            return entry
        }
        state.isSeen = false
        return PreferencesEntry(state)
    })
}

/// The suggested folders as the featured state's list, whether they were seen kept.
private func storeChatListFeaturedFilters(transaction: Transaction, result: [Api.DialogFilterSuggested]) {
    transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFiltersFeaturedState, { entry in
        var state = entry?.get(ChatListFiltersFeaturedState.self) ?? ChatListFiltersFeaturedState(filters: [], isSeen: false)
        state.filters = result.compactMap { item -> ChatListFeaturedFilter? in
            switch item {
            case let .dialogFilterSuggested(dialogFilterSuggestedData):
                let (filter, description) = (dialogFilterSuggestedData.filter, dialogFilterSuggestedData.description)
                let parsedFilter = ChatListFilter(apiFilter: filter)
                if case let .filter(_, title, _, data) = parsedFilter {
                    return ChatListFeaturedFilter(title: title, description: description, data: data)
                } else {
                    return nil
                }
            }
        }
        return PreferencesEntry(state)
    })
}

func _internal_updateChatListFeaturedFilters(postbox: Postbox, network: Network) -> Signal<Never, NoError> {
    return network.request(Api.functions.messages.getSuggestedDialogFilters())
    |> `catch` { _ -> Signal<[Api.DialogFilterSuggested], NoError> in
        return .single([])
    }
    |> mapToSignal { result -> Signal<Never, NoError> in
        return postbox.transaction { transaction -> Void in
            storeChatListFeaturedFilters(transaction: transaction, result: result)
        }
        |> ignoreValues
    }
}

/// One refresh of the suggested folders (launch sync time, Part 4b): `messages.getSuggestedDialogFilters`, stored, then
/// the outcome. Unlike the old path's fetch, an error writes nothing (it stored an empty list).
func synchronizeSuggestedChatListFiltersOnce(postbox: Postbox, network: Network) -> Signal<RefreshOutcome, NoError> {
    return refreshAnswer(network.request(Api.functions.messages.getSuggestedDialogFilters()))
    |> mapToSignal { answer -> Signal<RefreshOutcome, NoError> in
        switch answer {
        case let .error(error):
            return .single(refreshOutcome(failure: error))
        case let .value(result):
            return postbox.transaction { transaction -> RefreshOutcome in
                storeChatListFeaturedFilters(transaction: transaction, result: result)
                return .answered(nextMillis: nil)
            }
        }
    }
}

private enum SynchronizeChatListFiltersOperationContentType: Int32 {
    case sync
}

private enum SynchronizeChatListFiltersOperationContent: PostboxCoding {
    case sync
    
    public init(decoder: PostboxDecoder) {
        switch decoder.decodeInt32ForKey("r", orElse: 0) {
        case SynchronizeChatListFiltersOperationContentType.sync.rawValue:
            self = .sync
        default:
            //assertionFailure()
            self = .sync
        }
    }
    
    public func encode(_ encoder: PostboxEncoder) {
        switch self {
        case .sync:
            encoder.encodeInt32(SynchronizeChatListFiltersOperationContentType.sync.rawValue, forKey: "r")
        }
    }
}

final class SynchronizeChatListFiltersOperation: PostboxCoding {
    fileprivate let content: SynchronizeChatListFiltersOperationContent
    /// A pull (the loop's start, the state replay asking for one): the server's folders fetched, no local edit to push;
    /// the priority hold keeps it while a catch-up runs (launch sync time, Part 4c). Stored under `pl` only when true, so
    /// an edit's entry is encoded as before and every entry an older build wrote reads as an edit.
    let isPull: Bool
    
    fileprivate init(content: SynchronizeChatListFiltersOperationContent, isPull: Bool = false) {
        self.content = content
        self.isPull = isPull
    }
    
    init(decoder: PostboxDecoder) {
        self.content = decoder.decodeObjectForKey("c", decoder: { SynchronizeChatListFiltersOperationContent(decoder: $0) }) as! SynchronizeChatListFiltersOperationContent
        self.isPull = decoder.decodeOptionalInt32ForKey("pl") == 1
    }
    
    func encode(_ encoder: PostboxEncoder) {
        encoder.encodeObject(self.content, forKey: "c")
        if self.isPull {
            encoder.encodeInt32(1, forKey: "pl")
        }
    }
}


private final class ManagedSynchronizeChatListFiltersOperationsHelper {
    var operationDisposables: [Int32: Disposable] = [:]
    
    func update(_ entries: [PeerMergedOperationLogEntry]) -> (disposeOperations: [Disposable], beginOperations: [(PeerMergedOperationLogEntry, MetaDisposable)]) {
        var disposeOperations: [Disposable] = []
        var beginOperations: [(PeerMergedOperationLogEntry, MetaDisposable)] = []
        
        var hasRunningOperationForPeerId = Set<PeerId>()
        var validMergedIndices = Set<Int32>()
        for entry in entries {
            if !hasRunningOperationForPeerId.contains(entry.peerId) {
                hasRunningOperationForPeerId.insert(entry.peerId)
                validMergedIndices.insert(entry.mergedIndex)
                
                if self.operationDisposables[entry.mergedIndex] == nil {
                    let disposable = MetaDisposable()
                    beginOperations.append((entry, disposable))
                    self.operationDisposables[entry.mergedIndex] = disposable
                }
            }
        }
        
        var removeMergedIndices: [Int32] = []
        for (mergedIndex, disposable) in self.operationDisposables {
            if !validMergedIndices.contains(mergedIndex) {
                removeMergedIndices.append(mergedIndex)
                disposeOperations.append(disposable)
            }
        }
        
        for mergedIndex in removeMergedIndices {
            self.operationDisposables.removeValue(forKey: mergedIndex)
        }
        
        return (disposeOperations, beginOperations)
    }
    
    func reset() -> [Disposable] {
        let disposables = Array(self.operationDisposables.values)
        self.operationDisposables.removeAll()
        return disposables
    }
}

private func withTakenOperation(postbox: Postbox, peerId: PeerId, tag: PeerOperationLogTag, tagLocalIndex: Int32, _ f: @escaping (Transaction, PeerMergedOperationLogEntry?) -> Signal<Never, NoError>) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Signal<Never, NoError> in
        var result: PeerMergedOperationLogEntry?
        transaction.operationLogUpdateEntry(peerId: peerId, tag: tag, tagLocalIndex: tagLocalIndex, { entry in
            if let entry = entry, let _ = entry.mergedIndex, entry.contents is SynchronizeChatListFiltersOperation  {
                result = entry.mergedEntry!
                return PeerOperationLogEntryUpdate(mergedIndex: .none, contents: .none)
            } else {
                return PeerOperationLogEntryUpdate(mergedIndex: .none, contents: .none)
            }
        })
        
        return f(transaction, result)
    }
    |> switchToLatest
}

/// Asks for a folders sync. `isPull`: a fetch of the server's folders with no local edit behind it (the loop's start,
/// the state replay's request); an edit's sync replacing a stored pull makes the one entry an edit, and a pull replacing a
/// stored edit leaves it one (launch sync time, Part 4c: the priority hold keeps only a pull).
func requestChatListFiltersSync(transaction: Transaction, isPull: Bool = false) {
    let tag: PeerOperationLogTag = OperationLogTags.SynchronizeChatListFilters
    let peerId = PeerId(0)
    
    var topOperation: (SynchronizeChatListFiltersOperation, Int32)?
    transaction.operationLogEnumerateEntries(peerId: peerId, tag: tag, { entry in
        if let operation = entry.contents as? SynchronizeChatListFiltersOperation {
            topOperation = (operation, entry.tagLocalIndex)
        }
        return false
    })
    
    var keepsAnEdit = false
    if let (topOperation, topLocalIndex) = topOperation, case .sync = topOperation.content {
        keepsAnEdit = !topOperation.isPull
        let _ = transaction.operationLogRemoveEntry(peerId: peerId, tag: tag, tagLocalIndex: topLocalIndex)
    }
    
    transaction.operationLogAddEntry(peerId: peerId, tag: tag, tagLocalIndex: .automatic, tagMergedIndex: .automatic, contents: SynchronizeChatListFiltersOperation(content: .sync, isPull: isPull && !keepsAnEdit))
}

func _internal_chatListFiltersAreSynced(postbox: Postbox) -> Signal<Bool, NoError> {
    return postbox.mergedOperationLogView(tag: OperationLogTags.SynchronizeChatListFilters, limit: 1)
    |> map { view -> Bool in
        return view.entries.isEmpty
    }
    |> distinctUntilChanged
}

/// On the core path (`stateManager` with the Lean sync core on) the entries go to the outbox's machine, one slot merged
/// against the stored base (M6b); otherwise each runs here.
func managedChatListFilters(postbox: Postbox, network: Network, accountPeerId: PeerId, stateManager: AccountStateManager? = nil) -> Signal<Void, NoError> {
    if let stateManager, stateManager.usesLeanSyncCore {
        return Signal { _ in
            // The suggested folders are the refresh machine's on the core path (`synchronizeSuggestedChatListFiltersOnce`;
            // the main app's `AccountTaskManager` hands the machine its environment and starts this loop).
            let _ = postbox.transaction({ transaction in
                requestChatListFiltersSync(transaction: transaction, isPull: true)
            }).start()
            let disposable = syncCoreOutboxLoop(postbox: postbox, stateManager: stateManager, tag: .chatListFilters, runner: SyncCoreOutboxRunner(pick: .oldest, isPull: { contents in
                return (contents as? SynchronizeChatListFiltersOperation)?.isPull == true
            }, run: { transaction, entries, _, attempt in
                guard let operation = entries.first?.contents as? SynchronizeChatListFiltersOperation else {
                    return .complete()
                }
                return synchronizeChatListFilters(transaction: transaction, accountPeerId: accountPeerId, postbox: postbox, network: network, operation: operation, once: attempt)
                |> map { _ -> Void in
                }
            })).start()
            return ActionDisposable {
                disposable.dispose()
            }
        }
    }
    return Signal { _ in
        let updateFeaturedDisposable = _internal_updateChatListFeaturedFilters(postbox: postbox, network: network).start()
        let _ = postbox.transaction({ transaction in
            requestChatListFiltersSync(transaction: transaction, isPull: true)
        }).start()
        
        let tag: PeerOperationLogTag = OperationLogTags.SynchronizeChatListFilters
        
        let helper = Atomic<ManagedSynchronizeChatListFiltersOperationsHelper>(value: ManagedSynchronizeChatListFiltersOperationsHelper())
        
        let disposable = postbox.mergedOperationLogView(tag: tag, limit: 10).start(next: { view in
            let (disposeOperations, beginOperations) = helper.with { helper -> (disposeOperations: [Disposable], beginOperations: [(PeerMergedOperationLogEntry, MetaDisposable)]) in
                return helper.update(view.entries)
            }
            
            for disposable in disposeOperations {
                disposable.dispose()
            }
            
            for (entry, disposable) in beginOperations {
                let signal = withTakenOperation(postbox: postbox, peerId: entry.peerId, tag: tag, tagLocalIndex: entry.tagLocalIndex, { transaction, entry -> Signal<Never, NoError> in
                    if let entry = entry {
                        if let operation = entry.contents as? SynchronizeChatListFiltersOperation {
                            return synchronizeChatListFilters(transaction: transaction, accountPeerId: accountPeerId, postbox: postbox, network: network, operation: operation)
                        } else {
                            assertionFailure()
                        }
                    }
                    return .complete()
                })
                |> then(
                    postbox.transaction { transaction -> Void in
                    let _ = transaction.operationLogRemoveEntry(peerId: entry.peerId, tag: tag, tagLocalIndex: entry.tagLocalIndex)
                    }
                    |> ignoreValues
                )
                
                disposable.set(signal.start())
            }
        })
        
        return ActionDisposable {
            updateFeaturedDisposable.dispose()
            
            let disposables = helper.with { helper -> [Disposable] in
                return helper.reset()
            }
            for disposable in disposables {
                disposable.dispose()
            }
            disposable.dispose()
        }
    }
}

func synchronizeChatListFilters(transaction: Transaction, accountPeerId: PeerId, postbox: Postbox, network: Network, operation: SynchronizeChatListFiltersOperation, once: SyncCoreOutboxAttempt? = nil) -> Signal<Never, NoError> {
    switch operation.content {
    case .sync:
        let settings = transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)?.get(ChatListFiltersState.self) ?? ChatListFiltersState.default
        let localFilters = settings.filters
        let locallyKnownRemoteFilters = settings.remoteFilters ?? []
        let localDisplayTags = settings.displayTags
        let locallyKnownRemoteDisplayTags = settings.remoteDisplayTags ?? false
        
        return requestChatListFilters(accountPeerId: accountPeerId, postbox: postbox, network: network, once: once)
        |> `catch` { _ -> Signal<([ChatListFilter], Bool), NoError> in
            return .complete()
        }
        |> mapToSignal { remoteFilters, remoteTagsEnabled -> Signal<Never, NoError> in
            if localFilters == locallyKnownRemoteFilters && localDisplayTags == locallyKnownRemoteDisplayTags {
                return postbox.transaction { transaction -> Void in
                    let _ = updateChatListFiltersState(transaction: transaction, { state in
                        var state = state
                        let currentFilters = state.filters
                        let serverFilters = remoteFilters.map { remoteFilter in
                            return remoteFilter.withLocalOnlyPeers(from: currentFilters.first(where: { $0.id == remoteFilter.id }))
                        }
                        state.filters = chatListFiltersMergedOntoCurrent(current: currentFilters, read: localFilters, merged: serverFilters)
                        state.remoteFilters = serverFilters
                        state.displayTags = remoteTagsEnabled
                        state.remoteDisplayTags = state.displayTags
                        return state
                    })
                }
                |> ignoreValues
            }
            
            let locallyKnownRemoteFilterIds = locallyKnownRemoteFilters.map { $0.id }
            
            let remoteFilterIds = remoteFilters.map { $0.id }
            let remotelyAddedFilters = Set(remoteFilterIds).subtracting(Set(locallyKnownRemoteFilterIds))
            let remotelyRemovedFilters = Set(Set(locallyKnownRemoteFilterIds)).subtracting(remoteFilterIds)
            
            var mergedFilters = localFilters
            
            for id in remotelyRemovedFilters {
                mergedFilters.removeAll(where: { $0.id == id })
            }
            
            for id in remotelyAddedFilters {
                if let filter = remoteFilters.first(where: { $0.id == id }) {
                    if let index = mergedFilters.firstIndex(where: { $0.id == id }) {
                        mergedFilters[index] = filter.withLocalOnlyPeers(from: mergedFilters[index])
                    } else {
                        mergedFilters.append(filter)
                    }
                }
            }

            // A three-way merge against the stored base (the truth server's chat folders, finding A; owner, 2026-11-04:
            // "Three-way merge (Recommended)"): a folder the app did not change (its copy is the base's) takes the
            // server's, and the order is the app's only when the app reordered, otherwise the server's, the folders only
            // the app has after it. The app reordered when its order is not the base's (of the folders it still has)
            // followed by the folders it made, which a new folder is appended as. Merged against the server alone, a
            // sync of any local change sent the app's stale copy of every folder and order changed elsewhere.
            for index in mergedFilters.indices {
                let filter = mergedFilters[index]
                if let base = locallyKnownRemoteFilters.first(where: { $0.id == filter.id }), base == filter, let remote = remoteFilters.first(where: { $0.id == filter.id }) {
                    mergedFilters[index] = remote.withLocalOnlyPeers(from: filter)
                }
            }
            let localFilterIds = localFilters.map { $0.id }
            let reorderedLocally = localFilterIds != locallyKnownRemoteFilterIds.filter { localFilterIds.contains($0) } + localFilterIds.filter { !locallyKnownRemoteFilterIds.contains($0) }
            if !reorderedLocally {
                let remotePosition: (ChatListFilter) -> Int? = { filter in
                    return remoteFilterIds.firstIndex(of: filter.id)
                }
                let onServer = mergedFilters.filter { remotePosition($0) != nil }.sorted(by: { remotePosition($0)! < remotePosition($1)! })
                mergedFilters = onServer + mergedFilters.filter { remotePosition($0) == nil }
            }

            let mergedFilterIds = mergedFilters.map { $0.id }
            
            // What the server has once the calls below have run: only the calls that succeeded move the stored base
            // (`remoteFilters`, `remoteDisplayTags`), so a failed change is sent again by the next sync (M6's O-4: the
            // base was set to the merged result whatever the calls answered, and the change was never retried).
            let succeededDeletions = Atomic<Set<Int32>>(value: Set())
            let succeededUpdates = Atomic<Set<Int32>>(value: Set())
            let reorderSucceeded = Atomic<Bool>(value: false)
            let tagsSucceeded = Atomic<Bool>(value: false)
            var deletedIds = Set<Int32>()
            var updatedIds = Set<Int32>()
            
            // Each answered call moves the stored base at once (the truth server's chat folders, finding K; owner,
            // 2026-11-04: "Store per answer (Recommended)"), so an app killed before the sync's end still knows what the
            // server holds; the last transaction below stores the same base, computed from every answer, as before. The
            // base moved only there, so a kill in between lost every answered call (a folder deleted elsewhere
            // meanwhile was then sent again as new, a local deletion undone).
            let storeAnswered: (@escaping (inout ChatListFiltersState) -> Void) -> Signal<Never, NoError> = { f in
                return postbox.transaction { transaction -> Void in
                    let _ = updateChatListFiltersState(transaction: transaction, { state in
                        var state = state
                        f(&state)
                        return state
                    })
                }
                |> ignoreValues
            }
            
            var deleteSignals: Signal<Never, NoError> = .complete()
            for filter in remoteFilters {
                if !mergedFilterIds.contains(where: { $0 == filter.id }) {
                    let id = filter.id
                    deletedIds.insert(id)
                    deleteSignals = deleteSignals
                    |> then(
                        _internal_requestUpdateChatListFilter(postbox: postbox, network: network, id: filter.id, filter: nil, retryingTransientErrors: true, once: once)
                        |> afterCompleted {
                            let _ = succeededDeletions.modify { $0.union([id]) }
                        }
                        |> then(storeAnswered({ state in
                            state.remoteFilters = (state.remoteFilters ?? []).filter { $0.id != id }
                        }) |> castError(RequestUpdateChatListFilterError.self))
                        |> `catch` { _ -> Signal<Never, NoError> in
                            return .complete()
                        }
                        |> ignoreValues
                    )
                }
            }
            
            var addSignals: Signal<Never, NoError> = .complete()
            for filter in mergedFilters {
                let updated: Bool
                if let index = remoteFilters.firstIndex(where: { $0.id == filter.id }) {
                    updated = remoteFilters[index].withLocalOnlyPeers(from: filter) != filter
                } else {
                    updated = true
                }
                if updated {
                    let id = filter.id
                    updatedIds.insert(id)
                    addSignals = addSignals
                    |> then(
                        _internal_requestUpdateChatListFilter(postbox: postbox, network: network, id: filter.id, filter: filter, retryingTransientErrors: true, once: once)
                        |> afterCompleted {
                            let _ = succeededUpdates.modify { $0.union([id]) }
                        }
                        |> then(storeAnswered({ state in
                            var base = state.remoteFilters ?? []
                            if let index = base.firstIndex(where: { $0.id == id }) {
                                base[index] = filter
                            } else {
                                base.append(filter)
                            }
                            state.remoteFilters = base
                        }) |> castError(RequestUpdateChatListFilterError.self))
                        |> `catch` { _ -> Signal<Never, NoError> in
                            return .complete()
                        }
                        |> ignoreValues
                    )
                }
            }
            
            let reorderFilters: Signal<Never, NoError>
            let reorderNeeded = mergedFilterIds != remoteFilterIds
            if reorderNeeded {
                reorderFilters = requestRetryingTransientErrors(network.request(Api.functions.messages.updateDialogFiltersOrder(order: mergedFilters.map { $0.id })), once: once, logTag: "SynchronizeChatListFilters", describe: { "messages.updateDialogFiltersOrder" })
                |> ignoreValues
                |> afterCompleted {
                    let _ = reorderSucceeded.swap(true)
                }
                |> `catch` { _ -> Signal<Never, NoError> in
                    return .complete()
                }
                |> then(deferred { () -> Signal<Never, NoError> in
                    guard reorderSucceeded.with({ $0 }) else {
                        return .complete()
                    }
                    return storeAnswered({ state in
                        let position: (ChatListFilter) -> Int = { filter in
                            return mergedFilterIds.firstIndex(of: filter.id) ?? mergedFilterIds.count
                        }
                        state.remoteFilters = (state.remoteFilters ?? []).enumerated().sorted(by: { lhs, rhs in
                            let lhsPosition = position(lhs.element)
                            let rhsPosition = position(rhs.element)
                            if lhsPosition != rhsPosition {
                                return lhsPosition < rhsPosition
                            }
                            return lhs.offset < rhs.offset
                        }).map { $0.element }
                    })
                })
            } else {
                reorderFilters = .complete()
            }
            
            let updateTagsEnabled: Signal<Never, NoError>
            let tagsNeeded = localDisplayTags != remoteTagsEnabled
            if tagsNeeded {
                updateTagsEnabled = requestRetryingTransientErrors(network.request(Api.functions.messages.toggleDialogFilterTags(enabled: localDisplayTags ? .boolTrue : .boolFalse)), once: once, logTag: "SynchronizeChatListFilters", describe: { "messages.toggleDialogFilterTags" })
                |> ignoreValues
                |> afterCompleted {
                    let _ = tagsSucceeded.swap(true)
                }
                |> `catch` { _ -> Signal<Never, NoError> in
                    return .complete()
                }
            } else {
                updateTagsEnabled = .complete()
            }
            
            // The answer itself moves the base at once (core seed 70 again; owner, 2026-11-04: "Store at answer
            // (Recommended)"): every folder the merge keeps as the server has it takes the server's copy, a folder the
            // server no longer has and the merge drops leaves it, and the base takes the server's order when the merge
            // keeps it. They reached the base only in the last write, so a kill before it left a stale copy, and a later
            // change back to that copy read as no change.
            // The local folders move with it (the merge applied onto them, as the last write does), so a sync stopped
            // after this write leaves the two agreeing: the base alone moved made a folder made elsewhere read as
            // deleted here, and one deleted elsewhere as made here, by the next sync.
            let storeAtAnswer = storeAnswered({ state in
                state.filters = chatListFiltersMergedOntoCurrent(current: state.filters, read: localFilters, merged: mergedFilters)
                var base = state.remoteFilters ?? []
                for remoteFilter in remoteFilters {
                    guard let merged = mergedFilters.first(where: { $0.id == remoteFilter.id }), remoteFilter.withLocalOnlyPeers(from: merged) == merged else {
                        continue
                    }
                    if let index = base.firstIndex(where: { $0.id == remoteFilter.id }) {
                        base[index] = merged
                    } else {
                        base.append(merged)
                    }
                }
                base.removeAll(where: { filter in !remoteFilterIds.contains(filter.id) && !mergedFilterIds.contains(filter.id) })
                if !reorderedLocally {
                    let position: (ChatListFilter) -> Int = { filter in
                        return remoteFilterIds.firstIndex(of: filter.id) ?? remoteFilterIds.count
                    }
                    base = base.enumerated().sorted(by: { lhs, rhs in
                        let lhsPosition = position(lhs.element)
                        let rhsPosition = position(rhs.element)
                        if lhsPosition != rhsPosition {
                            return lhsPosition < rhsPosition
                        }
                        return lhs.offset < rhs.offset
                    }).map { $0.element }
                }
                state.remoteFilters = base
            })
            
            return storeAtAnswer
            |> then(
                deleteSignals
            )
            |> then(
                addSignals
            )
            |> then(
                reorderFilters
            )
            |> then(
                updateTagsEnabled
            )
            |> then(
                postbox.transaction { transaction -> Void in
                    let _ = updateChatListFiltersState(transaction: transaction, { state in
                        var state = state
                        state.filters = chatListFiltersMergedOntoCurrent(current: state.filters, read: localFilters, merged: mergedFilters)
                        state.remoteFilters = chatListFiltersKnownToServer(
                            remoteFilters: remoteFilters,
                            mergedFilters: mergedFilters,
                            deletedIds: deletedIds,
                            succeededDeletions: succeededDeletions.with { $0 },
                            updatedIds: updatedIds,
                            succeededUpdates: succeededUpdates.with { $0 },
                            reordered: !reorderNeeded || reorderSucceeded.with { $0 }
                        )
                        if !tagsNeeded || tagsSucceeded.with({ $0 }) {
                            state.remoteDisplayTags = state.displayTags
                        } else {
                            state.remoteDisplayTags = remoteTagsEnabled
                        }
                        return state
                    })
                }
                |> ignoreValues
            )
        }
    }
}

/// The folders the sync stores: its merge (`merged`, made from the local folders it read, `read`) applied onto the local
/// folders as they are now (`current`), so a change the app made while the sync was out is kept, and the sync it queued
/// sends it (the truth server's chat folders, core seed 70; owner, 2026-11-04: "Merge onto current (Recommended)"). A
/// folder unchanged since the read takes the merge's (and is gone if the merge dropped it: a deletion wins); one changed
/// or made since keeps the app's; one deleted since stays deleted; the order is the merge's unless the app added,
/// deleted or reordered folders since, then the app's, the merge's new folders after it. The sync stored its merge over
/// the change, and the queued sync found nothing to send.
func chatListFiltersMergedOntoCurrent(current: [ChatListFilter], read: [ChatListFilter], merged: [ChatListFilter]) -> [ChatListFilter] {
    if current == read {
        return merged
    }
    let currentIds = current.map { $0.id }
    let readIds = read.map { $0.id }
    let sequence: [Int32]
    if currentIds != readIds {
        sequence = currentIds + merged.map { $0.id }.filter { !currentIds.contains($0) && !readIds.contains($0) }
    } else {
        sequence = merged.map { $0.id }
    }
    var result: [ChatListFilter] = []
    for id in sequence {
        let currentFilter = current.first(where: { $0.id == id })
        let readFilter = read.first(where: { $0.id == id })
        let mergedFilter = merged.first(where: { $0.id == id })
        if let currentFilter {
            if let readFilter {
                if readFilter == currentFilter {
                    if let mergedFilter {
                        result.append(mergedFilter)
                    }
                } else if mergedFilter != nil {
                    result.append(currentFilter)
                }
            } else {
                result.append(currentFilter)
            }
        } else if readFilter == nil, let mergedFilter {
            result.append(mergedFilter)
        }
    }
    return result
}

/// The server's folders after a sync sent `deletedIds` (deletions), `updatedIds` (updates and additions) and, when
/// needed, a reorder to `mergedFilters`, of which only the `succeeded…` ones (and the reorder when `reordered`) were
/// answered: the stored base of the next sync's three-way merge (M6's O-4). With every call answered it is
/// `mergedFilters`, as before; otherwise a failed deletion keeps the server's folder, a failed update keeps the server's
/// version (a failed addition leaves the folder out), and a failed reorder keeps the server's order, so the next sync
/// finds the difference and sends it again.
func chatListFiltersKnownToServer(remoteFilters: [ChatListFilter], mergedFilters: [ChatListFilter], deletedIds: Set<Int32>, succeededDeletions: Set<Int32>, updatedIds: Set<Int32>, succeededUpdates: Set<Int32>, reordered: Bool) -> [ChatListFilter] {
    if deletedIds.isSubset(of: succeededDeletions) && updatedIds.isSubset(of: succeededUpdates) && reordered {
        return mergedFilters
    }
    var result: [ChatListFilter] = []
    for remoteFilter in remoteFilters {
        if deletedIds.contains(remoteFilter.id) {
            if !succeededDeletions.contains(remoteFilter.id) {
                result.append(remoteFilter)
            }
        } else if let mergedFilter = mergedFilters.first(where: { $0.id == remoteFilter.id }), !updatedIds.contains(remoteFilter.id) || succeededUpdates.contains(remoteFilter.id) {
            result.append(mergedFilter)
        } else {
            result.append(remoteFilter)
        }
    }
    for mergedFilter in mergedFilters {
        if !remoteFilters.contains(where: { $0.id == mergedFilter.id }) && succeededUpdates.contains(mergedFilter.id) {
            result.append(mergedFilter)
        }
    }
    if reordered {
        let mergedFilterIds = mergedFilters.map { $0.id }
        let position: (ChatListFilter) -> Int = { filter in
            return mergedFilterIds.firstIndex(of: filter.id) ?? mergedFilterIds.count
        }
        result = result.enumerated().sorted(by: { lhs, rhs in
            let lhsPosition = position(lhs.element)
            let rhsPosition = position(rhs.element)
            if lhsPosition != rhsPosition {
                return lhsPosition < rhsPosition
            }
            return lhs.offset < rhs.offset
        }).map { $0.element }
    }
    return result
}
