import Foundation

public struct JerkgramLocalAppearanceSettings: Codable, Equatable {
    public let schema: Int32
    public let owner: Int64
    public let peer: Int64
    public let testing: Bool
    public var revision: Int64 = 0
    public var enabled = false
    public var emojiEnabled = false
    public var emojiFileId: Int64?
    public var emojiExpiration: Int32?
    public var colorsEnabled = false
    public var nameColor: Int32?
    public var profileColor: Int32?
    public var replyEmoji: Int64?
    public var profileEmoji: Int64?

    public init(owner: Int64, peer: Int64, testing: Bool) {
        self.schema = 1; self.owner = owner; self.peer = peer; self.testing = testing
    }

    public var isValid: Bool {
        return schema == 1 && revision >= 0
            && (emojiFileId.map { $0 > 0 } ?? true)
            && (replyEmoji.map { $0 > 0 } ?? true)
            && (profileEmoji.map { $0 > 0 } ?? true)
            && (emojiExpiration.map { $0 >= 0 } ?? true)
            && (nameColor.map { $0 >= 0 } ?? true)
            && (profileColor.map { $0 >= 0 } ?? true)
    }

    public func permits(recordId: Int64, ownPeerId: Int64, testing: Bool, active: Bool, ownIsBot: Bool?, displayedPeerId: Int64, displayedIsBot: Bool) -> Bool {
        return isValid && active && ownIsBot == false && !displayedIsBot
            && owner == recordId && peer == ownPeerId && self.testing == testing
            && displayedPeerId == ownPeerId
    }

    public func currentEmoji(at timestamp: Int32) -> Int64? {
        guard emojiEnabled, let emojiFileId, emojiExpiration.map({ timestamp < $0 }) ?? true else { return nil }
        return emojiFileId
    }
}


// Portable, logical owner only. Never includes a local record id, signing
// identity, native peer object, auth key or session.
public struct JerkgramLocalAppearanceBackup: Codable, Equatable {
    public let version: Int
    public let accountPeerId: Int64
    public let testing: Bool
    public let enabled: Bool
    public let emojiEnabled: Bool
    public let emojiFileId: Int64?
    public let emojiExpiration: Int32?
    public let colorsEnabled: Bool
    public let nameColor: Int32?
    public let profileColor: Int32?
    public let replyEmoji: Int64?
    public let profileEmoji: Int64?

    public init(settings: JerkgramLocalAppearanceSettings) {
        version = 1; accountPeerId = settings.peer; testing = settings.testing
        enabled = settings.enabled; emojiEnabled = settings.emojiEnabled
        emojiFileId = settings.emojiFileId; emojiExpiration = settings.emojiExpiration
        colorsEnabled = settings.colorsEnabled; nameColor = settings.nameColor
        profileColor = settings.profileColor; replyEmoji = settings.replyEmoji; profileEmoji = settings.profileEmoji
    }

    public func restored(recordId: Int64, accountPeerId: Int64, testing: Bool, revision: Int64) -> JerkgramLocalAppearanceSettings? {
        guard version == 1, self.accountPeerId == accountPeerId, self.testing == testing else { return nil }
        var value = JerkgramLocalAppearanceSettings(owner: recordId, peer: accountPeerId, testing: testing)
        value.revision = revision; value.enabled = enabled; value.emojiEnabled = emojiEnabled
        value.emojiFileId = emojiFileId; value.emojiExpiration = emojiExpiration
        value.colorsEnabled = colorsEnabled; value.nameColor = nameColor; value.profileColor = profileColor
        value.replyEmoji = replyEmoji; value.profileEmoji = profileEmoji
        return value.isValid ? value : nil
    }

    // A transfer replaces the complete style only after confirming the exact
    // observed version. Revision belongs to the destination Postbox.
    func replacing(_ previous: JerkgramLocalAppearanceSettings) -> JerkgramLocalAppearanceSettings? {
        guard previous.isValid, var value = self.restored(recordId: previous.owner, accountPeerId: previous.peer,
            testing: previous.testing, revision: previous.revision) else { return nil }
        if value == previous { return previous }
        guard previous.revision < Int64.max else { return nil }
        value.revision += 1
        return value
    }

    public static func decode(_ data: Data, accountPeerId: Int64, testing: Bool) throws -> JerkgramLocalAppearanceBackup {
        guard data.count <= 16384 else { throw CocoaError(.fileReadTooLarge) }
        let keys: Set<String> = ["version", "accountPeerId", "testing", "enabled", "emojiEnabled",
            "emojiFileId", "emojiExpiration", "colorsEnabled", "nameColor", "profileColor", "replyEmoji", "profileEmoji"]
        guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys).isSubset(of: keys) else { throw CocoaError(.fileReadCorruptFile) }
        let backup = try JSONDecoder().decode(Self.self, from: data)
        guard backup.restored(recordId: 0, accountPeerId: accountPeerId, testing: testing, revision: 0) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return backup
    }
}

extension JerkgramLocalAppearanceSettings {
    func applying(_ desired: Self, replacing before: Self) -> Self? {
        guard self.isValid, desired.isValid, before.isValid,
              before.owner == self.owner, before.peer == self.peer, before.testing == self.testing,
              desired.owner == self.owner, desired.peer == self.peer, desired.testing == self.testing,
              self.revision >= before.revision, desired.revision == before.revision, desired.enabled == before.enabled else { return nil }
        var next = self
        func apply<Value: Equatable>(_ key: WritableKeyPath<Self, Value>) -> Bool {
            let old = before[keyPath: key]
            let target = desired[keyPath: key]
            if old != target {
                guard next[keyPath: key] == old || next[keyPath: key] == target else { return false }
                next[keyPath: key] = target
            }
            return true
        }
        // An expiration belongs to its exact emoji, never to a later selection.
        if desired.emojiFileId != before.emojiFileId || desired.emojiExpiration != before.emojiExpiration {
            guard self.emojiFileId == before.emojiFileId, self.emojiExpiration == before.emojiExpiration else { return nil }
            next.emojiFileId = desired.emojiFileId
            next.emojiExpiration = desired.emojiExpiration
        }
        guard apply(\.emojiEnabled), apply(\.colorsEnabled), apply(\.nameColor), apply(\.profileColor),
              apply(\.replyEmoji), apply(\.profileEmoji) else { return nil }
        if next == self { return self }
        guard next.revision < Int64.max else { return nil }
        next.revision += 1
        return next
    }
}
