import Foundation
import Postbox

public final class JerkgramEditEntitySnapshot: PostboxCoding {
    public let entities: [MessageTextEntity]
    public let inlineStickerFiles: [TelegramMediaFile]

    public init(entities: [MessageTextEntity], inlineStickerFiles: [TelegramMediaFile]) {
        self.entities = entities
        self.inlineStickerFiles = inlineStickerFiles
    }

    required public init(decoder: PostboxDecoder) {
        self.entities = decoder.decodeObjectArrayWithDecoderForKey("e")
        self.inlineStickerFiles = decoder.decodeObjectArrayWithDecoderForKey("f")
    }

    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeObjectArray(self.entities, forKey: "e")
        encoder.encodeObjectArray(self.inlineStickerFiles, forKey: "f")
    }
}

public final class JerkgramMessageAttribute: MessageAttribute {
    public let originalText: String?
    public let originalEntities: [MessageTextEntity]
    public let editHistoryTexts: [String]
    public let editHistoryDates: [String]
    public let editHistoryEntities: [String]
    public let editHistorySnapshots: [JerkgramEditEntitySnapshot]
    public let isLocalHistoryCopy: Bool
    // Both kinds survive cloud refresh. Only isLocalHistoryCopy denotes an
    // explicitly confirmed snapshot exempt from ordinary history expiry.
    public var keepsLocalHistory: Bool { isDeleted }
    public var carriesLocalEditHistory: Bool { !isDeleted }
    public let localHistoryMedia: [Media]?
    public let localHistoryDigests: [String]
    // A prior client stored only the block digest. An origin binding
    // distinguishes it from bytes checked against the resource's own DC.
    let localHistoryOrigin: String?
    public let localHistoryMediaIntact: Bool
    public let isDeleted: Bool
    public let deletedAt: Int32
    /// Last explicit local history-clear generation. Old rows have nil and
    /// remain decodable; current-generation observations survive a paged clear.
    public let historyGeneration: String?
    public let deletedObservedAtMs: Int64?
    public let originalObservedAtMs: Int64?
    /// Zero means unknown legacy observation, never an expiry timestamp.
    public let editObservedAtMs: [Int64]

    public init(
        originalText: String?,
        editHistoryTexts: [String],
        editHistoryDates: [String],
        isDeleted: Bool,
        deletedAt: Int32,
        originalEntities: [MessageTextEntity] = [],
        editHistoryEntities: [String] = [],
        editHistorySnapshots: [JerkgramEditEntitySnapshot] = [],
        historyGeneration: String? = nil,
        deletedObservedAtMs: Int64? = nil,
        originalObservedAtMs: Int64? = nil,
        editObservedAtMs: [Int64] = [],
        isLocalHistoryCopy: Bool = false,
        localHistoryMedia: [Media]? = nil,
        localHistoryDigests: [String] = [],
        localHistoryOrigin: String? = nil,
        localHistoryMediaIntact: Bool = true
    ) {
        self.originalText = originalText
        self.originalEntities = originalEntities
        self.editHistoryTexts = editHistoryTexts
        self.editHistoryDates = editHistoryDates
        self.editHistoryEntities = editHistoryEntities
        self.editHistorySnapshots = editHistorySnapshots
        self.isLocalHistoryCopy = isLocalHistoryCopy
        self.localHistoryOrigin = isDeleted && isLocalHistoryCopy ? localHistoryOrigin : nil
        self.localHistoryMediaIntact = !isDeleted || localHistoryMediaIntact
        self.localHistoryDigests = isDeleted && isLocalHistoryCopy ? localHistoryDigests : []
        self.localHistoryMedia = isDeleted ? localHistoryMedia : nil
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.historyGeneration = historyGeneration
        self.deletedObservedAtMs = deletedObservedAtMs
        self.originalObservedAtMs = originalObservedAtMs
        self.editObservedAtMs = editObservedAtMs
    }

    required public init(decoder: PostboxDecoder) {
        self.originalText = decoder.decodeOptionalStringForKey("ot")
        self.originalEntities = decoder.decodeObjectArrayWithDecoderForKey("oe")
        self.editHistoryTexts = decoder.decodeStringArrayForKey("eht")
        self.editHistoryDates = decoder.decodeStringArrayForKey("ehd")
        self.editHistoryEntities = decoder.decodeStringArrayForKey("ehe")
        self.editHistorySnapshots = decoder.decodeObjectArrayWithDecoderForKey("ehs")
        self.isLocalHistoryCopy = decoder.decodeInt32ForKey("jgcopy", orElse: 0) != 0
        self.isDeleted = decoder.decodeInt32ForKey("del", orElse: 0) != 0
        if self.isDeleted {
            let objects: [PostboxCoding] = decoder.decodeObjectArrayForKey("jgmedia")
            let media = objects as? [Media]
            let intact = Int(decoder.decodeInt32ForKey("jgmc", orElse: 0)) == (media?.count ?? -1)
            self.localHistoryMedia = !intact || objects.isEmpty ? nil : media
            self.localHistoryMediaIntact = intact
            self.localHistoryOrigin = self.isLocalHistoryCopy ? decoder.decodeOptionalStringForKey("jgorigin") : nil
            self.localHistoryDigests = self.isLocalHistoryCopy ? decoder.decodeStringArrayForKey("jgdigests") : []
        } else {
            self.localHistoryOrigin = nil
            self.localHistoryDigests = []
            self.localHistoryMediaIntact = true
            self.localHistoryMedia = nil
        }
        self.deletedAt = decoder.decodeInt32ForKey("dat", orElse: 0)
        self.historyGeneration = decoder.decodeOptionalStringForKey("jgg")
        self.deletedObservedAtMs = decoder.decodeOptionalInt64ForKey("jgdo")
        self.originalObservedAtMs = decoder.decodeOptionalInt64ForKey("jgoo")
        self.editObservedAtMs = decoder.decodeInt64ArrayForKey("jgeo")
    }

    public func encode(_ encoder: PostboxEncoder) {
        if let originalText = self.originalText { encoder.encodeString(originalText, forKey: "ot") }
        encoder.encodeObjectArray(self.originalEntities, forKey: "oe")
        encoder.encodeStringArray(self.editHistoryTexts, forKey: "eht")
        encoder.encodeStringArray(self.editHistoryDates, forKey: "ehd")
        encoder.encodeStringArray(self.editHistoryEntities, forKey: "ehe")
        encoder.encodeObjectArray(self.editHistorySnapshots, forKey: "ehs")
        encoder.encodeInt32(self.isDeleted ? 1 : 0, forKey: "del")
        encoder.encodeInt32(self.deletedAt, forKey: "dat")
        if let historyGeneration = self.historyGeneration { encoder.encodeString(historyGeneration, forKey: "jgg") }
        if let media = self.localHistoryMedia, !media.isEmpty {
            encoder.encodeGenericObjectArray(media, forKey: "jgmedia")
        }
        if !self.localHistoryMediaIntact || self.localHistoryMedia != nil {
            encoder.encodeInt32(self.localHistoryMediaIntact ? Int32(self.localHistoryMedia?.count ?? 0) : -1, forKey: "jgmc")
        }
        if let localHistoryOrigin = self.localHistoryOrigin { encoder.encodeString(localHistoryOrigin, forKey: "jgorigin") }
        if !self.localHistoryDigests.isEmpty { encoder.encodeStringArray(self.localHistoryDigests, forKey: "jgdigests") }
        if self.isLocalHistoryCopy { encoder.encodeInt32(1, forKey: "jgcopy") }
        if let deletedObservedAtMs = self.deletedObservedAtMs { encoder.encodeInt64(deletedObservedAtMs, forKey: "jgdo") }
        if let originalObservedAtMs = self.originalObservedAtMs { encoder.encodeInt64(originalObservedAtMs, forKey: "jgoo") }
        if !self.editObservedAtMs.isEmpty { encoder.encodeInt64Array(self.editObservedAtMs, forKey: "jgeo") }
    }

    // Use the same registration and generic array codec as jgmedia. A
    // missing decoder must fail before recording any irreversible decision.
    static func decodedLocalHistoryMedia(_ media: [Media]) -> [Media]? {
        let encoder = PostboxEncoder()
        encoder.encodeGenericObjectArray(media, forKey: "jgmedia")
        let decoder = PostboxDecoder(buffer: encoder.makeReadBufferAndReset())
        let values: [PostboxCoding] = decoder.decodeObjectArrayForKey("jgmedia")
        guard values.count == media.count else { return nil }
        return values as? [Media]
    }

    private static func encodeEntities(_ entities: [MessageTextEntity]) -> String {
        guard let data = try? JSONEncoder().encode(entities) else { return "" }
        return data.base64EncodedString()
    }

    public func entitiesForEditVersion(_ index: Int) -> [MessageTextEntity] {
        if index >= 0, index < self.editHistorySnapshots.count {
            return self.editHistorySnapshots[index].entities
        }
        guard index >= 0, index < self.editHistoryEntities.count,
              let data = Data(base64Encoded: self.editHistoryEntities[index]),
              let entities = try? JSONDecoder().decode([MessageTextEntity].self, from: data) else {
            return []
        }
        return entities
    }

    public func inlineStickerFilesForEditVersion(_ index: Int) -> [TelegramMediaFile] {
        guard index >= 0, index < self.editHistorySnapshots.count else { return [] }
        return self.editHistorySnapshots[index].inlineStickerFiles
    }

    public func withAddedEditVersion(text: String, date: Int32, entities: [MessageTextEntity] = [], inlineStickerFiles: [TelegramMediaFile] = [], observedAtMs: Int64? = nil) -> JerkgramMessageAttribute {
        let count = self.editHistoryTexts.count
        // Do not shift older snapshots onto a different version or destroy
        // undated legacy records while appending a new edit.
        guard self.editHistoryDates.count == count, self.editHistoryEntities.count == count,
              self.editHistorySnapshots.count == count, self.editObservedAtMs.count == count else { return self }
        var texts = self.editHistoryTexts
        var dates = self.editHistoryDates
        var entitySets = self.editHistoryEntities
        var snapshots = self.editHistorySnapshots
        var observations = self.editObservedAtMs
        let encodedEntities = Self.encodeEntities(entities)

        // Record text changes and entity-only edits (links, formatting, premium emoji).
        if texts.last != text || entitySets.last != encodedEntities {
            texts.append(text)
            dates.append(String(date))
            entitySets.append(encodedEntities)
            snapshots.append(JerkgramEditEntitySnapshot(entities: entities, inlineStickerFiles: inlineStickerFiles))
            observations.append(observedAtMs ?? 0)
            if texts.count > 30 {
                texts = Array(texts.suffix(30))
                dates = Array(dates.suffix(30))
                entitySets = Array(entitySets.suffix(30))
                snapshots = Array(snapshots.suffix(30))
                observations = Array(observations.suffix(30))
            }
        }

        return JerkgramMessageAttribute(
            originalText: self.originalText ?? text,
            editHistoryTexts: texts,
            editHistoryDates: dates,
            isDeleted: self.isDeleted,
            deletedAt: self.deletedAt,
            originalEntities: self.originalText == nil ? entities : self.originalEntities,
            editHistoryEntities: entitySets,
            editHistorySnapshots: snapshots,
            historyGeneration: self.historyGeneration,
            deletedObservedAtMs: self.deletedObservedAtMs,
            originalObservedAtMs: self.originalObservedAtMs ?? (self.originalText == nil ? observedAtMs : nil),
            editObservedAtMs: observations,
            isLocalHistoryCopy: self.isLocalHistoryCopy,
            localHistoryMedia: self.localHistoryMedia,
            localHistoryDigests: self.localHistoryDigests,
            localHistoryOrigin: self.localHistoryOrigin,
            localHistoryMediaIntact: self.localHistoryMediaIntact
        )
    }

    public func withUpdatedDeleted(isDeleted: Bool, deletedAt: Int32, observedAtMs: Int64? = nil, localCopy: Bool = false, localHistoryMedia: [Media]? = nil, localHistoryDigests: [String]? = nil, localHistoryOrigin: String? = nil) -> JerkgramMessageAttribute {
        return JerkgramMessageAttribute(
            originalText: self.originalText,
            editHistoryTexts: self.editHistoryTexts,
            editHistoryDates: self.editHistoryDates,
            isDeleted: isDeleted,
            deletedAt: deletedAt,
            originalEntities: self.originalEntities,
            editHistoryEntities: self.editHistoryEntities,
            editHistorySnapshots: self.editHistorySnapshots,
            historyGeneration: self.historyGeneration,
            deletedObservedAtMs: isDeleted ? (self.isDeleted ? self.deletedObservedAtMs : observedAtMs) : nil,
            originalObservedAtMs: self.originalObservedAtMs,
            editObservedAtMs: self.editObservedAtMs,
            isLocalHistoryCopy: isDeleted && (localCopy || self.isLocalHistoryCopy),
            localHistoryMedia: localHistoryMedia ?? self.localHistoryMedia,
            localHistoryDigests: localHistoryDigests ?? self.localHistoryDigests,
            localHistoryOrigin: localHistoryOrigin ?? (localHistoryDigests == nil && localHistoryMedia == nil ? self.localHistoryOrigin : nil),
            localHistoryMediaIntact: localHistoryMedia != nil || self.localHistoryMediaIntact
        )
    }
}
