import Foundation

/// Only explicit local retained history, never a native message/peer object,
/// routing credential, media descriptor or account record. Unknown observation
/// time remains zero; legacy server edit dates are informational only.
public struct JerkgramNativeHistoryPortableVersion: Codable, Equatable {
    public let text: String
    public let observedAtMs: Int64?
    public let legacyDate: String?
    public let entities: String?

    public init(text: String, observedAtMs: Int64?, legacyDate: String?, entities: String?) {
        self.text = text
        self.observedAtMs = observedAtMs
        self.legacyDate = legacyDate
        self.entities = entities
    }
}

public struct JerkgramNativeHistoryPortableRow: Codable, Equatable {
    public let accountPeerId: Int64
    public let chatPeerId: Int64
    public let namespace: Int32
    public let messageId: Int32
    public let senderPeerId: Int64?
    public let currentText: String
    public let currentEntities: String?
    public let deleted: Bool
    public let deletedObservedAtMs: Int64?
    public let legacyDeletedAt: Int32
    public let original: JerkgramNativeHistoryPortableVersion?
    public let versions: [JerkgramNativeHistoryPortableVersion]

    public init(accountPeerId: Int64, chatPeerId: Int64, namespace: Int32, messageId: Int32, senderPeerId: Int64?,
                currentText: String, deleted: Bool, deletedObservedAtMs: Int64?, legacyDeletedAt: Int32,
                original: JerkgramNativeHistoryPortableVersion?, versions: [JerkgramNativeHistoryPortableVersion],
                currentEntities: String? = nil) {
        self.accountPeerId = accountPeerId; self.chatPeerId = chatPeerId; self.namespace = namespace
        self.messageId = messageId; self.senderPeerId = senderPeerId; self.currentText = currentText; self.currentEntities = currentEntities
        self.deleted = deleted; self.deletedObservedAtMs = deletedObservedAtMs; self.legacyDeletedAt = legacyDeletedAt
        self.original = original; self.versions = versions
    }
}

/// User-triggered archive only: stable portable event identities, no source
/// mutation. Preserve uncertain history instead of silently deduplicating it
/// against a text-only observation from a different edit.
public final class JerkgramNativeHistoryPortableMerge {
    private struct MessageKey: Hashable {
        let chat: Int64
        let namespace: Int32
        let message: Int32
    }
    private struct Identity: Codable {
        let owner: Int64; let chat: Int64; let namespace: Int32; let message: Int32
        let sender: Int64?; let kind: String; let role: String; let observed: Int64
        let first: String?; let second: String?; let legacyDate: String?; let entities: String?
        let occurrence: Int
    }
    private let owner: Int64
    private let maximumBytes: Int
    private let encoder = JSONEncoder()
    private var encodedBytes = 2
    private var eventsByMessage: [MessageKey: [JerkgramCanonicalEvent]] = [:]
    private var ids: [JerkgramEventId: JerkgramCanonicalEvent] = [:]
    public private(set) var events: [JerkgramCanonicalEvent] = []

    public init(accountPeerId: Int64, canonical: [JerkgramCanonicalEvent], maximumBytes: Int = 64 * 1024 * 1024) throws {
        owner = accountPeerId; self.maximumBytes = maximumBytes
        encoder.outputFormatting = [.sortedKeys]
        for event in canonical { try append(event) }
    }

    private func append(_ event: JerkgramCanonicalEvent) throws {
        guard event.accountPeerId == owner else {
            throw JerkgramCoreError.accountScopeMismatch(expected: owner, actual: event.accountPeerId)
        }
        if let old = ids[event.eventId] {
            guard old == event else { throw JerkgramCoreError.conflictingEvent(event.eventId) }
            return
        }
        let bytes = try encoder.encode(event).count + 1
        guard encodedBytes <= maximumBytes, bytes <= maximumBytes - encodedBytes else { throw CocoaError(.fileReadTooLarge) }
        encodedBytes += bytes
        ids[event.eventId] = event
        events.append(event)
        if let namespace = event.messageNamespace, let message = event.messageId {
            eventsByMessage[MessageKey(chat: event.chatPeerId, namespace: namespace, message: message), default: []].append(event)
        }
    }

    public func includeMedia(_ reference: JerkgramNativeRetainedMediaReference) throws {
        try append(reference.event(accountPeerId: owner))
    }

    public func include(_ row: JerkgramNativeHistoryPortableRow) throws {
        guard row.accountPeerId == owner, row.messageId > 0, row.versions.count <= 64 else { throw CocoaError(.fileReadCorruptFile) }
        let key = MessageKey(chat: row.chatPeerId, namespace: row.namespace, message: row.messageId)
        // Each identical logical snapshot has its own occurrence in a bounded
        // version list. No use of source-local insert sequence/record id.
        var occurrences: [String: Int] = [:]
        var consumed = Set<JerkgramEventId>()
        func includeVersion(kind: JerkgramEventKind, role: String, observed: Int64?, legacyDate: String?, previous: String?, text: String?, entities: String?) throws {
            let timestamp = max(0, observed ?? 0)
            let value = Identity(owner: owner, chat: row.chatPeerId, namespace: row.namespace, message: row.messageId, sender: row.senderPeerId, kind: kind.rawValue, role: role, observed: timestamp,
                first: previous, second: text, legacyDate: legacyDate, entities: entities, occurrence: 0)
            let digest = JerkgramSHA256.hex(try encoder.encode(value))
            let occurrence = occurrences[digest, default: 0]
            occurrences[digest] = occurrence + 1
            let identity = Identity(owner: owner, chat: row.chatPeerId, namespace: row.namespace, message: row.messageId, sender: row.senderPeerId, kind: kind.rawValue, role: role, observed: timestamp,
                first: previous, second: text, legacyDate: legacyDate, entities: entities, occurrence: occurrence)
            let eventId = JerkgramEventId(rawValue: "native1-" + JerkgramSHA256.hex(try encoder.encode(identity)))
            var metadata = ["portableNativeHistory": "1", "nativeRole": role]
            if let legacyDate, !legacyDate.isEmpty { metadata["legacyEventDate"] = legacyDate }
            if let entities, !entities.isEmpty { metadata[role == "deleted" ? "currentEntitiesJSON" : "previousEntitiesJSON"] = entities }
            if timestamp == 0 { metadata["observationTime"] = "unknown" }
            let scaled = timestamp.multipliedReportingOverflow(by: 1000)
            guard !scaled.overflow else { throw CocoaError(.fileReadCorruptFile) }
            let event = JerkgramCanonicalEvent(accountPeerId: owner, chatPeerId: row.chatPeerId, eventId: eventId,
                sequence: scaled.partialValue, kind: kind, senderPeerId: row.senderPeerId, messageNamespace: row.namespace, messageId: row.messageId,
                observedAtMs: timestamp, payload: JerkgramEventPayload(text: text, previousText: previous, metadata: metadata))
            if ids[eventId] != nil { try append(event); return }
            // A later/current canonical capture can represent the exact same
            // deletion, or a known text-only edit at the same observation.
            // Unknown dates and entity-only edits are not equated by guesswork.
            if let existing = eventsByMessage[key]?.first(where: {
                guard !consumed.contains($0.eventId), $0.kind == kind, $0.payload.text == text,
                      $0.payload.previousText == previous, $0.senderPeerId == row.senderPeerId,
                      $0.payload.metadata["portableNativeHistory"] == nil else { return false }
                guard timestamp > 0, $0.observedAtMs > 0,
                      entities == nil || entities?.isEmpty == true,
                      kind == .deletedMessage || role == "edit" else { return false }
                let delta = timestamp.subtractingReportingOverflow($0.observedAtMs)
                return !delta.overflow && delta.partialValue >= -1000 && delta.partialValue <= 1000
            }) {
                consumed.insert(existing.eventId)
                return
            }
            try append(event)
        }
        if row.deleted {
            try includeVersion(kind: .deletedMessage, role: "deleted", observed: row.deletedObservedAtMs,
                legacyDate: row.legacyDeletedAt > 0 ? String(row.legacyDeletedAt) : nil,
                previous: nil, text: row.currentText, entities: row.currentEntities)
        }
        if let original = row.original, !row.deleted || original.text != row.currentText || original.entities != row.currentEntities || !row.versions.isEmpty {
            let representedByFirst: Bool
            if let first = row.versions.first, first.text == original.text, first.entities == original.entities,
               let originalTime = original.observedAtMs, let firstTime = first.observedAtMs,
               originalTime > 0, firstTime > 0 {
                let delta = originalTime.subtractingReportingOverflow(firstTime)
                representedByFirst = !delta.overflow && delta.partialValue >= -1000 && delta.partialValue <= 1000
            } else { representedByFirst = false }
            // A trimmed 30-version list may repeat the original text at a
            // much later edit. Do not equate an unknown original timestamp.
            if !representedByFirst {
                try includeVersion(kind: .editedMessage, role: "original", observed: original.observedAtMs, legacyDate: original.legacyDate,
                    previous: original.text, text: nil, entities: original.entities)
            }
        }
        for index in row.versions.indices {
            let version = row.versions[index]
            let next = index + 1 < row.versions.count ? row.versions[index + 1].text : row.currentText
            try includeVersion(kind: .editedMessage, role: "edit", observed: version.observedAtMs, legacyDate: version.legacyDate,
                previous: version.text, text: next, entities: version.entities)
        }
    }
}


// Files already included in the expanded v3 native-media owner get a logical
// reference on import, usable even when the source native row no longer exists.
// No second copy or raw native resource/access hash is placed in the archive.
public struct JerkgramNativeRetainedMediaReference: Equatable {
    public let relativePath: String
    public let chatPeerId: Int64
    public let namespace: Int32
    public let messageId: Int32
    public let byteCount: Int64
    public let sha256: String

    public init(relativePath: String, byteCount: Int64, sha256: String) throws {
        try JerkgramArchiveV2.validateRelativePath(relativePath)
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].hasPrefix("."), byteCount > 0,
              byteCount <= JerkgramArchiveV2.maximumUncompressedBytes,
              sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw CocoaError(.fileReadCorruptFile) }
        let folder = parts[0].split(separator: "_", omittingEmptySubsequences: false)
        guard folder.count == 3, let chat = Int64(folder[0]), let namespace = Int32(folder[1]),
              let id = Int32(folder[2]), id > 0,
              String(chat) == folder[0], String(namespace) == folder[1], String(id) == folder[2] else { throw CocoaError(.fileReadCorruptFile) }
        self.relativePath = relativePath; self.chatPeerId = chat; self.namespace = namespace; self.messageId = id
        self.byteCount = byteCount; self.sha256 = sha256
    }

    public func event(accountPeerId: Int64) -> JerkgramCanonicalEvent {
        // The path is length-framed by the terminating fixed-length digest.
        let identity = "\(accountPeerId):\(byteCount):\(sha256):\(relativePath)"
        return JerkgramCanonicalEvent(accountPeerId: accountPeerId, chatPeerId: chatPeerId,
            eventId: JerkgramEventId(rawValue: "native-media1-" + JerkgramSHA256.hex(Data(identity.utf8))),
            sequence: 0, kind: .recoveredMedia, senderPeerId: nil,
            messageNamespace: namespace, messageId: messageId, observedAtMs: 0,
            payload: JerkgramEventPayload(text: String(relativePath.split(separator: "/").last ?? "media"), mediaKind: "native-retained-file",
                mediaByteCount: byteCount, metadata: ["portableNativeMedia":"1", "nativeMediaPath":relativePath, "nativeMediaSHA256":sha256]))
    }

    /// Crash-left native capture scratch is not a committed retained file.
    /// Exclude only the exact generated UUID leaf in a recognized native
    /// message folder; preserve its bytes and never hide arbitrary hidden data.
    public static func isUncommittedCaptureStage(_ relativePath: String) -> Bool {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let folder = parts[0].split(separator: "_", omittingEmptySubsequences: false)
        guard folder.count == 3, Int64(folder[0]) != nil, Int32(folder[1]) != nil, Int32(folder[2]) != nil,
              parts[1].hasPrefix(".retained-stage-") else { return false }
        let suffix = String(parts[1].dropFirst(".retained-stage-".count))
        guard let uuid = UUID(uuidString: suffix) else { return false }
        return uuid.uuidString.caseInsensitiveCompare(suffix) == .orderedSame
    }

    public static func from(event: JerkgramCanonicalEvent, accountPeerId: Int64) throws -> JerkgramNativeRetainedMediaReference {
        guard event.accountPeerId == accountPeerId, event.kind == .recoveredMedia, event.payload.metadata["portableNativeMedia"] == "1",
              let relative = event.payload.metadata["nativeMediaPath"], let digest = event.payload.metadata["nativeMediaSHA256"],
              let bytes = event.payload.mediaByteCount else { throw CocoaError(.fileReadCorruptFile) }
        let reference = try Self(relativePath: relative, byteCount: bytes, sha256: digest)
        guard reference.event(accountPeerId: accountPeerId) == event else { throw CocoaError(.fileReadCorruptFile) }
        return reference
    }
}
