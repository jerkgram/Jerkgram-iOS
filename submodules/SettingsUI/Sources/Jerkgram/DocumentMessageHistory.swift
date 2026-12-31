import Foundation
import CryptoKit
import TelegramCore

/// A portable event is never a Telegram Message. In particular it cannot grant
/// access to a peer, recreate a media reference, or take the place of a live row.
final class DocumentMessageHistory {
    struct Event: Codable, Equatable {
        struct Payload: Codable, Equatable {
            let text: String?
            let previousText: String?
            var mediaKind: String?
            var mediaRelativePath: String?
            var mediaByteCount: Int64?
            let metadata: [String: String]
        }
        let schemaVersion: Int
        let accountPeerId: Int64
        let chatPeerId: Int64
        let eventId: String
        let sequence: Int64
        let kind: String
        let senderPeerId: Int64?
        let messageNamespace: Int32?
        let messageId: Int32?
        let observedAtMs: Int64
        let payload: Payload
    }

    private struct Identity: Encodable {
        let owner: Int64
        let chat: Int64
        let namespace: Int32
        let message: Int32
        let sender: Int64?
        let kind: String
        let role: String
        let observed: Int64
        let first: String?
        let second: String?
        let legacyDate: String?
        let entities: String?
        var occurrence: Int = 0
    }

    /// The path in a canonical event is relative to Documents/Jerkgram.
    /// Only references read from that account's own log can select local bytes.
    static func canonicalSuffix(_ path: String, owner: Int64) -> String? {
        let prefix = "accounts/\(owner)/"
        guard owner > 0, path.hasPrefix(prefix), path.utf8.count < 1024,
              !path.contains("\\"), !path.contains(":"), path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let suffix = String(path.dropFirst(prefix.count))
        guard suffix.hasPrefix("media/") || suffix.hasPrefix("recovered-media/"),
              suffix.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0 != ".." && $0 != "." && $0.utf8.count <= 255
              }) else { return nil }
        return suffix
    }

    struct Removal {
        let messages: Bool
        let profiles: Bool
        let media: Bool

        func retained(_ row: Event) -> Event? {
            let remove: Bool
            switch row.kind {
            case "deletedMessage", "editedMessage", "deletedReply": remove = self.messages
            case "profileSnapshot", "presence", "gift", "personalChannel": remove = self.profiles
            case "recoveredMedia": return self.media ? nil : row
            default: return row
            }
            if remove && (self.media || row.payload.mediaRelativePath == nil) { return nil }
            var payload = row.payload
            if remove {
                payload = .init(text: nil, previousText: nil, mediaKind: payload.mediaKind,
                    mediaRelativePath: payload.mediaRelativePath, mediaByteCount: payload.mediaByteCount, metadata: [:])
            } else if self.media {
                payload.mediaRelativePath = nil
                payload.mediaByteCount = nil
            } else { return row }
            return Event(schemaVersion: row.schemaVersion, accountPeerId: row.accountPeerId, chatPeerId: row.chatPeerId,
                eventId: row.eventId, sequence: row.sequence, kind: remove ? "recoveredMedia" : row.kind,
                senderPeerId: row.senderPeerId, messageNamespace: row.messageNamespace, messageId: row.messageId,
                observedAtMs: row.observedAtMs, payload: payload)
        }
    }

    struct Footprint: Equatable {
        var messages: Int64 = 0
        var profiles: Int64 = 0
        var media: Int64 = 0

        private struct MediaFields: Encodable {
            let mediaRelativePath: String?
            let mediaByteCount: Int64?
        }

        // The same row can survive a media-only clear. Account for the two
        // removable fields even when their file has expired or a previous
        // clear unlinked it before publishing the replacement.
        mutating func record(_ row: Event, bytes: Int64, encoder: JSONEncoder) throws {
            if row.kind == "recoveredMedia" {
                self.media += bytes
                return
            }
            var history = bytes
            if row.payload.mediaRelativePath != nil || row.payload.mediaByteCount != nil {
                let fields = MediaFields(mediaRelativePath: row.payload.mediaRelativePath, mediaByteCount: row.payload.mediaByteCount)
                // The enclosing payload already has metadata. Replace the
                // braces of this small object with one separating comma.
                let size = Int64(try encoder.encode(fields).count - 1)
                history -= size
                self.media += size
            }
            switch row.kind {
            case "profileSnapshot", "presence", "gift", "personalChannel": self.profiles += history
            default: self.messages += history
            }
        }
    }

    private(set) var footprint = Footprint()
    private(set) var canonicalMedia = Set<String>()
    private(set) var copyChatPeerIds = Set<Int64>()
    private(set) var mediaSizes: [String: Int64] = [:]
    private(set) var legacyMedia = Set<String>()
    private(set) var legacyRoot: URL?

    struct Version {
        let text: String
        let observed: Int64?
        let date: String?
        let entities: String?
    }

    enum Failure: Error { case invalid, conflict, unavailable }
    static let limit = 64 * 1024 * 1024
    let owner: Int64
    private struct MessageKey: Hashable {
        let chat: Int64
        let namespace: Int32
        let message: Int32
    }

    private let encoder = JSONEncoder()
    // Index only canonical records that could match a native observation.
    // Keep byte ranges, not a second copy of message bodies.
    private var canonical = [MessageKey: [Range<Int>]]()
    private var identities = [Data: Range<Int>]()
    // Keep the complete JSON array. Snapshot and verification can share its
    // storage. Appending only replaces the closing bracket, so byte ranges
    // for the previously admitted records remain valid.
    private var body = Data([91, 93])
    var count: Int { self.identities.count }
    var encoded: Data { self.body }

    init(owner: Int64) {
        self.owner = owner
        self.encoder.outputFormatting = [.sortedKeys]
    }

    func matches(_ other: DocumentMessageHistory?) -> Bool {
        guard let other else { return self.count == 0 }
        return self.owner == other.owner && self.body == other.body
    }

    func append(_ item: Event) throws {
        guard item.schemaVersion == 1, self.owner > 0, item.accountPeerId == self.owner,
              item.chatPeerId != 0, !item.eventId.isEmpty else { throw Failure.invalid }
        if let path = item.payload.mediaRelativePath {
            guard Self.canonicalSuffix(path, owner: self.owner) != nil else { throw Failure.invalid }
            if let bytes = item.payload.mediaByteCount {
                guard bytes >= 0, self.mediaSizes[path].map({ $0 == bytes }) ?? true else { throw Failure.conflict }
                self.mediaSizes[path] = bytes
            }
            let prior = self.canonicalMedia.insert(path)
            guard prior.memberAfterInsert.utf8.elementsEqual(path.utf8) else { throw Failure.conflict }
        }
        let key = Data(item.eventId.utf8)
        let bytes = try self.encoder.encode(item)
        if let prior = self.identities[key] {
            guard self.body[prior].elementsEqual(bytes) else { throw Failure.conflict }
            return
        }
        guard bytes.count + 1 <= Self.limit - self.body.count else { throw Failure.invalid }
        let size = Int64(bytes.count + (self.identities.isEmpty ? 2 : 1))
        try self.footprint.record(item, bytes: size, encoder: self.encoder)
        self.body.removeLast()
        if !self.identities.isEmpty { self.body.append(44) }
        let start = self.body.count
        self.body.append(bytes)
        let range = start..<self.body.count
        self.body.append(93)
        switch item.kind {
        case "recoveredMedia", "editedMessage", "deletedMessage", "deletedReply":
            self.copyChatPeerIds.insert(item.chatPeerId)
        default:
            if item.payload.mediaRelativePath != nil { self.copyChatPeerIds.insert(item.chatPeerId) }
        }
        self.identities[key] = range
        if item.kind == "editedMessage" || item.kind == "deletedMessage",
           let message = item.messageId, let namespace = item.messageNamespace, item.observedAtMs > 0,
           item.payload.metadata["portableNativeHistory"] == nil {
            self.canonical[MessageKey(chat: item.chatPeerId, namespace: namespace, message: message), default: []].append(range)
        }
    }

    final class LegacyLog {
        fileprivate let root: URL
        fileprivate var seen = Set<Data>()
        init(root: URL) { self.root = root }
    }

    // Reject a foreign owner even when this version cannot interpret the row.
    // Unknown fields must never disappear in a read/modify/write cycle.
    @discardableResult
    func merge(_ data: Data, declared: Int?, media: [String: Event] = [:], detachMedia: Bool = false,
               legacy: LegacyLog? = nil, removal: Removal? = nil, allowed: () -> Bool) throws -> Bool {
        guard allowed(), data.count <= Self.limit else { throw Failure.unavailable }
        var allSupported = true
        var rows = 0
        try withoutActuallyEscaping(allowed) { permission in
            let decoder = JSONDecoder()
            decoder.userInfo[Records.key] = Visitor { item, known in
                guard permission() else { throw Failure.unavailable }
                rows += 1
                guard item.accountPeerId == self.owner, self.owner > 0 else { throw Failure.invalid }
                // All eight 203 canonical kinds can be standalone records.
                // A reference requiring an external file is not standalone.
                // Never accept it by dropping the path or its integrity proof.
                guard known, item.schemaVersion == 1, Self.kinds.contains(item.kind) else {
                    allSupported = false
                    return
                }
                if let legacy, !legacy.seen.insert(Data(item.eventId.utf8)).inserted { throw Failure.conflict }
                if let path = item.payload.mediaRelativePath {
                    guard Self.canonicalSuffix(path, owner: self.owner) != nil else {
                        allSupported = false
                        return
                    }
                    if let legacy {
                        self.legacyRoot = legacy.root
                        self.legacyMedia.insert(path)
                    }
                }
                if item.payload.metadata["portableNativeMedia"] != nil || item.payload.metadata["nativeMediaPath"] != nil ||
                   item.payload.metadata["nativeMediaSHA256"] != nil {
                    guard let path = item.payload.metadata["nativeMediaPath"], let expected = media[path] else {
                        allSupported = false
                        return
                    }
                    guard expected == item, expected.payload.metadata["nativeMediaPath"]?.utf8.elementsEqual(path.utf8) == true else {
                        throw Failure.conflict
                    }
                    // Detached receipts own this event. Rebuild it on export
                    // so clearing recovered media cannot leave a dangling row.
                    if detachMedia { return }
                }
                if let size = item.payload.mediaByteCount, size < 0 { throw Failure.invalid }
                if let removal {
                    if let retained = removal.retained(item) { try self.append(retained) }
                } else {
                    try self.append(item)
                }
            }
            defer { decoder.userInfo.removeAll() }
            _ = try decoder.decode(Records.self, from: data)
        }
        guard allowed(), declared == nil || declared == rows else { throw Failure.invalid }
        return allSupported
    }

    private static let fields: Set<String> = ["schemaVersion", "accountPeerId", "chatPeerId", "eventId", "sequence",
        "kind", "senderPeerId", "messageNamespace", "messageId", "observedAtMs", "payload"]
    // A destructive rewrite of a log left by 203 must be lossless, including
    // unknown keys, duplicate fields and the spelling of string identifiers.
    // 203 always wrote sorted-key JSON followed by exactly one LF.
    static func originalEvent(_ line: Data, owner: Int64, decoder: JSONDecoder, encoder: JSONEncoder) throws -> Event {
        let row = try decoder.decode(Event.self, from: line)
        guard row.accountPeerId == owner, owner > 0, row.chatPeerId != 0, !row.eventId.isEmpty,
              row.schemaVersion == 1, kinds.contains(row.kind),
              row.payload.mediaByteCount.map({ $0 >= 0 }) ?? true,
              row.payload.mediaRelativePath.map({ canonicalSuffix($0, owner: owner) != nil }) ?? true,
              try encoder.encode(row) == line else { throw Failure.invalid }
        return row
    }

    private static let kinds: Set<String> = ["deletedMessage", "editedMessage", "deletedReply", "recoveredMedia",
        "profileSnapshot", "presence", "gift", "personalChannel"]
    private static let payloadFields: Set<String> = ["text", "previousText", "mediaKind", "mediaRelativePath", "mediaByteCount", "metadata"]

    // Decode one object at a time. Strings, nested values, escaping and number
    // formats belong to Foundation's JSON parser, never to delimiter splitting.
    private final class Visitor {
        let receive: (Event, Bool) throws -> Void
        init(_ receive: @escaping (Event, Bool) throws -> Void) { self.receive = receive }
    }

    private struct Records: Decodable {
        static let key = CodingUserInfoKey(rawValue: "portable.history")!
        init(from decoder: Decoder) throws {
            guard let visitor = decoder.userInfo[Self.key] as? Visitor else { throw Failure.invalid }
            var entries = try decoder.unkeyedContainer()
            while !entries.isAtEnd {
                let row = try entries.superDecoder()
                let keys = try row.container(keyedBy: Field.self)
                let payload = try keys.nestedContainer(keyedBy: Field.self, forKey: Field(stringValue: "payload")!)
                let known = keys.allKeys.allSatisfy { fields.contains($0.stringValue) }
                    && payload.allKeys.allSatisfy { payloadFields.contains($0.stringValue) }
                try visitor.receive(try Event(from: row), known)
            }
        }
    }

    private struct Field: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
        init?(stringValue: String) { self.stringValue = stringValue }
    }

    func collect(_ message: EngineMessage, _ attribute: JerkgramMessageAttribute) throws {
        func entities(_ input: [MessageTextEntity]) throws -> String? {
            guard !input.isEmpty else { return nil }
            return String(decoding: try self.encoder.encode(input), as: UTF8.self)
        }
        let count = attribute.editHistoryTexts.count
        guard count <= 64, attribute.editObservedAtMs.isEmpty || count == attribute.editObservedAtMs.count,
              attribute.editHistoryDates.isEmpty || count == attribute.editHistoryDates.count else { throw Failure.invalid }
        let original = try attribute.originalText.map {
            Version(text: $0, observed: attribute.originalObservedAtMs, date: nil, entities: try entities(attribute.originalEntities))
        }
        let edits = try attribute.editHistoryTexts.indices.map { index in
            Version(text: attribute.editHistoryTexts[index],
                    observed: attribute.editObservedAtMs.isEmpty ? nil : attribute.editObservedAtMs[index],
                    date: attribute.editHistoryDates.isEmpty ? nil : attribute.editHistoryDates[index],
                    entities: try entities(attribute.entitiesForEditVersion(index)))
        }
        let current = Version(text: message.text, observed: attribute.deletedObservedAtMs,
                              date: attribute.deletedAt > 0 ? String(attribute.deletedAt) : nil,
                              entities: try entities(message.textEntitiesAttribute?.entities ?? []))
        try self.collect(chat: message.id.peerId.toInt64(), namespace: message.id.namespace, message: message.id.id,
                         sender: message.author?.id.toInt64(), current: current, deleted: attribute.isDeleted, original: original, edits: edits)
    }

    func collect(chat: Int64, namespace: Int32, message: Int32, sender: Int64?, current: Version, deleted: Bool,
                 original: Version?, edits: [Version]) throws {
        guard message > 0, edits.count <= 64 else { throw Failure.invalid }
        self.copyChatPeerIds.insert(chat)
        let key = MessageKey(chat: chat, namespace: namespace, message: message)
        var consumed = Set<Int>()
        var occurrences: [Data: Int] = [:]
        func record(_ role: String, _ version: Version, next: String?) throws {
            let kind = role == "deleted" ? "deletedMessage" : "editedMessage"
            let previous = role == "deleted" ? nil : version.text
            let observed = max(0, version.observed ?? 0)
            let sequence = observed.multipliedReportingOverflow(by: 1000)
            guard !sequence.overflow else { throw Failure.invalid }
            var identity = Identity(owner: self.owner, chat: chat, namespace: namespace, message: message, sender: sender,
                kind: kind, role: role, observed: observed, first: previous, second: next, legacyDate: version.date, entities: version.entities)
            let initial = try self.encoder.encode(identity)
            identity.occurrence = occurrences[initial, default: 0]
            occurrences[initial] = identity.occurrence + 1
            let bytes = identity.occurrence == 0 ? initial : try self.encoder.encode(identity)
            let id = "native1-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            // The reference only coalesces one observation per canonical
            // record. Unknown dates, entity edits and originals stay distinct.
            if self.identities[Data(id.utf8)] == nil, role != "original", observed > 0,
               version.entities?.isEmpty != false, let candidates = self.canonical[key] {
                for range in candidates where !consumed.contains(range.lowerBound) {
                    let event = try JSONDecoder().decode(Event.self, from: self.body[range])
                    if event.kind == kind && event.senderPeerId == sender && event.payload.previousText == previous
                        && event.payload.text == next && abs(event.observedAtMs - observed) <= 1000 {
                        consumed.insert(range.lowerBound)
                        return
                    }
                }
            }
            var metadata = ["portableNativeHistory": "1", "nativeRole": role]
            if let date = version.date, !date.isEmpty { metadata["legacyEventDate"] = date }
            if let value = version.entities, !value.isEmpty {
                metadata[role == "deleted" ? "currentEntitiesJSON" : "previousEntitiesJSON"] = value
            }
            if observed == 0 { metadata["observationTime"] = "unknown" }
            try self.append(Event(schemaVersion: 1, accountPeerId: self.owner, chatPeerId: chat, eventId: id,
                sequence: sequence.partialValue, kind: kind, senderPeerId: sender, messageNamespace: namespace,
                messageId: message, observedAtMs: observed, payload: .init(text: next, previousText: previous, metadata: metadata)))
        }
        if deleted { try record("deleted", current, next: current.text) }
        if let original, !deleted || original.text != current.text || original.entities != current.entities || !edits.isEmpty {
            var represented = false
            if let first = edits.first, original.text == first.text, original.entities == first.entities,
               let a = original.observed, let b = first.observed, a > 0, b > 0 {
                represented = abs(a - b) <= 1000
            }
            if !represented { try record("original", original, next: nil) }
        }
        for (index, edit) in edits.enumerated() {
            try record("edit", edit, next: index + 1 < edits.count ? edits[index + 1].text : current.text)
        }
    }
}
