import Foundation

public struct JerkgramObservedProfileSnapshotV11G: Codable, Equatable {
    public let observedAt: Int64
    public let displayName: String
    public let username: String?
    public let about: String?
    public let avatarResourceId: String?
    public let emojiStatus: String

    public init(observedAt: Int64, displayName: String, username: String?, about: String?, avatarResourceId: String?, emojiStatus: String) {
        self.observedAt = observedAt
        self.displayName = displayName
        self.username = username
        self.about = about
        self.avatarResourceId = avatarResourceId
        self.emojiStatus = emojiStatus
    }
}

public struct JerkgramObservedProfileHistoryV11G: Codable {
    public var current: JerkgramObservedProfileSnapshotV11G
    public var events: [JerkgramObservedProfileSnapshotV11G]

    public init(current: JerkgramObservedProfileSnapshotV11G, events: [JerkgramObservedProfileSnapshotV11G]) {
        self.current = current
        self.events = events
    }
}

public struct JerkgramPersonalChannelObservationV11G: Codable, Equatable {
    public let observedAt: Int64
    public let channelPeerId: Int64?
    public let title: String?
    public let username: String?
    public let link: String?
    public let subscriberCount: Int?
    public let topMessageId: Int32?

    public init(observedAt: Int64, channelPeerId: Int64?, title: String?, username: String?, link: String?, subscriberCount: Int?, topMessageId: Int32?) {
        self.observedAt = observedAt
        self.channelPeerId = channelPeerId
        self.title = title
        self.username = username
        self.link = link
        self.subscriberCount = subscriberCount
        self.topMessageId = topMessageId
    }
}

public struct JerkgramPersonalChannelHistoryV11G: Codable {
    public var current: JerkgramPersonalChannelObservationV11G
    public var events: [JerkgramPersonalChannelObservationV11G]

    public init(current: JerkgramPersonalChannelObservationV11G, events: [JerkgramPersonalChannelObservationV11G]) {
        self.current = current
        self.events = events
    }
}

// Legacy records are still decoded for archive transfer and explicit cleanup.
public struct JerkgramPresenceHistoryEvent: Codable, Equatable {
    public var eventId: String?
    public let observedAt: Int64
    public let status: String
    public let until: Int32?
    public let lastActivity: Int32
    public let isHidden: Bool
}

public struct JerkgramGiftVisibilityEvent: Codable, Equatable {
    public let observedAt: Int64
    public let savedToProfile: Bool

    public init(observedAt: Int64, savedToProfile: Bool) {
        self.observedAt = observedAt
        self.savedToProfile = savedToProfile
    }
}

public struct JerkgramGiftHistoryEntry: Codable, Equatable {
    public var key: String
    public var firstObservedAt: Int64
    public var lastObservedAt: Int64
    public var lastSeenVisibleAt: Int64?
    public var missingSince: Int64?
    public var giftDate: Int32
    public var giftId: Int64
    public var uniqueId: Int64?
    public var title: String
    public var slug: String?
    public var number: Int32?
    public var fromPeerId: Int64?
    public var fromPeerTitle: String?
    public var fromPeerUsername: String?
    public var text: String?
    public var nameHidden: Bool
    public var savedToProfile: Bool
    public var modelName: String?
    public var patternName: String?
    public var backdropName: String?
    public var originalSenderPeerId: Int64?
    public var originalRecipientPeerId: Int64?
    public var originalDate: Int32?
    public var originalText: String?
    public var lastFilterRawValue: Int32
    public var visibilityHistory: [JerkgramGiftVisibilityEvent]
}
