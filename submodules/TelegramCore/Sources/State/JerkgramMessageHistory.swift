import Foundation
import Postbox
import SwiftSignalKit

// Same Postbox and same transaction as the original update. No side database,
// active-account projection or additional copy of the message body.
private let historyCollection = applicationSpecificItemCacheCollectionId(57)

// Keep the exact Winter type name. Postbox puts it in the encoded header.
// The old release encoded Int as Int32, but the Int writer traps in debug.
private struct JerkgramNativeHistoryIndexMarker: Encodable {
    let version: Int32
}
private let legacyHistoryMarker = CodableEntry(JerkgramNativeHistoryIndexMarker(version: 1))

// A V1 key is only a hint. Authority must come from this account's live
// Postbox and a complete native history record at precisely that key.
// Never adopt orphan keys, ambiguous clear generations, partial records or
// explicit transaction copies. Read-only review/export never rewrites storage.
private func verifiedWinterHistory(_ message: Message, transaction: Transaction, owner: Int64) -> Bool {
    guard let state = transaction.getState() as? AuthorizedAccountState else { return false }
    let peer = state.peerId.toInt64()
    guard (state.isTestingEnvironment ? ~peer : peer) == owner,
          message.id.namespace == Namespaces.Message.Cloud, message.id.id > 0,
          message.canDisplayJerkgramHistory,
          jerkgramPermitsNativeHistory(transaction: transaction, row: message, owner: state.peerId) else { return false }
    let records = message.attributes.compactMap { $0 as? JerkgramMessageAttribute }
    guard records.count == 1, let record = records.first,
          !record.isLocalHistoryCopy, record.historyGeneration == nil, record.localHistoryMediaIntact else { return false }
    let count = record.editHistoryTexts.count
    if record.originalText == nil {
        // Winter stored no original for a deletion without a caption.
        // Require the independent, ordered attachment snapshot as evidence.
        guard record.isDeleted, count == 0, record.originalObservedAtMs == nil,
              message.text.isEmpty, record.originalEntities.isEmpty,
              message.textEntitiesAttribute?.entities.isEmpty != false,
              let media = record.localHistoryMedia, !media.isEmpty,
              areMediaArraysEqual(message.media, media) else { return false }
    }
    guard count <= 30, record.editHistoryDates.count == count, record.editHistorySnapshots.count == count,
          record.editHistoryEntities.count == count, record.editObservedAtMs.count == count,
          record.editObservedAtMs.allSatisfy({ $0 > 0 }),
          record.editHistoryDates.allSatisfy({ Int32($0) != nil }) else { return false }
    if record.isDeleted {
        return record.deletedAt == message.timestamp && (record.deletedObservedAtMs ?? 0) > 0
    }
    return count > 0 && (record.originalObservedAtMs ?? 0) > 0 && record.deletedObservedAtMs == nil
}

private struct HistoryIndexEntry: Codable {
    let version: Int32
    let accountId: Int64
    private let stableId: Int32

    // Postbox's keyed codec has a signed 32-bit field, no UInt32
    // scalar container. Preserve the high bit of the native stable id.
    init(version: Int32, accountId: Int64, stableId: UInt32) {
        self.version = version
        self.accountId = accountId
        self.stableId = Int32(bitPattern: stableId)
    }

    func matches(_ id: UInt32) -> Bool {
        return self.stableId == Int32(bitPattern: id)
    }
}

private func historyKey(_ id: MessageId) -> ValueBoxKey {
    let key = ValueBoxKey(length: 16)
    key.setInt64(0, value: id.peerId.toInt64())
    key.setInt32(8, value: id.namespace)
    key.setInt32(12, value: id.id)
    return key
}

// A failed checked lookup prevents this edit/deletion from being captured.
// A foreign or unsupported marker is an intentional refusal, not an IO error.
// Mutated on the account Postbox queue. Only a value copy reaches Settings.
public struct JerkgramHistoryCaptureStatus: Equatable {
    public private(set) var storageUnavailable = false
    public private(set) var droppedNewEvents = 0

    fileprivate mutating func missed() {
        self.storageUnavailable = true
        if self.droppedNewEvents < Int.max { self.droppedNewEvents += 1 }
    }

    fileprivate mutating func indexAvailable() {
        self.storageUnavailable = false
    }
}

func ownsHistory(_ transaction: Transaction, _ settings: JerkgramOptions) -> Bool {
    guard let state = transaction.getState() as? AuthorizedAccountState else { return false }
    let id = state.peerId.toInt64()
    return settings.accountId == (state.isTestingEnvironment ? ~id : id)
}

extension Message {
    var permitsDeletedHistoryTransfer: Bool {
        guard self.canDisplayJerkgramHistory else { return false }
        let markers = self.attributes.compactMap { $0 as? JerkgramMessageAttribute }
        guard markers.count == 1, let marker = markers.first, marker.isDeleted, marker.historyGeneration == nil,
              marker.localHistoryMediaIntact else { return false }
        return true
    }
}

public extension Message {
    /// Decide before building text, thumbnails, sender labels or accessibility actions.
    /// The common case does not need to read account preferences.
    func isVisibleInJerkgramHistory(showDeleted: @autoclosure () -> Bool) -> Bool {
        guard let history = self.attributes.first(where: { ($0 as? JerkgramMessageAttribute)?.isDeleted == true }) as? JerkgramMessageAttribute else {
            return true
        }
        // A verified, explicitly retained conversation remains the local
        // history when passive capture or the deleted-message switch is off.
        return (history.isLocalHistoryCopy || showDeleted()) && history.localHistoryMediaIntact && self.canDisplayJerkgramHistory
    }

    var canDisplayJerkgramHistory: Bool {
        guard self.id.namespace == Namespaces.Message.Cloud, self.id.peerId.namespace != Namespaces.Peer.SecretChat,
              !self.isSelfExpiring, !self.containsSecretMedia, !self.isCopyProtected(),
              !self.attributes.contains(where: { $0 is AutoremoveTimeoutMessageAttribute || $0 is AutoclearTimeoutMessageAttribute }),
              !self.attributes.contains(where: { ($0 as? RestrictedContentMessageAttribute)?.rules.isEmpty == false || $0 is EphemeralMessageAttribute }),
              !self.media.contains(where: { $0 is TelegramMediaExpiredContent || $0 is TelegramMediaPaidContent }),
              !self.media.contains(where: { $0 is TelegramMediaAction }) || jerkgramIsLocalHistoryCopy(self),
              let peer = self.peers[self.id.peerId] else { return false }
        if let group = peer as? TelegramGroup { return group.membership == .Member }
        if let channel = peer as? TelegramChannel { return channel.participationStatus == .member && channel.restrictionInfo == nil }
        return peer is TelegramUser
    }
}

// Compute the write set before a multi-message local copy can commit.
// The caller writes these keys in the transaction that creates the outbox entry.
struct JerkgramHistoryIndexBatch {
    private(set) var lookupFailed = false
    private var entries: [(ItemCacheEntryId, CodableEntry)] = []

    private(set) var refusal = "INDEX"

    mutating func admit(_ message: Message, settings: JerkgramOptions, transaction: Transaction,
                        verifiedLiveId: UInt32? = nil) -> Bool {
        let id = ItemCacheEntryId(collectionId: historyCollection, key: historyKey(message.id))
        switch transaction.checkedItemCacheEntry(id: id) {
        case .failed:
            lookupFailed = true
            refusal = "INDEXREAD"
            return false
        case let .entry(previous):
            if previous != legacyHistoryMarker {
                guard let marker = previous.get(HistoryIndexEntry.self), CodableEntry(marker) == previous,
                      marker.version == 2, marker.accountId == settings.accountId else {
                    refusal = "INDEXOWNER"
                    return false
                }
                if marker.matches(message.stableId) { return true }
            }
            // Re-inserting a missing cloud row assigns a new Postbox stableId.
            // Replace an orphan hint only for a clean row verified against both
            // server reads. Never attach old history to the reinserted row.
            guard let current = transaction.getMessage(message.id), current.id == message.id,
                  current.stableId == message.stableId, current.stableVersion == message.stableVersion else {
                refusal = "INDEXROW"
                return false
            }
            let fresh = verifiedLiveId == current.stableId && ownsHistory(transaction, settings)
                && current.id.namespace == Namespaces.Message.Cloud && current.id.id > 0
                && !message.attributes.contains(where: { $0 is JerkgramMessageAttribute })
                && !current.attributes.contains(where: { $0 is JerkgramMessageAttribute })
            guard fresh || (previous == legacyHistoryMarker &&
                verifiedWinterHistory(current, transaction: transaction, owner: settings.accountId)) else {
                refusal = "INDEXHISTORY"
                return false
            }
        case .missing:
            break
        }
        guard let entry = CodableEntry(HistoryIndexEntry(version: 2, accountId: settings.accountId,
                                                         stableId: message.stableId)) else {
            lookupFailed = true
            refusal = "INDEX"
            return false
        }
        entries.append((id, entry))
        return true
    }

    func apply(in transaction: Transaction) {
        for (id, value) in entries { transaction.putItemCacheEntry(id: id, entry: value) }
    }
}

// An interactive removal can delete an edited live message as well as a
// previously saved deletion. Never invalidate another account's marker, a
// reused message id, or a marker written by a future version.
func removeJerkgramHistoryIndex(_ message: Message, settings: JerkgramOptions, transaction: Transaction) {
    guard message.id.namespace == Namespaces.Message.Cloud, ownsHistory(transaction, settings),
          message.attributes.contains(where: { $0 is JerkgramMessageAttribute }) else { return }
    let item = ItemCacheEntryId(collectionId: historyCollection, key: historyKey(message.id))
    guard case let .entry(raw) = transaction.checkedItemCacheEntry(id: item) else { return }
    if raw == legacyHistoryMarker {
        guard let current = transaction.getMessage(message.id), current.id == message.id,
              current.stableId == message.stableId, current.stableVersion == message.stableVersion,
              verifiedWinterHistory(current, transaction: transaction, owner: settings.accountId) else { return }
    } else {
        guard let proof = raw.get(HistoryIndexEntry.self), proof.version == 2, CodableEntry(proof) == raw,
              proof.accountId == settings.accountId, proof.matches(message.stableId) else { return }
    }
    transaction.removeItemCacheEntry(id: item)
}

private func indexHistory(_ message: Message, settings: JerkgramOptions, transaction: Transaction) -> Bool {
    var batch = JerkgramHistoryIndexBatch()
    guard batch.admit(message, settings: settings, transaction: transaction) else {
        if batch.lookupFailed { settings.historyCapture.missed() }
        return false
    }
    batch.apply(in: transaction)
    if settings.historyCapture.storageUnavailable { settings.historyCapture.indexAvailable() }
    return true
}

private func retainedAttributes(_ attributes: [MessageAttribute], replacing history: JerkgramMessageAttribute?) -> [MessageAttribute] {
    var result = attributes.filter { !($0 is JerkgramMessageAttribute) }
    if let history { result.append(history) }
    return result
}

private func newHistory(_ message: Message, observed: Int64) -> JerkgramMessageAttribute {
    JerkgramMessageAttribute(originalText: message.text, editHistoryTexts: [], editHistoryDates: [], isDeleted: false,
        deletedAt: 0, originalEntities: message.textEntitiesAttribute?.entities ?? [], originalObservedAtMs: observed)
}

struct JerkgramMessageHistory {
    let transaction: Transaction
    let historyOptions: JerkgramOptions?
    var mediaBox: MediaBox? = nil

    /// On local deletion only the sender's first deletion is retained. A second
    /// explicit deletion removes the local record. Duplicate server updates are
    /// different, they must leave the existing observation and its age alone.
    func retainedMessageIds(_ ids: [MessageId], interactive: Bool = false,
                            preserving: ((Set<MediaResourceId>) -> Void)? = nil) -> Set<MessageId> {
        guard !ids.isEmpty else { return [] }
        let options = self.historyOptions
        let configuration = options?.retention.state
        let canCapture = options.map { $0.current.contains(.saveDeleted) && ownsHistory(self.transaction, $0) } ?? false
        let owner = canCapture ? (self.transaction.getState() as? AuthorizedAccountState)?.peerId : nil
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var retained = Set<MessageId>()
        var captured = false
        for id in ids where id.namespace == Namespaces.Message.Cloud && !retained.contains(id) {
            // Admission of a new observation is independent of preservation
            // of old ones. Re-delivery must not reset expiry or remove rows.
            guard let options, let owner, configuration?.permitsHistory(chat: id.peerId.toInt64()) == true else {
                if !interactive && jerkgramKeepsSynchronizedHistory(self.transaction, id) { retained.insert(id) }
                continue
            }
            self.transaction.updateMessage(id, update: { message in
                if jerkgramIsSavedHistoryDeletion(message) {
                    if !interactive { retained.insert(id) }
                    return .skip
                }
                if interactive && message.author?.id != owner && message.flags.contains(.Incoming) { return .skip }
                guard message.canDisplayJerkgramHistory,
                      jerkgramPermitsNativeHistory(transaction: self.transaction, row: message, owner: owner),
                      indexHistory(message, settings: options, transaction: self.transaction) else { return .skip }
                let previous = message.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute
                let history = (previous ?? newHistory(message, observed: now)).withUpdatedDeleted(
                    isDeleted: true, deletedAt: message.timestamp, observedAtMs: now,
                    localHistoryMedia: message.media.isEmpty ? nil : message.media)
                if let mediaBox = self.mediaBox {
                    let resources = captureJerkgramAttachment(transaction: self.transaction, mediaBox: mediaBox,
                        options: options, message: message, observed: now)
                    if !resources.isEmpty { preserving?(resources) }
                }
                captured = true
                retained.insert(id)
                return .update(StoreMessage(updating: message,
                    attributes: retainedAttributes(message.attributes, replacing: history), tags: message.tags))
            })
        }
        if captured, let options { self.transaction.afterCommit { options.historyWritten.set(true) } }
        return retained
    }

    func withPreviousVersion(_ previous: Message, incoming: Message?, merged: StoreMessage) -> StoreMessage {
        guard let options = self.historyOptions, options.current.contains(.saveEditHistory),
              let incoming, incoming.id == previous.id,
              options.retention.state?.permitsHistory(chat: previous.id.peerId.toInt64()) == true,
              previous.canDisplayJerkgramHistory, merged.permitsJerkgramHistory else { return merged }
        let before = previous.textEntitiesAttribute?.entities ?? []
        let after = (merged.attributes.first { $0 is TextEntitiesMessageAttribute } as? TextEntitiesMessageAttribute)?.entities ?? []
        guard previous.text != merged.text || before != after else { return merged }
        // The incoming row still has its own timers and nested attachments.
        // Check both versions before reserving an index slot for this edit.
        guard let owner = (self.transaction.getState() as? AuthorizedAccountState)?.peerId,
              ownsHistory(self.transaction, options),
              jerkgramPermitsNativeHistory(transaction: self.transaction, row: previous, owner: owner),
              jerkgramPermitsNativeHistory(transaction: self.transaction, row: incoming, owner: owner) else { return merged }
        let existing = previous.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute
        guard existing?.isDeleted != true, indexHistory(previous, settings: options, transaction: self.transaction) else { return merged }
        let date = (merged.attributes.first { $0 is EditedMessageAttribute } as? EditedMessageAttribute)?.date ?? merged.timestamp
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let stickers = (previous.attributes.first { $0 is EmbeddedMediaStickersMessageAttribute } as? EmbeddedMediaStickersMessageAttribute)?.files ?? []
        let history = (existing ?? newHistory(previous, observed: now)).withAddedEditVersion(text: previous.text,
            date: date, entities: before, inlineStickerFiles: stickers, observedAtMs: now)
        self.transaction.afterCommit { options.historyWritten.set(true) }
        return merged.withUpdatedAttributes(retainedAttributes(merged.attributes, replacing: history))
    }
}

extension Message {
    // Server refreshes do not supply client history. Carry only the previous
    // versions of this same live message, without treating a refresh as an edit.
    func jerkgramVersionsForRefresh(_ updated: StoreMessage) -> JerkgramMessageAttribute? {
        guard let history = self.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute,
              !history.isDeleted, case let .Id(id) = updated.id, id == self.id,
              self.canDisplayJerkgramHistory, updated.permitsJerkgramHistory,
              !updated.attributes.contains(where: { $0 is JerkgramMessageAttribute }) else { return nil }
        return history
    }
}

private func permitsHistoryRefresh(_ attributes: [MessageAttribute], _ media: [Media]) -> Bool {
    !attributes.contains(where: {
        $0 is AutoremoveTimeoutMessageAttribute || $0 is AutoclearTimeoutMessageAttribute ||
            ($0 as? RestrictedContentMessageAttribute)?.rules.isEmpty == false || $0 is EphemeralMessageAttribute
    }) && !media.contains(where: { $0 is TelegramMediaPaidContent || $0 is TelegramMediaExpiredContent || $0 is TelegramMediaAction })
}

extension JerkgramMessageAttribute {
    public func permitsEditHistoryRefresh(attributes: [MessageAttribute], media: [Media]) -> Bool {
        return self.carriesLocalEditHistory && permitsHistoryRefresh(attributes, media)
    }
}

extension StoreMessage {
    var permitsJerkgramHistory: Bool {
        !self.flags.contains(.CopyProtected) && permitsHistoryRefresh(self.attributes, self.media)
    }
}

// Read the next page only after the previous transaction ended. Only index
// entries written by this implementation prove ownership for automatic expiry.
func expireJerkgramHistoryPage(transaction: Transaction, options: JerkgramOptions, policy: JerkgramRetentionConfiguration,
                        after: ValueBoxKey?, nowMs: Int64) -> ValueBoxKey? {
    guard ownsHistory(transaction, options), let state = options.retention.authorizedState(policy) else { return nil }
    let keys = transaction.itemCacheKeys(collectionId: historyCollection, after: after, limit: 64)
    for key in keys where key.length == 16 {
        let index = ItemCacheEntryId(collectionId: historyCollection, key: key)
        guard let entry = transaction.retrieveItemCacheEntry(id: index),
              let owner = entry.get(HistoryIndexEntry.self), CodableEntry(owner) == entry, owner.version == 2, owner.accountId == options.accountId, key.getInt32(8) == Namespaces.Message.Cloud else { continue }
        let id = MessageId(peerId: PeerId(key.getInt64(0)), namespace: key.getInt32(8), id: key.getInt32(12))
        guard let message = transaction.getMessage(id) else {
            if transaction.confirmedMissingHistoryIndex(id) {
                transaction.removeItemCacheEntry(id: index)
            }
            continue
        }
        guard owner.matches(message.stableId),
              let history = message.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute else {
            transaction.removeItemCacheEntry(id: index)
            continue
        }
        let duration = state.duration(id.peerId.toInt64())
        switch jerkgramNativeHistoryExpiry(history, duration: duration, nowMs: nowMs, currentText: message.text,
            currentEntities: message.textEntitiesAttribute?.entities ?? []) {
        case .unchanged: break
        case .removeRetainedRow:
            transaction.removeItemCacheEntry(id: index)
            transaction.deleteMessages([id], forEachMedia: nil)
        case let .replaceAttribute(replacement):
            if replacement == nil { transaction.removeItemCacheEntry(id: index) }
            transaction.updateMessage(id, update: { current in
                .update(StoreMessage(updating: current,
                    attributes: retainedAttributes(current.attributes, replacing: replacement), tags: current.tags))
            })
        }
    }
    return keys.count == 64 ? keys.last : nil
}

func managedJerkgramHistory(postbox: Postbox, options: JerkgramOptions) -> Signal<Never, NoError> {
    let queue = Queue.concurrentDefaultQueue()
    // Probe previous sessions only when an explicitly authorized finite policy
    // exists. Merely opening the app with defaults must never start expiry.
    let hasRows = postbox.transaction { transaction -> Void in
        if !transaction.itemCacheKeys(collectionId: historyCollection, after: nil, limit: 1).isEmpty {
            transaction.afterCommit { options.historyWritten.set(true) }
        }
    }
    let changes = hasRows |> mapToSignal { _ in options.historyWritten.get() }
    return options.retention.authorizedHistory
    |> mapToSignal { policy -> Signal<(Bool, JerkgramRetentionConfiguration?), NoError> in
        guard let policy else { return .single((false, nil)) }
        return changes |> map { ($0, Optional(policy)) }
    }
    |> deliverOn(Queue(name: "org.jerkgram.history.expiry"))
    |> mapToSignal { written, policy -> Signal<Never, NoError> in
        guard written, let policy, policy.hasFiniteHistory else { return .complete() }
        func sweep(_ after: ValueBoxKey?, _ now: Int64) -> Signal<Never, NoError> {
            return postbox.transaction { transaction in
                let next = expireJerkgramHistoryPage(transaction: transaction, options: options, policy: policy, after: after, nowMs: now)
                // Publish idle on the same queue and in the same commit order
                // as capture. A write after the last page must restart expiry.
                if next == nil && transaction.itemCacheKeys(collectionId: historyCollection, after: nil, limit: 1).isEmpty {
                    transaction.afterCommit { options.historyWritten.set(false) }
                }
                return next
            }
            |> mapToSignal { next -> Signal<Never, NoError> in
                guard let next else { return .complete() }
                return sweep(next, now) |> delay(0.05, queue: queue)
            }
        }
        let pass = deferred { sweep(nil, Int64(Date().timeIntervalSince1970 * 1000)) }
        return (pass |> then(Signal<Never, NoError>.complete() |> suspendAwareDelay(6 * 60 * 60, granularity: 15 * 60, queue: queue))) |> restart
    }
}

/// Retain one digest per Postbox page, never the message bodies. The same index
/// as automatic expiry proves provenance, and a changed page is left intact.
public final class JerkgramMessageHistorySelection {
    fileprivate struct Page {
        let after: ValueBoxKey?
        let digest: Data
        let skippedRows: Bool
    }

    fileprivate let instance: UUID
    fileprivate var pages: [Page] = []
    public fileprivate(set) var captureStatus = JerkgramHistoryCaptureStatus()
    public fileprivate(set) var bytes: Int64 = 0
    public fileprivate(set) var incomplete = false
    fileprivate var finishedReading = false
    fileprivate var verifiedOnly = false

    // Only a completed read can offer a second, explicitly narrower action.
    // The original selection stays invalid for a full clear or export.
    public var verifiedMessagesOnly: JerkgramMessageHistorySelection? {
        guard finishedReading, !pages.isEmpty else { return nil }
        let subset = JerkgramMessageHistorySelection(instance: instance)
        subset.pages = pages
        subset.bytes = bytes
        subset.verifiedOnly = true
        return subset
    }

    public var verifiedMessagesEmpty: Bool { finishedReading && pages.isEmpty }

    fileprivate init(instance: UUID) { self.instance = instance }
}

private struct ReviewedHistoryPage {
    var next: ValueBoxKey?
    var bytes: Int64 = 0
    var identities = Data()
    var entries: [MessageHistoryRemoval] = []
    var incomplete = false
    var readFailed = false

    init(_ transaction: Transaction, owner: Int64, after: ValueBoxKey?,
         reviewCopy: ((Message, JerkgramMessageAttribute, Int64) -> Void)? = nil,
         observe: ((Message, JerkgramMessageAttribute) -> Void)? = nil) {
        guard let rows = transaction.checkedItemCacheEntries(collectionId: historyCollection, after: after, limit: 64) else {
            self.incomplete = true
            self.readFailed = true
            return
        }
        self.next = rows.count == 64 ? rows.last?.0 : nil
        for (key, raw) in rows {
            let item = ItemCacheEntryId(collectionId: historyCollection, key: key)
            guard key.length == 16, key.getInt32(8) == Namespaces.Message.Cloud else {
                self.incomplete = true
                continue
            }
            let winter = raw == legacyHistoryMarker
            let proof = winter ? nil : raw.get(HistoryIndexEntry.self)
            if !winter {
                guard let proof, proof.version == 2, proof.accountId == owner, CodableEntry(proof) == raw else {
                    self.incomplete = true
                    continue
                }
            }
            let id = MessageId(peerId: PeerId(key.getInt64(0)), namespace: key.getInt32(8), id: key.getInt32(12))
            guard let message = transaction.getMessage(id) else {
                // A dangling native index does not establish ownership. Keep
                // that row and its marker, reject export and full cleanup, but
                // finish checking independent rows for the verified subset.
                switch transaction.checkedHistoryGap(id) {
                case .missingIndex:
                    // Older interactive deletions could leave a v2 marker.
                    if winter { self.incomplete = true }
                case .missingBody:
                    self.incomplete = true
                case nil:
                    self.readFailed = true
                    self.incomplete = true
                }
                continue
            }
            guard message.id == id, message.canDisplayJerkgramHistory,
                  (winter ? verifiedWinterHistory(message, transaction: transaction, owner: owner) : proof?.matches(message.stableId) == true) else {
                self.incomplete = true
                continue
            }
            let records = message.attributes.compactMap { $0 as? JerkgramMessageAttribute }
            guard records.count == 1, let record = records.first, record.historyGeneration == nil else {
                self.incomplete = true
                continue
            }
            let count = record.editHistoryTexts.count
            let lengths = [record.editHistoryDates.count, record.editHistorySnapshots.count,
                           record.editHistoryEntities.count, record.editObservedAtMs.count]
            if let observe {
                // Older rows can precede dates, snapshots or local observation
                // times. They are readable but never gain deletion authority.
                guard count <= 64, lengths.allSatisfy({ $0 == 0 || $0 == count }),
                      record.localHistoryMediaIntact,
                      let state = transaction.getState() as? AuthorizedAccountState,
                      jerkgramPermitsConversationCopy(transaction: transaction, peer: id.peerId, owner: state.peerId) else {
                    self.incomplete = true
                    continue
                }
                observe(message, record)
                continue
            }
            guard count <= 64, record.localHistoryMediaIntact, lengths.allSatisfy({ $0 == count }),
                  !record.isDeleted || record.deletedObservedAtMs != nil else {
                self.incomplete = true
                continue
            }
            let payload = CodableEntry(legacyValue: record).data
            self.bytes += Int64(payload.count)
            if winter { self.identities.append(Data("winter1/".utf8)) }
            self.identities.append(Data("\(id.peerId.toInt64())/\(id.id)/\(message.stableId)/\(message.stableVersion)/".utf8))
            self.identities.append(sha256Digest(payload))
            self.entries.append(MessageHistoryRemoval(item: item, message: message, removesMessage: record.isDeleted))
            if record.isDeleted && record.isLocalHistoryCopy {
                reviewCopy?(message, record, Int64(payload.count))
            }
        }
    }
}

func jerkgramHistorySelection(postbox: Postbox, options: JerkgramOptions, removing: JerkgramMessageHistorySelection?,
                               preserving: Set<MessageId> = [],
                               reviewCopy: ((Message, JerkgramMessageAttribute, Int64) -> Void)? = nil,
                               allowed: @escaping () -> Bool, pageCommitted: @escaping () -> Void = {}) -> Signal<JerkgramMessageHistorySelection, NoError> {
    return deferred {
        let result = JerkgramMessageHistorySelection(instance: postbox.jerkgramHistoryOwnerInstance)
        var after: ValueBoxKey?
        var index = 0
        // Mutable cursors are per subscription and confined to this Postbox.
        return postbox.transaction { transaction -> (done: Bool, checks: [MessageHistoryRemoval]) in
            guard allowed(), ownsHistory(transaction, options),
                  transaction.jerkgramHistoryOwnerInstance == result.instance else {
                result.incomplete = true
                return (true, [])
            }
            result.captureStatus = options.historyCapture
            if let removing {
                guard !removing.incomplete, result.instance == removing.instance, index < removing.pages.count else {
                    result.incomplete = true
                    return (true, [])
                }
                let requested = removing.pages[index]
                index += 1
                let page = ReviewedHistoryPage(transaction, owner: options.accountId, after: requested.after)
                guard !page.readFailed, !page.entries.isEmpty, page.incomplete == requested.skippedRows,
                      (!page.incomplete || removing.verifiedOnly), sha256Digest(page.identities) == requested.digest else {
                    result.incomplete = true
                    return (true, [])
                }
                // A retained attachment needs its ownership receipt for a later
                // media clear. Verify the whole page before narrowing the write.
                let checks = preserving.isEmpty ? page.entries : page.entries.filter { !preserving.contains($0.index.id) }
                for row in checks {
                    guard allowed() else { result.incomplete = true; return (true, []) }
                    let id = row.index.id
                    if row.removesMessage {
                        // Storage cleanup has a separate, user-selected media
                        // stage. Never schedule an unreviewed second file sweep.
                        transaction.deleteMessages([id], forEachMedia: nil)
                    } else {
                        transaction.updateMessage(id, update: { current in
                            .update(StoreMessage(updating: current,
                                attributes: retainedAttributes(current.attributes, replacing: nil), tags: current.tags))
                        })
                    }
                    transaction.removeItemCacheEntry(id: row.item)
                }
                return (index == removing.pages.count, checks)
            } else {
                let page = ReviewedHistoryPage(transaction, owner: options.accountId, after: after, reviewCopy: reviewCopy)
                if !page.entries.isEmpty {
                    result.pages.append(.init(after: after, digest: sha256Digest(page.identities), skippedRows: page.incomplete))
                    result.bytes += page.bytes
                }
                if page.incomplete { result.incomplete = true }
                if page.readFailed { return (true, []) }
                after = page.next
                result.finishedReading = after == nil && allowed()
                return (after == nil, [])
            }
        }
        |> mapToSignal { step -> Signal<Bool, NoError> in
            guard !step.checks.isEmpty else { return .single(step.done) }
            return postbox.verifyHistoryRemovals(step.checks, retained: { attributes in
                !attributes.contains(where: { $0 is JerkgramMessageAttribute })
            })
            |> map { verified in
                guard verified, allowed() else { result.incomplete = true; return true }
                pageCommitted()
                return step.done
            }
        }
        |> restart
        |> filter { $0 }
        |> take(1)
        |> map { _ in result }
    }
}

/// The undo overlay holds only these identities. A saved deletion must
/// never fall back to deleting a live message or posting a second RPC.
public struct JerkgramLocalDeletion: Equatable {
    fileprivate let instance: UUID
    public let id: MessageId
    public let threadId: Int64?
    fileprivate let stableId: UInt32
    fileprivate let version: UInt32

    init?(_ message: Message, instance: UUID) {
        guard message.id.id > 0, message.id.namespace == Namespaces.Message.Cloud,
              message.canDisplayJerkgramHistory else { return nil }
        let markers = message.attributes.compactMap { $0 as? JerkgramMessageAttribute }
        guard markers.count == 1, let marker = markers.first, marker.isDeleted,
              marker.historyGeneration == nil, marker.localHistoryMediaIntact else { return nil }
        self.instance = instance
        self.id = message.id
        self.threadId = message.threadId
        self.stableId = message.stableId
        self.version = message.stableVersion
    }
}

func jerkgramDeleteLocalHistory(postbox: Postbox, options: JerkgramOptions, targets: [JerkgramLocalDeletion], allowed: @escaping () -> Bool = { true }) -> Signal<Bool, NoError> {
    guard let first = targets.first else { return .single(false) }
    return postbox.transaction { transaction -> [MessageHistoryRemoval] in
        guard allowed(), ownsHistory(transaction, options), transaction.jerkgramHistoryOwnerInstance == postbox.jerkgramHistoryOwnerInstance else { return [] }
        var removals = [MessageHistoryRemoval]()
        var attachments = [MessageId]()
        for target in targets {
            guard target.id.peerId == first.id.peerId, let message = transaction.getMessage(target.id),
                  JerkgramLocalDeletion(message, instance: postbox.jerkgramHistoryOwnerInstance) == target else { return [] }
            let item = ItemCacheEntryId(collectionId: historyCollection, key: historyKey(target.id))
            switch transaction.checkedItemCacheEntry(id: item) {
            case .failed: return []
            case .missing: break
            case let .entry(raw):
                if raw == legacyHistoryMarker {
                    guard verifiedWinterHistory(message, transaction: transaction, owner: options.accountId) else { return [] }
                } else {
                    guard let entry = raw.get(HistoryIndexEntry.self), entry.version == 2, CodableEntry(entry) == raw,
                          entry.accountId == options.accountId, entry.matches(message.stableId) else { return [] }
                }
            }
            removals.append(MessageHistoryRemoval(item: item, message: message, removesMessage: true))
            if !message.media.isEmpty || jerkgramIsLocalHistoryCopy(message) { attachments.append(target.id) }
        }
        // The account can change while a large selection is being checked.
        guard allowed() else { return [] }
        for id in attachments {
            if let message = transaction.getMessage(id) {
                removeJerkgramAttachment(transaction: transaction, mediaBox: postbox.mediaBox, options: options, message: message)
            }
        }
        for removal in removals {
            transaction.removeItemCacheEntry(id: removal.item)
        }
        transaction.deleteMessages(targets.map { $0.id }, forEachMedia: nil)
        return removals
    }
    |> mapToSignal { removals -> Signal<Bool, NoError> in
        guard !removals.isEmpty else { return .single(false) }
        return postbox.verifyHistoryRemovals(removals, retained: { _ in false })
    }
}

/// Read the same owner-checked rows as storage review. The callback
/// runs outside Postbox and finishes before the next page is requested.
/// No history survives in the signal after disposal.
func jerkgramCollectHistory(postbox: Postbox, options: JerkgramOptions, allowed: @escaping () -> Bool, consume: @escaping (Message, JerkgramMessageAttribute) -> Bool)
    -> Signal<Bool, NoError> {
    return deferred {
        let instance = postbox.jerkgramHistoryOwnerInstance
        var after: ValueBoxKey?
        return postbox.transaction { transaction -> (Bool, Bool, [(Message, JerkgramMessageAttribute)]) in
            guard allowed(), options.accountId > 0, ownsHistory(transaction, options),
                  transaction.jerkgramHistoryOwnerInstance == instance else { return (true, false, []) }
            var rows: [(Message, JerkgramMessageAttribute)] = []
            let page = ReviewedHistoryPage(transaction, owner: options.accountId, after: after, observe: { rows.append(($0, $1)) })
            after = page.next
            return (after == nil, !page.incomplete, rows)
        }
        |> deliverOn(Queue(name: "org.jerkgram.history.export"))
        |> map { done, complete, rows -> Bool? in
            guard allowed(), complete else { return false }
            for (message, record) in rows {
                guard allowed(), consume(message, record) else { return false }
            }
            return done ? allowed() : nil
        }
        |> restart
        |> filter { $0 != nil }
        |> take(1)
        |> map { $0 == true }
    }
}

public extension Account {
    func jerkgramLocalDeletion(_ message: Message) -> JerkgramLocalDeletion? {
        return JerkgramLocalDeletion(message, instance: self.postbox.jerkgramHistoryOwnerInstance)
    }

    /// The optional admission check runs on the Postbox queue before any writes.
    func jerkgramDeleteLocalCopies(_ targets: [JerkgramLocalDeletion], allowed: @escaping () -> Bool = { true }) -> Signal<Bool, NoError> {
        return jerkgramDeleteLocalHistory(postbox: self.postbox, options: self.jerkgramOptions, targets: targets, allowed: allowed)
    }

    /// Re-evaluate the whole inventory immediately before handing it to
    /// Files. Keep the aggregate live until its delegate accepts or cancels.
    func jerkgramArchiveCopyAccess(chats: Set<Int64>) -> Signal<Bool, NoError> {
        var groups = Set<PeerId>()
        var users = Set<PeerId>()
        for chat in chats {
            // Imported IDs have not necessarily passed through Postbox.
            let raw = UInt64(bitPattern: chat)
            guard raw >> 59 == 0, ((raw >> 32) & 7) <= 2,
                  raw & ~(UInt64(7) << 32) != 0 else { return .single(false) }
            let peer = PeerId(chat)
            if peer == self.peerId { continue }
            if peer.namespace == Namespaces.Peer.CloudUser {
                users.insert(peer)
            } else {
                groups.insert(peer)
            }
        }
        if groups.isEmpty && users.isEmpty { return .single(true) |> then(.never()) }
        let validation = PeerDataValidation(peers: groups, cached: users,
            peer: jerkgramCanCopyFromGroup, data: jerkgramCanCopyFromUser)
        let key = PostboxViewKey.peerDataValidation(validation)
        return self.postbox.combinedView(keys: [key])
        |> map { view in (view.views[key] as? PeerDataValidationView)?.allowed == true }
        |> distinctUntilChanged
    }

    func jerkgramExportMessages(allowed: @escaping () -> Bool,
                                consume: @escaping (EngineMessage, JerkgramMessageAttribute, [JerkgramArchiveAttachment]) -> Bool)
        -> Signal<Bool, NoError> {
        return deferred {
            var prepared = false
            return jerkgramCollectHistory(postbox: self.postbox, options: self.jerkgramOptions, allowed: allowed) { message, attribute in
                guard allowed() else { return false }
                if attribute.isDeleted && !prepared {
                    guard jerkgramPrepareAttachmentSnapshot(self, allowed: allowed) != nil else { return false }
                    prepared = true
                }
                guard let files = JerkgramArchiveAttachment.collect(postbox: self.postbox, options: self.jerkgramOptions,
                                                                   source: message, attribute: attribute) else { return false }
                return allowed() && consume(EngineMessage(message), attribute, files)
            }
        }
    }

    func jerkgramReviewMessages(removing selection: JerkgramMessageHistorySelection? = nil, preserving: Set<MessageId> = [], allowed: @escaping () -> Bool, pageCommitted: @escaping () -> Void = {})
        -> Signal<JerkgramMessageHistorySelection, NoError> {
        return jerkgramHistorySelection(postbox: self.postbox, options: self.jerkgramOptions, removing: selection, preserving: preserving, allowed: allowed, pageCommitted: pageCommitted)
    }
}
