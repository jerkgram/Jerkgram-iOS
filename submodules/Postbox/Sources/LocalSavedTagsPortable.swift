import Foundation

/// Logical, bounded Saved Messages tag metadata; never native messages,
/// access hashes, database bytes, record IDs or authentication data.
public struct LocalSavedTagsPortableSnapshot: Codable, Equatable {
    public struct Tag: Codable, Equatable {
        public let id: String
        public let name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }
    public struct Membership: Codable, Equatable {
        public let tagId: String
        public let messageId: Int32
        public let timestamp: Int32
        public let threadId: Int64?
        public init(tagId: String, messageId: Int32, timestamp: Int32, threadId: Int64?) {
            self.tagId = tagId; self.messageId = messageId; self.timestamp = timestamp; self.threadId = threadId
        }
    }
    public static let maximumMemberships = 10_000
    public static let maximumBytes = 4 * 1024 * 1024
    public let schema: Int
    public let peer: Int64
    public let testing: Bool
    public let tags: [Tag]
    public let memberships: [Membership]

    public init(peer: Int64, testing: Bool, tags: [Tag], memberships: [Membership]) {
        self.schema = 1; self.peer = peer; self.testing = testing; self.tags = tags; self.memberships = memberships
    }

    public func validate(peer: Int64, testing: Bool) throws {
        guard self.schema == 1, self.peer == peer, self.testing == testing else { throw LocalSavedTagsError.wrongAccount }
        guard tags.count <= 256, memberships.count <= Self.maximumMemberships else { throw LocalSavedTagsError.batchLimit }
        var ids = Set<String>(), names = Set<String>()
        for tag in tags {
            _ = try LocalSavedTagsCodec.uuid(tag.id)
            guard try LocalSavedTagsCodec.name(tag.name) == tag.name,
                  ids.insert(tag.id).inserted, names.insert(tag.name).inserted else { throw LocalSavedTagsError.duplicateName }
        }
        var byMessage: [Int32: (Set<String>, Membership)] = [:]
        for edge in memberships {
            guard ids.contains(edge.tagId), edge.messageId > 0 else { throw LocalSavedTagsError.invalidMessage }
            var (assigned, prior) = byMessage[edge.messageId] ?? ([], edge)
            guard prior.timestamp == edge.timestamp, prior.threadId == edge.threadId,
                  assigned.insert(edge.tagId).inserted else { throw LocalSavedTagsError.corruptStore }
            guard assigned.count <= 16 else { throw LocalSavedTagsError.messageTagLimit }
            byMessage[edge.messageId] = (assigned, prior)
        }
    }

    public func encode() throws -> Data {
        try validate(peer: self.peer, testing: self.testing)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(self)
        guard bytes.count <= Self.maximumBytes else { throw LocalSavedTagsError.batchLimit }
        return bytes
    }

    public static func decode(_ bytes: Data, peer: Int64, testing: Bool) throws -> Self {
        guard bytes.count <= Self.maximumBytes else { throw LocalSavedTagsError.batchLimit }
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        try value.validate(peer: peer, testing: testing)
        return value
    }
}

public struct LocalSavedTagsPortableImportResult: Equatable {
    public let createdTags: Int
    public let addedMemberships: Int
    public let existingMemberships: Int
    public let deferredMemberships: Int
    public let preservedDestinationNames: Int
    public let revision: Int64
}
