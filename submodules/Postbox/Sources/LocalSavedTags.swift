import Foundation

public enum LocalSavedTagsEdit {
    case create(String)
    case rename(String, String)
    case delete(String)
    case reaction(String, String?, [MessageId], Bool)
    case createAssigned(String, [MessageId])
    case assign(String, [MessageId], Bool)
    case refresh([MessageId])
}

public struct LocalSavedTagMessage: Equatable {
    public let id: MessageId
    public let timestamp: Int32
    public let threadId: Int64?
    public init(id: MessageId, timestamp: Int32, threadId: Int64?) {
        self.id = id; self.timestamp = timestamp; self.threadId = threadId
    }
}
public enum LocalSavedTagsDirection: Equatable { case earlier, later }
public struct LocalSavedTagsCursor: Equatable {
    public let tagId: String
    public let message: LocalSavedTagMessage
    // Cursor construction is restricted to the store. Revision is an observed
    // snapshot token; callers restart visible windows when it changes.
    public let revision: Int64
}
public struct LocalSavedTagsPage {
    // Always ascending in .later and descending in .earlier.
    public let messages: [LocalSavedTagMessage]
    public let earlier: LocalSavedTagsCursor?
    public let later: LocalSavedTagsCursor?
    public let count: Int32
    public let revision: Int64
}

public func localSavedTagsRevisionKey() -> ValueBoxKey {
    let key = ValueBoxKey(length: 4)
    key.setInt32(0, value: 0x4A470003)
    return key
}

// Only this scalar uses PreferencesEntry, for existing view/cross-process
// invalidation. Memberships never pass through Codable or preferences.
public struct LocalSavedTagsRevision: Codable, Equatable {
    public let revision: Int64
    public init(revision: Int64) { self.revision = revision }
    private enum CodingKeys: String, CodingKey { case schema, revision }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int32.self, forKey: .schema) == 1 else { throw LocalSavedTagsError.corruptStore }
        let revision = try c.decode(Int64.self, forKey: .revision)
        guard revision >= 0 else { throw LocalSavedTagsError.corruptStore }
        self.revision = revision
    }
    public func encode(to encoder: Encoder) throws {
        guard revision >= 0 else { throw LocalSavedTagsError.corruptStore }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Int32(1), forKey: .schema)
        try c.encode(revision, forKey: .revision)
    }
}
