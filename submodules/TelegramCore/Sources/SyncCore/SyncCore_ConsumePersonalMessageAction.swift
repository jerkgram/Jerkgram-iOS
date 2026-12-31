import Foundation
import Postbox

public final class ConsumePersonalMessageAction: PendingMessageActionData {
    public init() {
    }
    
    public init(decoder: PostboxDecoder) {
    }
    
    public func encode(_ encoder: PostboxEncoder) {
    }
    
    public func isEqual(to: PendingMessageActionData) -> Bool {
        if let _ = to as? ConsumePersonalMessageAction {
            return true
        } else {
            return false
        }
    }
}

public final class ReadReactionAction: PendingMessageActionData {
    // The row may already have been replaced by a push or a history fill
    // while this action is waiting. Its current seen bits are not proof
    // of which events triggered this specific read.
    let readEvents: [ReactionsMessageAttribute.RecentPeer]
    let exceededLimit: Bool
    static let eventLimit = 256

    public init(reading attribute: ReactionsMessageAttribute? = nil, merging previous: ReadReactionAction? = nil, afterReadAll: Bool = false) {
        var events = previous?.readEvents ?? []
        guard let attribute, !attribute.isTags, previous?.exceededLimit != true else {
            self.readEvents = events
            self.exceededLimit = previous?.exceededLimit ?? false
            return
        }
        var known = Set(events)
        for var event in attribute.recentPeers where (event.isUnseen || afterReadAll) && (event.timestamp ?? 0) > 0 {
            event.isUnseen = true
            guard known.insert(event).inserted else { continue }
            if events.count == Self.eventLimit {
                self.readEvents = []
                self.exceededLimit = true
                return
            }
            events.append(event)
        }
        self.readEvents = events
        self.exceededLimit = false
    }

    public init(decoder: PostboxDecoder) {
        // Actions queued by older builds and poll-only reads carry no
        // event identities. Do not guess from the current message.
        let events: [ReactionsMessageAttribute.RecentPeer] = decoder.decodeObjectArrayWithDecoderForKey("re")
        self.exceededLimit = events.count > Self.eventLimit || decoder.decodeBoolForKey("overflow", orElse: false)
        self.readEvents = self.exceededLimit ? [] : events
    }

    public func encode(_ encoder: PostboxEncoder) {
        if !self.readEvents.isEmpty {
            encoder.encodeObjectArray(self.readEvents, forKey: "re")
        }
        if self.exceededLimit {
            encoder.encodeBool(true, forKey: "overflow")
        }
    }

    public func isEqual(to: PendingMessageActionData) -> Bool {
        guard let other = to as? ReadReactionAction else { return false }
        return other.exceededLimit == self.exceededLimit && other.readEvents == self.readEvents
    }
}
