import Foundation
#if canImport(Compression)
import Compression
#endif
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit

// Revalidate the full scope and the bytes on both sides of each outbox
// transition. Omit restricted rows or unavailable attachments only when
// confirmed for this exact set. They never authorize copying any content.
private struct RetainedOrigin {
    let resource: MediaResource
    let receipt: JerkgramRetainedResource
    let digest: String
    let length: Int64

    struct Part {
        let offset: Int64
        let limit: Int32
        let digest: String
    }

    // One bounded request at a time, independent of MediaBox, partial
    // downloads, and the retained-file fallback in State/Fetch.swift.
    func page(account: Account, offset: Int64, consumer: Int64, failed: @escaping (MTRpcError) -> Void) -> Signal<[Part]?, NoError> {
        guard account.jerkgramArchiveAccessAllowed, offset >= 0, offset < length else { return .single(nil) }
        let manager = account.network.multiplexedRequestManager
        if let locationResource = resource as? TelegramCloudMediaResource,
           let dc = (resource as? TelegramMultipartFetchableResource)?.datacenterId,
           dc > 0, dc <= Int(Int32.max),
           let reference = resource as? TelegramCloudMediaResourceWithFileReference,
           let location = locationResource.apiInputLocation(fileReference: reference.fileReference) {
            return manager.request(to: .main(dc), consumerId: consumer, resourceId: resource.id.stringRepresentation,
                data: Api.functions.upload.getFileHashes(location: location, offset: offset), tag: nil,
                continueInBackground: false, automaticFloodWait: false, expectedResponseSize: nil)
            |> mapToSignal { [self] response -> Signal<[Part]?, MTRpcError> in
                // Only an empty successful hash page can use a direct read.
                // Reader still compares every byte range to the staged file.
                if response.isEmpty {
                    guard account.jerkgramArchiveAccessAllowed, offset % 4096 == 0 else { return .single(nil) }
                    var limit: Int32 = 128 * 1024
                    while offset % Int64(limit) != 0 { limit /= 2 }
                    let chunk = limit
                    let expected = Int(min(length - offset, Int64(chunk)))
                    return manager.request(to: .main(dc), consumerId: consumer, resourceId: resource.id.stringRepresentation,
                        data: Api.functions.upload.getFile(flags: 0, location: location, offset: offset, limit: chunk),
                        tag: nil, continueInBackground: false, automaticFloodWait: false, expectedResponseSize: chunk)
                    |> map { result -> [Part]? in
                        guard case let .file(file) = result else { return nil }
                        let bytes = file.bytes.makeData()
                        guard bytes.count == expected else { return [] }
                        return [Part(offset: offset, limit: Int32(expected), digest: JerkgramConversationDigest.hex(bytes))]
                    }
                }
                guard response.count <= 1024 else { return .single([]) }
                var parts: [Part] = []
                for case let .fileHash(value) in response {
                    let bytes = value.hash.makeData()
                    guard bytes.count == 32 else { return .single([]) }
                    parts.append(Part(offset: value.offset, limit: value.limit, digest: hexString(bytes)))
                }
                return .single(parts.sorted { $0.offset < $1.offset })
            }
            |> `catch` { error -> Signal<[Part]?, NoError> in
                failed(error)
                return .single(nil)
            }
        }
        // WebFile uses inputWebFileLocation, not inputFileLocation. Its
        // origin is checked in chunks from Telegram's configured web DC.
        guard let web = resource as? WebFileReferenceMediaResource, length <= Int64(Int32.max) else { return .single(nil) }
        let limit: Int32 = 128 * 1024
        return currentWebDocumentsHostDatacenterId(postbox: account.postbox, isTestingEnvironment: account.testingEnvironment)
        |> take(1)
        |> mapToSignal { [self] dc -> Signal<[Part]?, NoError> in
            guard dc > 0, account.jerkgramArchiveAccessAllowed else { return .single(nil) }
            return manager.request(to: .main(Int(dc)), consumerId: consumer, resourceId: resource.id.stringRepresentation,
                data: Api.functions.upload.getWebFile(location: web.apiInputLocation, offset: Int32(offset), limit: limit),
                tag: nil, continueInBackground: false, automaticFloodWait: false, expectedResponseSize: limit)
            |> map { [self] result -> [Part]? in
                switch result {
                case let .webFile(file):
                    let bytes = file.bytes.makeData()
                    guard Int64(file.size) == length, bytes.count == Int(min(length - offset, Int64(limit))) else { return [] }
                    return [Part(offset: offset, limit: limit, digest: JerkgramConversationDigest.hex(bytes))]
                }
            }
            |> `catch` { error -> Signal<[Part]?, NoError> in
                failed(error)
                return .single(nil)
            }
        }
    }

    // Reconstruct the very same 1 MiB block checksum from the bytes that
    // passed server verification. Never substitute the checksum of a second
    // local read, which could have observed a different file.
    final class Reader {
        private let file: FileHandle
        private var block = Data()
        private var sums = Data()
        private(set) var position: Int64 = 0

        init?(_ item: RetainedOrigin) {
            guard item.length > 0, item.receipt.isPublished(),
                  let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: item.receipt.retained)) else { return nil }
            file = handle
        }

        deinit { try? file.close() }

        func accept(_ parts: [Part], for item: RetainedOrigin) -> Bool {
            guard !parts.isEmpty, item.receipt.isPublished() else { return false }
            let size = 1024 * 1024
            do {
                for part in parts {
                    guard part.offset == position, position < item.length,
                          part.limit > 0, part.limit <= Int32(size) else { return false }
                    // Telegram may describe the tail by the padded chunk
                    // limit. The document's own size bounds the last read.
                    let count = Int(min(Int64(part.limit), item.length - position))
                    var bytes = Data()
                    while bytes.count < count {
                        guard let next = try file.read(upToCount: count - bytes.count), !next.isEmpty else { return false }
                        bytes.append(next)
                    }
                    guard JerkgramConversationDigest.hex(bytes) == part.digest else { return false }
                    position += Int64(count)
                    block.append(bytes)
                    if block.count >= size {
                        sums.append(contentsOf: JerkgramConversationDigest.hex(block.prefix(size)).utf8)
                        block = Data(block.dropFirst(size))
                    }
                }
                if position == item.length {
                    if !block.isEmpty { sums.append(contentsOf: JerkgramConversationDigest.hex(block).utf8) }
                    guard JerkgramConversationDigest.hex(sums) == item.digest, item.receipt.isPublished() else { return false }
                }
                return true
            } catch {
                return false
            }
        }
    }
}

// Serialise scans without retaining a mapToSignal subscription for every
// earlier page. A cached attachment can complete synchronously. In that case
// the next cursor must still wait until the current start() has returned.
private enum RetainedStep<Cursor> {
    case advance(Cursor)
    case finish(Bool)
}

private func retainedHistorySteps<Cursor>(on queue: Queue, starting first: Cursor,
    _ step: @escaping (Cursor) -> Signal<RetainedStep<Cursor>, NoError>) -> Signal<Bool, NoError> {
    return Signal { subscriber in
        let current = MetaDisposable()
        let closed = Atomic<Bool>(value: false)
        func finish(_ value: Bool) {
            guard !closed.swap(true) else { return }
            subscriber.putNext(value)
            subscriber.putCompletion()
        }
        func run(_ cursor: Cursor) {
            guard !closed.with({ $0 }) else { return }
            current.set(nil)
            var emitted = false
            current.set((step(cursor) |> take(1) |> deliverOn(queue)).start(next: { transition in
                emitted = true
                switch transition {
                case let .finish(value): finish(value)
                case let .advance(next): queue.justDispatch { run(next) }
                }
            }, completed: {
                if !emitted { finish(false) }
            }))
        }
        queue.justDispatch { run(first) }
        return ActionDisposable {
            _ = closed.swap(true)
            current.dispose()
        }
    }
}

// Only missing cloud rows may be filled. Reject the entire snapshot on
// conflict before inserting its first row. Replacing a fetched message by a
// recent edit here would also replace the payload the user is about to verify.
func jerkgramStageMissingHistory(_ rows: [StoreMessage], transaction: Transaction, since: Double) -> Bool {
    guard !FetchedAnswerAge.isTooOldToStore(answeredAt: since) else { return false }
    if rows.isEmpty { return true }
    let surviving = fetchedMessagesWithoutRecentDeletions(transaction: transaction, messages: rows,
        logTag: "RetainedConversation", logPrefix: "history")
    guard surviving.count == rows.count else { return false }
    for row in rows {
        guard case let .Id(id) = row.id, transaction.recentMessageEdit(id, since: since) == nil,
              transaction.confirmedMissingHistoryIndex(id) else { return false }
    }
    guard !FetchedAnswerAge.isTooOldToStore(answeredAt: since) else { return false }
    _ = transaction.addMessages(rows, location: .Random)
    return true
}

// Backward-compatible outbox. Older builds reject both Int32.min and zero
// in jgRows before dispatch. Ordinary tickets remain byte-for-byte unchanged.
// Version 1 also binds an explicitly skipped attachment row to its original
// local identity and revision. Never interpret an older omission as consent
// to discard an ordinary message.
private enum RetainedRowList {
    static func encode(_ stored: [Int32], omitting excluded: Set<Int32>, attachments: [Int32: UInt64] = [:]) -> [Int32]? {
        guard !stored.isEmpty, Set(attachments.keys).isSubset(of: excluded), stored.count + excluded.count + 4 + attachments.count * 3 <= Int(Int32.max / 4) else { return nil }
        if excluded.isEmpty { return stored }
        var result: [Int32] = [.min, attachments.isEmpty ? 0 : 1, Int32(excluded.count)]
        result.reserveCapacity(3 + excluded.count + stored.count)
        result.append(contentsOf: excluded)
        if !attachments.isEmpty {
            result.append(Int32(attachments.count))
            for (id, version) in attachments {
                result.append(id)
                result.append(Int32(truncatingIfNeeded: version >> 32))
                result.append(Int32(truncatingIfNeeded: version))
            }
        }
        result.append(contentsOf: stored)
        return result
    }

    static func split(_ ids: [Int32], through upper: Int32) -> (stored: ArraySlice<Int32>, excluded: Set<Int32>, attachments: [Int32: UInt64])? {
        guard !ids.isEmpty else { return nil }
        guard ids.first == Int32.min else { return (ids[...], [], [:]) }
        guard ids.count >= 5, (0 ... 1).contains(ids[1]), ids[2] > 0 else { return nil }
        let end = 3 + Int(ids[2])
        guard end < ids.count else { return nil }
        var excluded = Set<Int32>()
        for id in ids[3 ..< end] {
            guard id > 0, id <= upper, excluded.insert(id).inserted else { return nil }
        }
        var attachments = [Int32: UInt64]()
        var cursor = end
        if ids[1] == 1 {
            let count = Int(ids[cursor])
            cursor += 1
            guard count > 0, count <= excluded.count, cursor + 3 * count < ids.count else { return nil }
            for _ in 0 ..< count {
                let id = ids[cursor]
                guard excluded.contains(id), attachments[id] == nil else { return nil }
                attachments[id] = UInt64(UInt32(bitPattern: ids[cursor + 1])) << 32 | UInt64(UInt32(bitPattern: ids[cursor + 2]))
                cursor += 3
            }
        }
        return (ids[cursor...], excluded, attachments)
    }
}

// A proof lives until the final transaction, often across thousands of
// pages. Keep the actual bytes, including for edits. Never authorize a
// match from a hash, a truncated prefix or an undecodable snapshot.
private enum RetainedText {
    case plain(String)
    #if canImport(Compression)
    case packed(Data, Int)
    case pending(Atomic<RetainedText>)

    private static let sizes = 1024 ... 1_048_576

    private static func compact(_ value: String) -> Self {
        let length = value.utf8.count
        let capacity = length - length / 8
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { output in
            guard let bytes = output.baseAddress else { return .plain(value) }
            var input = value
            let count = input.withUTF8 { source -> Int in
                guard let base = source.baseAddress else { return 0 }
                return compression_encode_buffer(bytes, capacity, base, length, nil, COMPRESSION_LZ4_RAW)
            }
            guard count > 0, count <= capacity else { return .plain(value) }
            return .packed(Data(bytes: bytes, count: count), length)
        }
    }
    #endif

    init(_ value: String, on worker: Queue, cancelled: Atomic<Bool>) {
        #if canImport(Compression)
        if Self.sizes.contains(value.utf8.count) {
            if worker.isCurrent() {
                self = cancelled.with({ $0 }) ? .plain(value) : Self.compact(value)
            } else {
                // Local-only rows first appear inside prepareForRecheck's
                // Postbox transaction. Compress them on the serial worker
                // ahead of its next step. A concurrent read can always use
                // the original. Never wait for compression under this lock.
                let slot = Atomic(value: Self.plain(value))
                self = .pending(slot)
                worker.justDispatch { [weak slot] in
                    guard let slot, !cancelled.with({ $0 }), case let .plain(input) = slot.with({ $0 }) else { return }
                    _ = slot.swap(Self.compact(input))
                }
            }
            return
        }
        #endif
        self = .plain(value)
    }

    private static func sameBytes(_ value: String, _ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var input = value
        return input.withUTF8 { other in
            guard bytes.count == other.count else { return false }
            if bytes.isEmpty { return true }
            guard let a = bytes.baseAddress, let b = other.baseAddress else { return false }
            return memcmp(a, b, bytes.count) == 0
        }
    }

    func matches(_ value: String, exact: Bool) -> Bool {
        switch self {
        case var .plain(input):
            return exact ? input.withUTF8 { Self.sameBytes(value, $0) } : input == value
        #if canImport(Compression)
        case let .pending(slot):
            return slot.with { $0 }.matches(value, exact: exact)
        case let .packed(data, length):
            guard Self.sizes.contains(length), !data.isEmpty, !exact || value.utf8.count == length else { return false }
            // A full destination may mean truncation. Leave a sentinel byte
            // so output longer than the captured text also fails closed.
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: length + 1) { output in
                guard let bytes = output.baseAddress else { return false }
                let count = data.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Int in
                    guard let base = source.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                    return compression_decode_buffer(bytes, length + 1, base, source.count, nil, COMPRESSION_LZ4_RAW)
                }
                guard count == length else { return false }
                if Self.sameBytes(value, UnsafeBufferPointer(start: bytes, count: count)) { return true }
                // Edit history previously used Swift String equality, which
                // also accepts canonically equivalent Unicode spellings.
                return !exact && String(bytes: output.prefix(count), encoding: .utf8) == value
            }
        #endif
        }
    }
}

private final class RetainedConversation {
    let account: Account
    let peer: PeerId
    private let revision: UInt64?
    private let cancelled = Atomic(value: false)
    func cancel() { _ = cancelled.swap(true) }
    private let active: () -> Bool
    private let confirmOmissions: ((Int, Int, Int) -> Signal<Bool, NoError>)?
    var attachmentProgress: ((Int, Int, Bool) -> Void)?
    private let waitForUndo: (() -> Signal<Bool, NoError>)?
    private var ownsArchive: Bool { active() && !cancelled.with({ $0 }) && revision != nil && account.jerkgramArchiveRevision == revision }
    let worker = Queue(name: "Jerkgram.RetainConversation")
    // Updated only between serialized steps. Report a phase without exposing
    // names, message ids, paths, or any of the conversation contents.
    var phase = "RECOVERY"
    var expected: Int?
    var versions: [MessageId: UInt32] = [:]
    // A read receipt or reaction can bump stableVersion during the undo
    // countdown. Identity and the complete copyable payload must stay fixed.
    private var liveIdentities: [MessageId: UInt32] = [:]
    var receipts: [JerkgramRetainedResource] = []
    private var receiptResources: [MediaResource] = []
    private var freshResources: [MediaResourceId: MediaResource] = [:]
    private var priorOrigins: [MessageId: String] = [:]
    private var origins: [MessageId: String] = [:]
    private var deliveryAuthenticated = false
    private var receiptIds: [MessageId] = []
    private var digests: [MessageId: [String]] = [:]
    private var retainedChecks: [MessageId: (Message) -> Bool] = [:]
    private var previousVersions: [MessageId: UInt32] = [:]
    // A rendered row can retain a graph of replies, peers and page data.
    // The file journal only needs the message key and the original media.
    private var previousMedia: [(id: MessageId, media: Media, digest: String?, local: Bool)] = []
    private var upgrades = Set<MessageId>()
    private var knownCopies: [MessageId: UInt32] = [:]
    private var lastRead: Date?
    private(set) var deliveryPeer: Api.InputPeer?
    private(set) var confirmedRemoteAbsence = false
    let deliveryRetry = Atomic<Double?>(value: nil)

    private func requestFailed(_ error: MTRpcError) {
        _ = deliveryRetry.swap(retainedHistoryRetryAfter(error))
    }

    private func timeoutResult<T>() -> Signal<T?, NoError> {
        return deferred { [self] in
            _ = deliveryRetry.swap(0)
            return .single(nil)
        }
    }
    var dialogRequest: String?
    private var deliveryIndex: Int32?
    private var deliveryIds: [Int32]?
    private var remainingRetries = 2
    private var offsets: [Int32] = []
    private var retained: [MessageId: [MediaResourceId: Int64]] = [:]
    private var checks: [MessageId: (Message) -> Bool] = [:]
    private(set) var excluded = Set<Int32>()
    private var exclusionsConfirmed = false
    private var unavailable = Set<MessageId>()
    private var skippedAttachments = [Int32: UInt64]()
    private var originalTop: Int32?
    private var scannedCount: Int { versions.count + excluded.count }
    var upper: Int32 = 0

    init(account: Account, peer: PeerId, active: @escaping () -> Bool = { true },
         confirmOmissions: ((Int, Int, Int) -> Signal<Bool, NoError>)? = nil,
         waitForUndo: (() -> Signal<Bool, NoError>)? = nil) {
        self.account = account
        self.peer = peer
        self.active = active
        self.confirmOmissions = confirmOmissions
        self.waitForUndo = waitForUndo
        self.revision = account.jerkgramArchiveRevision
    }

    private func permitsLocalRecheck(_ tx: Transaction) -> Bool {
        guard ownsArchive, !account.supplementary,
              peer.namespace == Namespaces.Peer.CloudUser, peer != account.peerId,
              let state = tx.getState() as? AuthorizedAccountState, state.peerId == account.peerId,
              state.isTestingEnvironment == account.testingEnvironment,
              let user = tx.getPeer(peer) as? TelegramUser, user.id == peer, user.botInfo == nil,
              apiInputPeer(user) != nil,
              let data = tx.getPeerCachedData(peerId: peer) as? CachedUserData,
              !data.flags.contains(.copyProtectionEnabled), !data.flags.contains(.myCopyProtectionEnabled) else { return false }
        return true
    }

    func allowed(_ tx: Transaction, reconcilingExclusions: Bool = false) -> Bool {
        guard permitsLocalRecheck(tx) else { return false }
        var pending = false
        var found = false
        tx.operationLogEnumerateEntries(peerId: peer, tag: OperationLogTags.CloudChatRemoveMessages) { entry in
            if let index = deliveryIndex, entry.tagLocalIndex == index,
               let job = entry.contents as? CloudChatClearHistoryOperation,
               job.peerId == peer, job.topMessageId.peerId == peer,
               job.topMessageId.namespace == Namespaces.Message.Cloud, job.topMessageId.id == upper,
               job.retainedIds == deliveryIds, job.retainedDialogRequest == dialogRequest, job.type == .forEveryone,
               job.threadId == nil, job.minTimestamp == nil, job.maxTimestamp == nil,
               (deliveryIds == nil || job.retainedOwner == account.peerId.toInt64()) {
                found = true
                // Postbox enumerates ascending local indices. A later job
                // waits for this one and cannot veto its local cleanup.
                // Sending deleteHistory still requires exclusive admission.
                return !reconcilingExclusions || excluded.isEmpty
            }
            pending = true
            return false
        }
        if pending || (deliveryIndex != nil && !found) { phase = "BUSY"; return false }
        return true
    }

    // Keep only local row identity and revision until the cleanup commits.
    // Only the identity of an explicitly skipped live attachment is also bound to the outbox.
    struct ExclusionVersion: Equatable {
        let stableId: UInt32
        let stableVersion: UInt32

        var packed: UInt64 { UInt64(stableId) << 32 | UInt64(stableVersion) }

        init(_ message: Message) {
            stableId = message.stableId
            stableVersion = message.stableVersion
        }
    }
    private(set) var exclusionVersions = [Int32: ExclusionVersion]()

    struct AcknowledgedExclusions {
        weak var owner: Account?
        let revision: UInt64
        let ids: Set<Int32>
        let versions: [Int32: ExclusionVersion]
        let payloads: [Int32: (Message) -> Bool]
    }

    var acknowledgment: AcknowledgedExclusions? {
        guard !excluded.isEmpty, let revision else { return nil }
        var payloads: [Int32: (Message) -> Bool] = [:]
        for id in skippedAttachments.keys {
            let key = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: id)
            guard let check = checks[key] else { return nil }
            payloads[id] = check
        }
        return AcknowledgedExclusions(owner: account, revision: revision, ids: excluded, versions: exclusionVersions, payloads: payloads)
    }

    private var verifiedIds = Set<MessageId>()

    // Exclusions can be absent locally. Never mistake an ordinary cached
    // message or an earlier saved history row for a disposable attachment.
    private func matchesExclusion(_ row: Message) -> Bool {
        guard row.id.peerId == peer, row.id.namespace == Namespaces.Message.Cloud,
              excluded.contains(row.id.id), !row.attributes.contains(where: { $0 is JerkgramMessageAttribute }) else { return false }
        if let version = skippedAttachments[row.id.id] {
            return version == ExclusionVersion(row).packed && jerkgramConversationContentIssue(row) == nil &&
                !jerkgramConversationAttachments(row).isEmpty
        }
        guard let reason = jerkgramConversationContentIssue(row) else { return false }
        return jerkgramNonCopyableRow(reason)
    }

    private func verifyExclusions(_ ids: Set<Int32>) -> Bool {
        for id in ids {
            let key = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: id)
            guard excluded.contains(id), skippedAttachments[id] == nil, verifiedIds.insert(key).inserted else { return false }
        }
        return true
    }

    private func eligible(_ m: Message) -> Bool {
        guard !cancelled.with({ $0 }) else { return false }
        let issue = m.id.peerId == peer ? jerkgramConversationContentIssue(m) : "PEER"
        if let issue {
            phase += "-" + issue
            return false
        }
        return true
    }

    private static func samePayload(_ lhs: Media, _ rhs: Media) -> Bool {
        guard type(of: lhs) == type(of: rhs), lhs.id == rhs.id else { return false }
        // A missed call can arrive without a duration. The Postbox phone-call
        // decoder reads that field as zero. Keep all other call metadata exact.
        if let a = lhs as? TelegramMediaAction, let b = rhs as? TelegramMediaAction,
           case let .phoneCall(callA, reasonA, durationA, videoA) = a.action,
           case let .phoneCall(callB, reasonB, durationB, videoB) = b.action {
            return callA == callB && reasonA == reasonB && videoA == videoB && (durationA ?? 0) == (durationB ?? 0)
        }
        // Telegram's map equality omits the venue title and postal address.
        if let a = lhs as? TelegramMediaMap, let b = rhs as? TelegramMediaMap,
           a.venue?.title != b.venue?.title || a.address != b.address { return false }
        // A refreshed access reference is not a content change. Check the
        // actual originals separately even if Media equality skips a field.
        return lhs.isEqual(to: rhs) || lhs.isSemanticallyEqual(to: rhs)
    }

    private static func samePage(_ lhs: InstantPage?, _ rhs: InstantPage?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        guard lhs.blocks == rhs.blocks, lhs.isComplete == rhs.isComplete,
              lhs.url == rhs.url, lhs.rtl == rhs.rtl,
              lhs.rawMedia.count == rhs.rawMedia.count else { return false }
        return lhs.rawMedia.allSatisfy { id, item in
            guard let other = rhs.rawMedia[id] else { return false }
            return Self.samePayload(item, other)
        }
    }

    // A profile title or avatar refresh does not change the forward.
    private static func sameForward(_ a: MessageForwardInfo?, _ b: MessageForwardInfo?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.author?.id == b.author?.id && a.source?.id == b.source?.id &&
            a.sourceMessageId == b.sourceMessageId && a.date == b.date &&
            a.authorSignature == b.authorSignature && a.psaType == b.psaType && a.flags == b.flags
    }

    private static func sameQuote(_ lhs: EngineMessageReplyQuote?, _ rhs: EngineMessageReplyQuote?) -> Bool {
        if lhs == rhs { return true }
        guard var lhs, let rhs, let a = lhs.media as? TelegramMediaFile, let b = rhs.media as? TelegramMediaFile,
              a.attributes != b.attributes,
              JerkgramConversationInventory.Binding.storedAttributes(a.attributes) == JerkgramConversationInventory.Binding.storedAttributes(b.attributes) else {
            return false
        }
        // Retry the native quote comparison with just the known file precision
        // difference removed. Text, entities, offset and resource still matter.
        lhs.media = a.withUpdatedAttributes(b.attributes)
        return lhs == rhs
    }

    private static func sameMarkup(_ lhs: ReplyMarkupMessageAttribute, _ rhs: ReplyMarkupMessageAttribute) -> Bool {
        guard lhs == rhs else { return false }
        // Telegram button equality omits the label used when forwarded.
        for (left, right) in zip(lhs.rows, rhs.rows) {
            for (a, b) in zip(left.buttons, right.buttons) where a.titleWhenForwarded != b.titleWhenForwarded {
                return false
            }
        }
        return true
    }

    private func checkFor(_ m: Message, snapshot: RetainedText? = nil) -> ((Message) -> Bool)? {
        // Snapshot both pages by value of their references. The full page
        // property of the attribute itself can change after rendering.
        let preview = m.richText?.instantPage
        let full = m.richText?.fullInstantPage
        let inventory = jerkgramConversationInventory(m)
        guard (full ?? preview)?.isComplete != false, inventory.valid,
              (unavailable.contains(m.id) || inventory.sizes == (retained[m.id] ?? [:])) else { return nil }
        let (originals, bindings) = (inventory.sizes, inventory.bindings)
        let replies = m.attributes.compactMap { $0 as? ReplyMessageAttribute }
        let quotes = m.attributes.compactMap { $0 as? QuotedReplyMessageAttribute }
        let spoilers = m.attributes.filter { $0 is MediaSpoilerMessageAttribute }.count
        let inverted = m.attributes.filter { $0 is InvertMediaMessageAttribute }.count
        let timestamps = m.attributes.compactMap { ($0 as? ForwardVideoTimestampAttribute)?.timestamp }
        let previews = m.attributes.compactMap { $0 as? WebpagePreviewMessageAttribute }
        let markups = m.attributes.compactMap { $0 as? ReplyMarkupMessageAttribute }
        let stories = m.attributes.compactMap { ($0 as? ReplyStoryAttribute)?.storyId }
        let (thread, forward) = (m.threadId, m.forwardInfo)
        let entities = m.textEntitiesAttribute?.entities ?? []
        let author = m.author?.id
        let text = snapshot ?? .plain(m.text)
        let (id, time, group, media) = (m.id, m.timestamp, m.groupingKey, m.media)
        return { row in
            let observed = jerkgramConversationInventory(row)
            guard observed.valid, observed.complete,
                  row.attributes.filter({ $0 is MediaSpoilerMessageAttribute }).count == spoilers,
                  row.attributes.filter({ $0 is InvertMediaMessageAttribute }).count == inverted,
                  row.attributes.compactMap({ ($0 as? ForwardVideoTimestampAttribute)?.timestamp }) == timestamps,
                  row.attributes.compactMap({ $0 as? WebpagePreviewMessageAttribute }) == previews,
                  row.attributes.compactMap({ $0 as? ReplyMarkupMessageAttribute }).elementsEqual(markups, by: Self.sameMarkup),
                  observed.sizes == originals, observed.bindings == bindings else { return false }
            let rowReplies = row.attributes.compactMap { $0 as? ReplyMessageAttribute }
            let rowQuotes = row.attributes.compactMap { $0 as? QuotedReplyMessageAttribute }
            guard rowReplies.elementsEqual(replies, by: { a, b in
                a.messageId == b.messageId && a.threadMessageId == b.threadMessageId &&
                Self.sameQuote(a.quote, b.quote) && a.isQuote == b.isQuote && a.innerSubject == b.innerSubject
            }), rowQuotes.elementsEqual(quotes, by: { a, b in
                a.peerId == b.peerId && a.authorName == b.authorName && Self.sameQuote(a.quote, b.quote) && a.isQuote == b.isQuote
            }), row.attributes.compactMap({ ($0 as? ReplyStoryAttribute)?.storyId }) == stories else { return false }
            guard row.id == id, row.timestamp == time, row.author?.id == author,
                  row.threadId == thread, Self.sameForward(row.forwardInfo, forward),
                  row.groupingKey == group, text.matches(row.text, exact: true), (row.textEntitiesAttribute?.entities ?? []) == entities,
                  row.media.count == media.count,
                  zip(row.media, media).allSatisfy({ Self.samePayload($0.0, $0.1) }),
                  Self.samePage(preview, row.richText?.instantPage),
                  Self.samePage(full, row.richText?.fullInstantPage) else { return false }
            return true
        }
    }

    private func store(_ m: Message, attributes: [MessageAttribute]) -> StoreMessage {
        return StoreMessage(id: m.id, customStableId: nil, globallyUniqueId: m.globallyUniqueId, groupingKey: m.groupingKey,
            threadId: m.threadId, timestamp: m.timestamp, flags: StoreMessageFlags(m.flags), tags: m.tags,
            globalTags: m.globalTags, localTags: m.localTags, forwardInfo: m.forwardInfo.flatMap(StoreMessageForwardInfo.init),
            authorId: m.author?.id, text: m.text, attributes: attributes, media: m.media)
    }

    // Check deletion and edit records on the same queue and transaction
    // as insertion, before any potentially long attachment download.
    private func stage(_ messages: [Message], since: Double) -> Signal<[MessageId: Message]?, NoError> {
        var existing: [MessageId: Message] = [:]
        return account.postbox.retainedHistoryTransaction { [self] tx -> Bool in
            guard allowed(tx) else { return false }
            var missing: [StoreMessage] = []
            for message in messages {
                guard let row = tx.getMessage(message.id) else {
                    missing.append(store(message, attributes: message.attributes))
                    continue
                }
                let markers = row.attributes.compactMap { $0 as? JerkgramMessageAttribute }
                guard markers.count <= 1, eligible(row) else { phase = "VERIFY-RETAINED"; return false }
                if let marker = markers.first, marker.isDeleted {
                    guard marker.localHistoryMediaIntact else { phase = "VERIFY-RETAINED"; return false }
                    existing[row.id] = row
                } else if tx.recentMessageEdit(message.id, since: since) != nil {
                    return false
                }
            }
            return jerkgramStageMissingHistory(missing, transaction: tx, since: since)
        } |> map { wrote -> [MessageId: Message]? in wrote ? existing : nil }
    }

    private func verifyStaged(_ messages: [Message]) -> Signal<Bool, NoError> {
        let snapshots = messages.map { RetainedText($0.text, on: worker, cancelled: cancelled) }
        return account.postbox.transaction { [self] tx -> Bool in
            guard allowed(tx) else { return false }
            for (m, text) in zip(messages, snapshots) {
                guard versions[m.id] == nil else { phase = "SNAPSHOT-DUPLICATE"; return false }
                guard let row = tx.getMessage(m.id) else { phase = "SNAPSHOT-MISSING"; return false }
                guard eligible(row) else { return false }
                guard let check = checkFor(m, snapshot: text) else { phase = "SNAPSHOT-INVENTORY"; return false }
                guard check(row) else { phase = "SNAPSHOT-PAYLOAD"; return false }
                checks[m.id] = check
                versions[m.id] = row.stableVersion
                if !row.attributes.contains(where: { $0 is JerkgramMessageAttribute }) {
                    liveIdentities[m.id] = row.stableId
                }
                upper = max(upper, m.id.id)
            }
            return true
        }
    }

    // Reinsertion can reset stableVersion. A change to shared media can
    // also leave the version unchanged. Recheck the projected payload and
    // its local proof separately from the allowed set of server ids.
    private func rememberRetained(_ row: Message, marker: JerkgramMessageAttribute, checkServer: Bool = false) -> Bool {
        retained[row.id] = jerkgramConversationInventory(row).sizes
        let text = RetainedText(row.text, on: worker, cancelled: cancelled)
        guard let payload = checkFor(row, snapshot: text) else { return false }
        if checkServer { checks[row.id] = payload }
        if let origin = marker.localHistoryOrigin { priorOrigins[row.id] = origin }
        let stableId = row.stableId
        // Copy only the fields used by the proof. Capturing the whole marker
        // keeps all embedded media, edit snapshots and raw strings alive.
        let (local, deletedAt, generation) = (marker.isLocalHistoryCopy, marker.deletedAt, marker.historyGeneration)
        let (entities, dates) = (marker.originalEntities, marker.editHistoryDates)
        let (origin, digests) = (marker.localHistoryOrigin, marker.localHistoryDigests)
        let originalIsCurrent = marker.originalText == row.text
        let original = originalIsCurrent ? nil : marker.originalText.map { RetainedText($0, on: worker, cancelled: cancelled) }
        let edits = marker.editHistoryTexts.map { RetainedText($0, on: worker, cancelled: cancelled) }
        retainedChecks[row.id] = { current in
            let all = current.attributes.compactMap { $0 as? JerkgramMessageAttribute }
            guard current.stableId == stableId, all.count == 1, let now = all.first, now.isDeleted, now.localHistoryMediaIntact,
                  now.isLocalHistoryCopy == local, now.deletedAt == deletedAt, now.historyGeneration == generation,
                  now.originalEntities == entities, now.editHistoryDates == dates,
                  now.localHistoryOrigin == origin, now.localHistoryDigests == digests,
                  now.editHistoryTexts.elementsEqual(edits, by: { $1.matches($0, exact: false) }) else { return false }
            if originalIsCurrent {
                guard now.originalText == current.text else { return false }
            } else if let original {
                guard let value = now.originalText, original.matches(value, exact: false) else { return false }
            } else if now.originalText != nil { return false }
            return payload(current)
        }
        return true
    }

    // Bind the receipt to this owner, environment, exact message and the
    // ordered resource inventory. A Build 218 checksum authenticated the
    // local bytes only, so its first use still needs an origin check.
    private func originJobs() -> [RetainedOrigin]? {
        guard receipts.count == receiptIds.count, receipts.count == receiptResources.count else { return nil }
        var pending: [RetainedOrigin] = []
        var pendingKeys = Set<MediaResourceId>()
        var seen: [MediaResourceId: (digest: String, length: Int64, webURL: Data?)] = [:]
        var bindings: [MessageId: JerkgramConversationOrigin] = [:]
        for i in receipts.indices {
            let id = receiptIds[i]
            let resource = receiptResources[i]
            if unavailable.contains(id) { continue }
            let receipt = receipts[i]
            guard let digest = receipt.digest, let length = receipt.expectedBytes, length > 0 else { return nil }
            if bindings[id] == nil {
                bindings[id] = JerkgramConversationOrigin(owner: account.peerId.toInt64(), testing: account.testingEnvironment, id: id)
            }
            bindings[id]?.add(resource: resource.id.stringRepresentation, length: length, digest: digest)
            // Web URLs can change their contents without changing a key,
            // size or access hash. Recheck them on every server-backed attempt and
            // delivery, and never deduplicate distinct URLs by a cache key.
            let webURL = (resource as? WebFileReferenceMediaResource).map { Data($0.url.utf8) }
            if let other = seen[resource.id] {
                guard other.digest == digest, other.length == length, other.webURL == webURL else { return nil }
            } else {
                seen[resource.id] = (digest, length, webURL)
            }
            // Only server-authorized rows have a checks entry. A verified,
            // local-only copy is independent of later changes to its URL.
            let recheckWeb = webURL != nil && checks[id] != nil
            if (priorOrigins[id] == nil || recheckWeb) && pendingKeys.insert(resource.id).inserted {
                let current = webURL == nil ? (freshResources[resource.id] ?? resource) : resource
                guard current.size == length else { return nil }
                pending.append(RetainedOrigin(resource: current, receipt: receipt, digest: digest, length: length))
            }
        }
        let bindingsByMessage = bindings.mapValues { $0.value }
        guard priorOrigins.allSatisfy({ bindingsByMessage[$0.key] == $0.value }) else { return nil }
        origins = bindingsByMessage
        return pending
    }

    private func verifyOrigins(_ jobs: [RetainedOrigin]) -> Signal<Bool, NoError> {
        guard !jobs.isEmpty else { return .single(true) }
        let consumer = Int64.random(in: Int64.min ... Int64.max)
        // Serialise pages on the existing worker. Never retain one signal
        // subscription per file, or perform byte reads in a transaction.
        return Signal { [self] subscriber in
            let current = MetaDisposable()
            let cancelled = Atomic<Bool>(value: false)
            func finish(_ valid: Bool) {
                guard !cancelled.with({ $0 }) else { return }
                if !valid { self.phase = "ORIGIN" }
                subscriber.putNext(valid)
                subscriber.putCompletion()
            }
            func next(_ index: Int, _ active: RetainedOrigin.Reader?) {
                guard !cancelled.with({ $0 }) else { return }
                guard self.ownsArchive else { finish(false); return }
                guard index < jobs.count else { finish(true); return }
                let item = jobs[index]
                if active == nil { self.attachmentProgress?(index + 1, jobs.count, true) }
                guard let reader = active ?? RetainedOrigin.Reader(item) else { finish(false); return }
                let page = item.page(account: self.account, offset: reader.position, consumer: consumer, failed: self.requestFailed)
                |> then(.single(nil))
                |> take(1)
                |> timeout(45, queue: self.worker, alternate: self.timeoutResult())
                current.set(page.start(next: { [self] parts in
                    self.worker.justDispatch {
                        guard !cancelled.with({ $0 }) else { return }
                        guard self.ownsArchive else { finish(false); return }
                        guard let parts else {
                            // Only unavailable origin data can be omitted. Never
                            // downgrade a mismatch, a flood wait or an outbox job.
                            guard self.deliveryIndex == nil, self.confirmOmissions != nil,
                                  self.deliveryRetry.with({ $0 }) == nil else { finish(false); return }
                            for i in self.receiptResources.indices where self.receiptResources[i].id == item.resource.id {
                                let id = self.receiptIds[i]
                                guard self.liveIdentities[id] != nil else { finish(false); return }
                                self.unavailable.insert(id)
                            }
                            next(index + 1, nil)
                            return
                        }
                        guard reader.accept(parts, for: item) else { finish(false); return }
                        if reader.position == item.length {
                            next(index + 1, nil)
                        } else {
                            next(index, reader)
                        }
                    }
                }))
            }
            next(0, nil)
            return ActionDisposable {
                _ = cancelled.swap(true)
                current.dispose()
            }
        }
    }

    private var requiredRawDeliveryIds = Set<MessageId>()

    // A media failure can only downgrade a newly staged, ordinary live row.
    // Keep its payload check for the reverse scan, never publish its files,
    // and require fresh consent even if there were no TTL omissions.
    private func classifyUnavailable() -> Bool {
        guard !unavailable.isEmpty else { return true }
        guard confirmOmissions != nil, deliveryIndex == nil else { phase = "FETCH"; return false }
        for id in unavailable {
            guard let stable = liveIdentities[id], let version = versions.removeValue(forKey: id),
                  knownCopies[id] == nil, checks[id] != nil, excluded.insert(id.id).inserted else {
                phase = "VERIFY-RETAINED"
                return false
            }
            skippedAttachments[id.id] = UInt64(stable) << 32 | UInt64(version)
        }
        guard !versions.isEmpty else { phase = "FETCH"; return false }
        return true
    }

    private func confirmVerifiedSnapshot(_ ready: Bool) -> Signal<Bool, NoError> {
        return Signal<Bool, NoError>.single(ready)
        |> mapToSignal { [self] ready -> Signal<Bool, NoError> in
            guard ready, ownsArchive else { return .single(false) }
            guard classifyUnavailable() else { return .single(false) }
            guard !excluded.isEmpty else { return .single(true) }
            guard let confirmOmissions else { return .single(false) }
            // A retry must never reuse this consent with another snapshot.
            remainingRetries = 0
            phase = "CANCELLED"
            return (confirmOmissions(versions.count, excluded.count, skippedAttachments.count) |> then(.single(false)) |> take(1))
            |> timeout(120, queue: worker, alternate: .single(false))
            |> deliverOn(worker)
            |> map { [self] accepted in
                exclusionsConfirmed = accepted && ownsArchive
                if exclusionsConfirmed { phase = "VERIFY" }
                return exclusionsConfirmed
            }
        }
        |> mapToSignal { [self] ready -> Signal<Bool, NoError> in
            guard ready, ownsArchive else { return .single(false) }
            guard let waitForUndo else { return .single(true) }
            // The countdown belongs to this snapshot only. Do not publish
            // files, queue a deletion or retry with a new snapshot on undo.
            remainingRetries = 0
            phase = "CANCELLED"
            return (waitForUndo() |> map { Optional($0) } |> then(.single(nil)) |> take(1))
            |> timeout(15, queue: worker, alternate: .single(nil))
            |> deliverOn(worker)
            |> map { [self] expired in
                guard let expired else { phase = "UNDO-TIMEOUT"; return false }
                guard expired, ownsArchive else { return false }
                phase = "VERIFY"
                return true
            }
        }
    }

    private func matchesStagedRow(_ row: Message) -> Bool {
        guard let version = versions[row.id], eligible(row), checks[row.id]?(row) == true else { return false }
        if let stableId = liveIdentities[row.id] {
            return row.stableId == stableId && !row.attributes.contains(where: { $0 is JerkgramMessageAttribute }) &&
                (version == row.stableVersion || codecMatches(row))
        }
        return row.stableVersion == version && (knownCopies[row.id] == nil || retainedChecks[row.id]?(row) == true)
    }

    private func bindSkippedRow(_ row: Message) -> Bool {
        retained[row.id] = jerkgramConversationInventory(row).sizes
        guard let check = checkFor(row) else { return false }
        checks[row.id] = check
        return true
    }

    private func prepareForRecheck() -> Signal<Bool, NoError> {
        phase = "VERIFY"
        guard !versions.isEmpty else { phase = "CONTENT-EMPTY"; return .single(false) }
        return account.postbox.transaction { [self] tx -> Bool in
            guard allowed(tx), expected == scannedCount, upper > 0 else { return false }
            var missing = Set(versions.keys)
            var ok = true
            tx.withAllMessages(peerId: peer, namespace: Namespaces.Message.Cloud) { row in
                if missing.remove(row.id) != nil {
                    guard matchesStagedRow(row) else {
                        if phase == "VERIFY" { phase = "VERIFY-PAYLOAD" }
                        ok = false
                        return false
                    }
                    if row.attributes.contains(where: { ($0 as? JerkgramMessageAttribute)?.isDeleted == true }) {
                        guard knownCopies[row.id] == row.stableVersion, retainedChecks[row.id]?(row) == true else {
                            phase = "VERIFY-RETAINED"
                            ok = false
                            return false
                        }
                    }
                } else if excluded.contains(row.id.id) {
                    ok = matchesExclusion(row)
                    if !ok { phase = "VERIFY-PAYLOAD" }
                    return ok
                } else {
                    // Native deleted-message history (before jgcopy) may be
                    // absent on Telegram. Preserve it too, with full checks.
                    let markers = row.attributes.compactMap { $0 as? JerkgramMessageAttribute }
                    guard markers.count == 1, let marker = markers.first, marker.isDeleted,
                          marker.localHistoryMediaIntact, eligible(row) else {
                        if phase == "VERIFY" { phase = "VERIFY-COUNT" }
                        ok = false
                        return false
                    }
                    guard codecMatches(row), rememberRetained(row, marker: marker) else {
                        phase = "VERIFY-INCOMPLETE"; ok = false; return false
                    }
                    let inventory = jerkgramConversationInventory(row)
                    guard inventory.valid, inventory.complete,
                          marker.isLocalHistoryCopy || marker.localHistoryOrigin == nil,
                          marker.localHistoryOrigin != nil || !jerkgramNeedsRawPermission(row, inventory) else {
                        phase = "VERIFY-INCOMPLETE"; ok = false; return false
                    }
                    let entries = inventory.items
                    let saved = marker.localHistoryDigests
                    // Local-only rows with no proof can be upgraded only
                    // after verifying every attachment against the origin.
                    guard marker.isLocalHistoryCopy ? (entries.count == saved.count || (saved.isEmpty && marker.localHistoryOrigin == nil)) : saved.isEmpty else {
                        phase = "VERIFY-MEDIA"; ok = false; return false
                    }
                    previousVersions[row.id] = row.stableVersion
                    // Native deletions outside the server snapshot are already
                    // independent. Their cache is best-effort, not a new copy.
                    if !marker.isLocalHistoryCopy && !entries.isEmpty { return true }
                    if !marker.isLocalHistoryCopy || (!entries.isEmpty && marker.localHistoryOrigin == nil) { upgrades.insert(row.id) }
                    for (i, media) in entries.enumerated() {
                        previousMedia.append((row.id, media, saved.isEmpty ? nil : saved[i], marker.isLocalHistoryCopy))
                    }
                }
                return true
            }
            if !missing.isEmpty && ok { phase = "VERIFY-MISSING" }
            return ok && missing.isEmpty
        }
        |> deliverOn(worker)
        |> mapToSignal { [self] ready -> Signal<Bool, NoError> in
            guard ready, ownsArchive else { return .single(false) }
            // Recover a missing legacy destination only from a completed
            // original, and only through the same no-replacement journal.
            for (id, media, digest, local) in previousMedia {
                guard let resource = jerkgramConversationResource(media) else { phase = "VERIFY-MEDIA"; return .single(false) }
                receiptResources.append(resource)
                if let receipt = jerkgramPriorConversationMedia(mediaBox: account.postbox.mediaBox, id: id, media: media, digest: digest) {
                    receipts.append(receipt)
                    receiptIds.append(id)
                    continue
                }
                guard !local, digest == nil,
                      let receipt = jerkgramPreserveBeforeRevoke(mediaBox: account.postbox.mediaBox, messageId: id, media: media),
                      receipt.pending != nil else {
                    phase = knownCopies[id] == nil ? "VERIFY-MEDIA" : "VERIFY-RETAINED"
                    return .single(false)
                }
                receipts.append(receipt)
                receiptIds.append(id)
            }
            previousMedia.removeAll()
            // New files must pass verification while still isolated in
            // the journal. Never expose a failed candidate as a saved file.
            var pending: [Int: JerkgramRetainedResource] = [:]
            phase = "VERIFY-MEDIA"
            for index in receipts.indices {
                if unavailable.contains(receiptIds[index]) { continue }
                if receipts[index].pending != nil {
                    pending[index] = receipts[index]
                    guard let candidate = receipts[index].verifiedStage() else { return .single(false) }
                    receipts[index] = candidate
                } else if receipts[index].digest == nil && !receipts[index].verifyPublication() {
                    return .single(false)
                }
                guard let digest = receipts[index].digest else { return .single(false) }
                digests[receiptIds[index], default: []].append(digest)
            }
            phase = "INVENTORY"
            guard let jobs = originJobs() else { return .single(false) }
            phase = "ORIGIN"
            return verifyOrigins(jobs)
            |> mapToSignal { [self] verified in confirmVerifiedSnapshot(verified) }
            |> mapToSignal { [self] verified -> Signal<Bool, NoError> in
                guard verified else { return .single(false) }
                return account.postbox.transaction { [self] tx in allowed(tx) }
                |> deliverOn(worker)
                |> map { [self] valid in
                    guard valid, ownsArchive else { return false }
                    pending = pending.filter { !unavailable.contains(receiptIds[$0.key]) }
                    guard receipts.indices.allSatisfy({ unavailable.contains(receiptIds[$0]) || receipts[$0].isPublished() }) else {
                        phase = "VERIFY-MEDIA"
                        return false
                    }
                    phase = "PUBLISH"
                    guard jerkgramPublishConversationMedia(Array(pending.values)) else { return false }
                    for (index, original) in pending {
                        var published = original
                        guard published.verifyPublication(), published.digest == receipts[index].digest else { return false }
                        receipts[index] = published
                    }
                    if !unavailable.isEmpty {
                        let keep = receipts.indices.filter { !unavailable.contains(receiptIds[$0]) }
                        receipts = keep.map { receipts[$0] }
                        receiptResources = keep.map { receiptResources[$0] }
                        receiptIds = keep.map { receiptIds[$0] }
                    }
                    return true
                }
            }
        }
        |> mapToSignal { [self] verified -> Signal<Bool, NoError> in
            guard verified, ownsArchive else { return .single(false) }
            lastRead = Date()
            // No downloads, copies or byte scans after the last server read.
            // The first pass captured offsets. Revisit oldest pages first,
            // ending with the most recent (and most often edited) messages.
            guard let last = offsets.popLast() else { return .single(false) }
            return scan(last, verifying: true)
        }
    }

    // Authenticate a previously retained row again before reusing it.
    // Re-entry never publishes a replacement over an existing local copy.
    private func nativeHistoryOnly(_ row: Message) -> Bool {
        guard let marker = row.attributes.compactMap({ $0 as? JerkgramMessageAttribute }).first else { return false }
        return jerkgramConversationContentIssue(row) == nil && marker.isDeleted && !marker.isLocalHistoryCopy && marker.localHistoryOrigin == nil &&
            marker.localHistoryDigests.isEmpty && !jerkgramConversationAttachments(row).isEmpty
    }

    private func registerPrior(_ row: Message, checkServer: Bool = false) -> Bool {
        let markers = row.attributes.compactMap { $0 as? JerkgramMessageAttribute }
        let independent = !checkServer && deliveryIndex != nil && deliveryIds != nil && nativeHistoryOnly(row)
        // A native deletion may still be present on a server page. Only
        // a new explicit operation can promote it, after checking the row,
        // its original bytes and the final server snapshot. Never on replay.
        guard markers.count == 1, let marker = markers.first, marker.isDeleted,
              marker.isLocalHistoryCopy || independent || (!checkServer && deliveryIndex == nil &&
                  marker.localHistoryDigests.isEmpty && marker.localHistoryOrigin == nil),
              marker.localHistoryMediaIntact, eligible(row), codecMatches(row),
              rememberRetained(row, marker: marker, checkServer: checkServer) else { return false }
        let inventory = jerkgramConversationInventory(row)
        guard inventory.valid, inventory.complete else { return false }
        if deliveryIndex != nil, marker.localHistoryOrigin == nil, jerkgramNeedsRawPermission(row, inventory) {
            guard checkServer, row.id.id <= upper else { return false }
            requiredRawDeliveryIds.insert(row.id)
        }
        if independent { return true }
        let items = inventory.items
        let saved = marker.localHistoryDigests
        // Only a new, explicit operation can migrate a legacy unsealed
        // attachment. A queued job must still carry the original checksum.
        guard items.count == saved.count || (!checkServer && deliveryIndex == nil && saved.isEmpty && marker.localHistoryOrigin == nil) else { return false }
        for (i, media) in items.enumerated() {
            previousMedia.append((row.id, media, saved.isEmpty ? nil : saved[i], marker.isLocalHistoryCopy))
        }
        return true
    }

    // Reconstruct the protection boundary from committed rows, not from an
    // old callback, after a relaunch, a reconnect or a non-zero RPC offset.
    // The local-only set never authorizes another cloud id.
    func checkDelivery(_ job: CloudChatClearHistoryOperation, index: Int32) -> Signal<Bool, NoError> {
        deliveryIndex = index
        dialogRequest = job.retainedDialogRequest
        upper = job.topMessageId.id
        deliveryIds = job.retainedIds
        guard upper > 0, upper < Int32.max, job.peerId == peer, job.topMessageId.peerId == peer,
              job.topMessageId.namespace == Namespaces.Message.Cloud, job.type == .forEveryone,
              job.threadId == nil, job.minTimestamp == nil, job.maxTimestamp == nil else { return .single(false) }
        if let dialogRequest, UUID(uuidString: dialogRequest) == nil || deliveryIds == nil { return .single(false) }
        var approved = Set<Int32>()
        var required = Set<Int32>()
        if let ids = deliveryIds {
            guard job.retainedOwner == account.peerId.toInt64(),
                  let scope = RetainedRowList.split(ids, through: upper) else { return .single(false) }
            excluded = scope.excluded
            skippedAttachments = scope.attachments
            for n in scope.stored {
                guard n != 0, n != Int32.min, !excluded.contains(abs(n)),
                      required.insert(abs(n)).inserted else { return .single(false) }
                if n > 0 {
                    guard n <= upper else { return .single(false) }
                    approved.insert(n)
                }
            }
            guard !approved.isEmpty, approved.contains(upper) || excluded.contains(upper) else { return .single(false) }
        } else if job.retainedOwner != nil { return .single(false) }
        let allowedIds = approved
        let allIds = required
        return account.postbox.transaction { [self] tx -> [MessageIndex]? in
            guard allowed(tx, reconcilingExclusions: true) else { return nil }
            var keys = tx.retainedHistoryIndices(peerId: peer, namespace: Namespaces.Message.Cloud)
            var missing = allIds
            var count = 0
            var hasTop = excluded.contains(upper)
            var seenExclusions = Set<Int32>()
            // Compact in place. A later cloud message is out of scope, but a
            // signed local-only entry above the upper bound is still required.
            for i in keys.indices {
                let key = keys[i]
                guard key.id.peerId == peer, key.id.namespace == Namespaces.Message.Cloud, key.id.id > 0 else { return nil }
                if key.id.id > upper && !allIds.contains(key.id.id) { continue }
                if excluded.contains(key.id.id) {
                    guard seenExclusions.insert(key.id.id).inserted else { return nil }
                } else if deliveryIds != nil && missing.remove(key.id.id) == nil {
                    return nil
                }
                if key.id == job.topMessageId { hasTop = true }
                keys[count] = key
                count += 1
            }
            guard missing.isEmpty, hasTop, Set(skippedAttachments.keys).isSubset(of: seenExclusions) else { return nil }
            keys.removeLast(keys.count - count)
            return keys
        }
        |> deliverOn(worker)
        |> mapToSignal { [self] keys -> Signal<Bool, NoError> in
            guard let keys else { return .single(false) }
            return retainedHistorySteps(on: worker, starting: 0) { [self] start in
                let end = start + min(128, keys.count - start)
                return readPriorBatch(keys[start ..< end], approved: allowedIds, last: end == keys.count)
            }
        }
        |> mapToSignal { [self] ok -> Signal<Bool, NoError> in
            guard ok else { return .single(false) }
            // Compare the entire signed operation again once, never once
            // per batch. Only the constant-size permissions are read there.
            return account.postbox.transaction { [self] tx in allowed(tx, reconcilingExclusions: true) }
            |> deliverOn(worker)
            |> mapToSignal { [self] current -> Signal<Bool, NoError> in
                guard current else { return .single(false) }
                lastRead = Date()
                return retainedHistorySteps(on: worker, starting: Int32(0)) { [self] in deliveryPage($0) }
            }
        }
    }

    private func readPriorBatch(_ keys: ArraySlice<MessageIndex>, approved: Set<Int32>,
                                last: Bool) -> Signal<RetainedStep<Int>, NoError> {
        return account.postbox.transaction { [self] tx -> [Message]? in
            guard permitsLocalRecheck(tx) else { return nil }
            var rows = [Message]()
            rows.reserveCapacity(keys.count)
            for key in keys {
                guard let row = tx.getMessage(key.id), row.index == key else { return nil }
                if excluded.contains(key.id.id) {
                    guard matchesExclusion(row), exclusionVersions[key.id.id] == nil else { return nil }
                    if skippedAttachments[key.id.id] != nil && !bindSkippedRow(row) { return nil }
                    exclusionVersions[key.id.id] = ExclusionVersion(row)
                    continue
                }
                guard jerkgramIsLocalHistoryCopy(row) ||
                    (deliveryIds != nil && !approved.contains(row.id.id) && nativeHistoryOnly(row)) else { return nil }
                rows.append(row)
            }
            return rows
        }
        |> deliverOn(worker)
        |> map { [self] rows -> RetainedStep<Int> in
            guard let rows, ownsArchive else { return .finish(false) }
            for row in rows {
                let checkServer = deliveryIds == nil || approved.contains(row.id.id)
                guard versions[row.id] == nil, registerPrior(row, checkServer: checkServer) else { return .finish(false) }
                versions[row.id] = row.stableVersion
            }
            for (id, media, digest, local) in previousMedia {
                guard local, ownsArchive, account.jerkgramArchiveAccessAllowed,
                      let resource = jerkgramConversationResource(media),
                      let receipt = jerkgramPriorConversationMedia(mediaBox: account.postbox.mediaBox,
                          id: id, media: media, digest: digest) else { return .finish(false) }
                receipts.append(receipt)
                receiptIds.append(id)
                receiptResources.append(resource)
            }
            previousMedia.removeAll()
            return last ? .finish(true) : .advance(keys.endIndex)
        }
    }

    private func deliveryPage(_ offset: Int32) -> Signal<RetainedStep<Int32>, NoError> {
        return jgConversationPage(account: account, peerId: peer, offset: offset, until: 0,
            allowOmissions: !excluded.isEmpty, checkingThrough: upper, requestFailed: requestFailed, invalidContent: { [self] issue in
            phase = "DELIVERY-" + issue
        }, validatePage: { [self] count, total in
            if offset == 0 { expected = total }
            guard let expected, total == nil || total == expected,
                  count + verifiedIds.count <= expected else { return false }
            return count > 0 || (offset == 0 && expected == 0 && !excluded.isEmpty)
        })
        |> timeout(45, queue: worker, alternate: timeoutResult())
        |> deliverOn(worker)
        |> mapToSignal { [self] result -> Signal<RetainedStep<Int32>, NoError> in
            guard let (messages, next, omitted) = result, ownsArchive, verifyExclusions(omitted) else { return .single(.finish(false)) }
            if messages.isEmpty && omitted.isEmpty {
                guard next == 0, offset == 0, expected == 0, verifiedIds.isEmpty else { return .single(.finish(false)) }
            } else if next <= 0 { return .single(.finish(false)) }
            guard freshRead() else {
                _ = deliveryRetry.swap(0)
                return .single(.finish(false))
            }
            lastRead = Date()
            for row in messages {
                guard row.id.peerId == peer, verifiedIds.insert(row.id).inserted else { return .single(.finish(false)) }
                // Messages received later are never part of the approved range.
                if row.id.id > upper { continue }
                if skippedAttachments[row.id.id] != nil {
                    guard eligible(row), checks[row.id]?(row) == true else { return .single(.finish(false)) }
                    continue
                }
                guard !excluded.contains(row.id.id), eligible(row) else { return .single(.finish(false)) }
                if !deliveryAuthenticated, priorOrigins[row.id] == nil {
                    for media in jerkgramConversationAttachments(row) {
                        guard let resource = jerkgramConversationResource(media) else { return .single(.finish(false)) }
                        freshResources[resource.id] = resource
                    }
                }
                guard checks[row.id]?(row) == true else { return .single(.finish(false)) }
            }
            if verifiedIds.count != expected { return .single(.advance(next)) }
            // A lost reply or a relaunch can leave the outbox behind after
            // the server finished. An empty history (or only later arrivals)
            // is never authority to clear the server or remove local rows.
            guard verifiedIds.contains(where: { $0.id <= upper }) else {
                return confirmMissingScope()
            }
            // An unsealed attachment with lost timer metadata must have
            // passed raw validation in this pass, including after DC proof.
            guard requiredRawDeliveryIds.isSubset(of: verifiedIds) else { return .single(.finish(false)) }
            if !deliveryAuthenticated {
                // Check old queued jobs against fresh file references,
                // then read history once more after any network proof.
                guard let jobs = originJobs() else { return .single(.finish(false)) }
                deliveryAuthenticated = true
                if !jobs.isEmpty {
                    return verifyOrigins(jobs) |> mapToSignal { [self] ok -> Signal<RetainedStep<Int32>, NoError> in
                        guard ok else { return .single(.finish(false)) }
                        verifiedIds.removeAll()
                        lastRead = Date()
                        return .single(.advance(0))
                    }
                }
            }
            return validateDelivery(absence: false)
        }
    }

    // User chats share the account's non-channel message id space. Demand
    // one explicit tombstone for each exact cloud id, even if getHistory
    // returned nothing. Neither omitted answers nor a partial slice count.
    // Local-only rows never grant permission to query another cloud id.
    private func confirmMissingScope() -> Signal<RetainedStep<Int32>, NoError> {
        guard !excluded.isEmpty, let ticket = deliveryIds,
              let scope = RetainedRowList.split(ticket, through: upper),
              scope.excluded == excluded else { return .single(.finish(false)) }
        var ids = scope.stored.filter { $0 > 0 }
        guard !ids.isEmpty else { return .single(.finish(false)) }
        ids.append(contentsOf: excluded)
        return retainedHistorySteps(on: worker, starting: 0) { [self] start in
            guard ownsArchive, account.jerkgramArchiveAccessAllowed else { return .single(.finish(false)) }
            let end = start + min(100, ids.count - start)
            let batch = ids[start ..< end]
            let query = batch.map { Api.InputMessage.inputMessageID(.init(id: $0)) }
            return account.network.request(Api.functions.messages.getMessages(id: query),
                automaticFloodWait: false, failOnServerErrors: true)
            |> map { Optional($0) }
            |> `catch` { [self] error -> Signal<Api.messages.Messages?, NoError> in
                requestFailed(error)
                return .single(nil)
            }
            |> timeout(45, queue: worker, alternate: timeoutResult())
            |> deliverOn(worker)
            |> map { [self] response -> RetainedStep<Int> in
                guard ownsArchive, let response, case let .messages(data) = response,
                      data.messages.count == batch.count else { return .finish(false) }
                var missing = Set(batch)
                for message in data.messages {
                    guard case let .messageEmpty(empty) = message,
                          empty.flags == (message.peerId == nil ? 0 : 1),
                          message.peerId == nil || message.peerId == peer,
                          missing.remove(empty.id) != nil else { return .finish(false) }
                }
                guard missing.isEmpty else { return .finish(false) }
                guard freshRead() else { _ = deliveryRetry.swap(0); return .finish(false) }
                lastRead = Date()
                return end == ids.count ? .finish(true) : .advance(end)
            }
        }
        |> mapToSignal { [self] confirmed -> Signal<RetainedStep<Int32>, NoError> in
            guard confirmed else { return .single(.finish(false)) }
            return validateDelivery(absence: true)
        }
    }

    private func validateDelivery(absence: Bool) -> Signal<RetainedStep<Int32>, NoError> {
        return account.postbox.transaction { [self] tx -> Bool in
            guard allowed(tx, reconcilingExclusions: absence) else { return false }
            var missing = versions
            var skipped = Set(skippedAttachments.keys)
            var ok = true
            tx.withAllMessages(peerId: peer, namespace: Namespaces.Message.Cloud) { row in
                guard let version = missing.removeValue(forKey: row.id) else {
                    ok = row.id.id > upper || (matchesExclusion(row) && exclusionVersions[row.id.id] == ExclusionVersion(row))
                    if skipped.remove(row.id.id) != nil { ok = ok && checks[row.id]?(row) == true }
                    return ok
                }
                ok = version == row.stableVersion && eligible(row) && retainedChecks[row.id]?(row) == true
                return ok
            }
            guard ok, missing.isEmpty, skipped.isEmpty, let user = tx.getPeer(peer), let input = apiInputPeer(user) else { return false }
            confirmedRemoteAbsence = absence
            deliveryPeer = absence ? nil : input
            return true
        } |> map { .finish($0) }
    }

    // Postbox publishes a transaction result separately from executing
    // its body. The process may have slept between those two points.
    func readyToDispatch() -> Bool {
        guard ownsArchive, receipts.allSatisfy({ $0.isPublished() }) else { return false }
        guard freshRead() else { _ = deliveryRetry.swap(0); return false }
        return true
    }

    // deleteHistory returns pts, not a local delete for each individual
    // message. Keep the original transient rows until the final server ack.
    // Never call automatic capture, create history versions or touch a row
    // that became ordinary or acquired an independent local history.
    func finishExclusions(_ ack: AcknowledgedExclusions, job: CloudChatClearHistoryOperation, index: Int32) -> Signal<RetainedDeliveryStep, NoError> {
        let ids = ack.ids
        guard ack.owner === account, ack.revision == revision,
              !ids.isEmpty, let ticket = job.retainedIds,
              let scope = RetainedRowList.split(ticket, through: job.topMessageId.id), scope.excluded == ids else { return .single(.finish) }
        deliveryIndex = index
        dialogRequest = job.retainedDialogRequest
        upper = job.topMessageId.id
        deliveryIds = ticket
        excluded = ids
        skippedAttachments = scope.attachments
        // nil means BEGIN failed before Postbox entered the body. Only
        // an explicit validation refusal is terminal on a failed write.
        var accepted: Bool?
        return account.postbox.retainedHistoryTransaction { [self] tx in
            accepted = false
            guard allowed(tx, reconcilingExclusions: true) else { return false }
            var remove: [MessageId] = []
            for id in ids {
                let key = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: id)
                guard let row = tx.getMessage(key) else {
                    guard tx.confirmedMissingHistoryIndex(key) else { return false }
                    continue
                }
                guard row.id == key, ack.versions[id] == ExclusionVersion(row), matchesExclusion(row) else { return false }
                if skippedAttachments[id] != nil && ack.payloads[id]?(row) != true { return false }
                remove.append(key)
            }
            guard ownsArchive else { return false }
            accepted = true
            if !remove.isEmpty { tx.deleteMessages(remove, forEachMedia: nil) }
            tx.removeHole(peerId: peer, threadId: nil, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 1 ... upper)
            return true
        }
        |> map { committed in !committed && accepted != false ? .transient(0) : .finish }
    }

    private func enqueueVerifiedHistory() -> Signal<Bool, NoError> {
        phase = "TRANSACTION"
        return account.postbox.retainedHistoryTransaction { [self] tx -> Bool in
            guard allowed(tx), expected == scannedCount, verifiedIds.count == scannedCount, !versions.isEmpty,
                  excluded.isEmpty || exclusionsConfirmed, upper > 0, originalTop == upper else { return false }
            var index = JerkgramHistoryIndexBatch()
            var missing = Set(versions.keys)
            var previous = previousVersions
            var skipped = Set(skippedAttachments.keys)
            var matched = true
            tx.withAllMessages(peerId: peer, namespace: Namespaces.Message.Cloud) { row in
                if let version = previous.removeValue(forKey: row.id) {
                    matched = row.stableVersion == version && eligible(row) && retainedChecks[row.id]?(row) == true
                } else if missing.remove(row.id) != nil {
                    matched = matchesStagedRow(row)
                } else {
                    matched = matchesExclusion(row)
                    if skipped.remove(row.id.id) != nil { matched = matched && checks[row.id]?(row) == true }
                    if !matched { phase = excluded.contains(row.id.id) ? "TRANSACTION-OMISSIONS" : "TRANSACTION-EXTRA" }
                }
                if matched && (versions[row.id] != nil || upgrades.contains(row.id)) {
                    matched = index.admit(row, settings: account.jerkgramOptions, transaction: tx,
                                          verifiedLiveId: versions[row.id] == nil ? nil : liveIdentities[row.id])
                    if !matched { phase = "TRANSACTION-" + index.refusal }
                }
                return matched
            }
            guard matched, missing.isEmpty, previous.isEmpty, skipped.isEmpty else {
                if phase == "TRANSACTION" { phase = matched ? "TRANSACTION-MISSING" : "TRANSACTION-PAYLOAD" }
                return false
            }
            guard receipts.allSatisfy({ $0.isPublished() }) else { phase = "TRANSACTION-MEDIA"; return false }
            let stored = versions.keys.map { $0.id } + previousVersions.keys.map { -$0.id }
            guard let ids = RetainedRowList.encode(stored, omitting: excluded, attachments: skippedAttachments) else { phase = "TRANSACTION-COUNT"; return false }
            guard allowed(tx), freshRead() else { return false }
            // One durable decision. No file I/O, async continuations or
            // rejection paths between the first write and the operation log.
            index.apply(in: tx)
            let now = Date().timeIntervalSince1970
            for id in Array(versions.keys) + Array(upgrades) {
                tx.updateMessage(id, update: { [self] m in
                    var attrs = m.attributes.filter { !($0 is JerkgramMessageAttribute) }
                    let prior = m.attributes.compactMap { $0 as? JerkgramMessageAttribute }.first ??
                        JerkgramMessageAttribute(originalText: m.text, editHistoryTexts: [], editHistoryDates: [],
                            isDeleted: false, deletedAt: 0, originalEntities: m.textEntitiesAttribute?.entities ?? [], originalObservedAtMs: Int64(now * 1000))
                    attrs.append(prior.withUpdatedDeleted(isDeleted: true, deletedAt: prior.isDeleted ? prior.deletedAt : Int32(clamping: Int(now)),
                        observedAtMs: Int64(now * 1000), localCopy: true,
                        localHistoryMedia: m.media.isEmpty ? nil : m.media, localHistoryDigests: self.digests[id] ?? [],
                        localHistoryOrigin: self.origins[id]))
                    return .update(self.store(m, attributes: attrs))
                })
            }
            if excluded.isEmpty {
                tx.removeHole(peerId: peer, threadId: nil, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 1 ... upper)
            }
            cloudChatAddClearHistoryOperation(transaction: tx, peerId: peer, threadId: nil,
                explicitTopMessageId: MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: upper),
                minTimestamp: nil, maxTimestamp: nil, type: .forEveryone, retainedIds: ids, retainedOwner: account.peerId.toInt64(),
                retainedDialogRequest: dialogRequest)
            let options = account.jerkgramOptions
            tx.afterCommit { options.historyWritten.set(true) }
            // A large local batch can outlive a foreground/account change.
            // A rejected retainedHistoryTransaction rolls the log, markers
            // and index back together and suppresses afterCommit callbacks.
            return ownsArchive
        }
    }

    private func freshRead() -> Bool {
        guard let lastRead, (0 ... 45).contains(Date().timeIntervalSince(lastRead)) else {
            phase = "RECHECK-STALE"
            return false
        }
        return true
    }

    private func codecMatches(_ m: Message) -> Bool {
        guard (m.richText?.fullInstantPage ?? m.richText?.instantPage)?.isComplete != false else { return false }
        if m.media.isEmpty { return true }
        guard let decoded = JerkgramMessageAttribute.decodedLocalHistoryMedia(m.media),
              zip(decoded, m.media).allSatisfy({ Self.samePayload($0.0, $0.1) }) else { return false }
        let originals = JerkgramConversationInventory(m.media)
        let restored = JerkgramConversationInventory(decoded)
        return restored.valid && restored.complete && restored.sizes == originals.sizes && restored.bindings == originals.bindings
    }

    // A locally stable row can still be older than Telegram. Read the
    // history a second time after the downloads and require a bijection
    // with the snapshots. This is a read barrier, not a server-side lock.
    private func scan(_ offset: Int32, verifying: Bool) -> Signal<Bool, NoError> {
        return retainedHistorySteps(on: worker, starting: offset) { [self] in page($0, verifying: verifying) }
    }

    private func page(_ offset: Int32, verifying: Bool) -> Signal<RetainedStep<Int32>, NoError> {
        phase = verifying ? "RECHECK-PAGE" : "PAGE"
        let seen = verifying ? verifiedIds.count : scannedCount
        let since = FetchedAnswerAge.now()
        guard ownsArchive else { return .single(.finish(false)) }
        return jgConversationPage(account: account, peerId: peer, offset: offset, until: 0,
            allowOmissions: confirmOmissions != nil, invalidContent: { [self] issue in
            phase = (verifying ? "RECHECK-" : "CONTENT-") + issue
        }, validatePage: { [self] count, total in
            if !verifying && offset == 0 { expected = total }
            guard let expected, expected > 0, total == nil || total == expected,
                  count > 0, seen + count <= expected else {
                phase = verifying ? "RECHECK-COUNT" : "COUNT"
                return false
            }
            return true
        })
        |> timeout(45, queue: worker, alternate: .single(nil))
        |> deliverOn(worker)
        |> mapToSignal { [self] result -> Signal<RetainedStep<Int32>, NoError> in
            if verifying && !freshRead() { return .single(.finish(false)) }
            guard ownsArchive, let (messages, next, omitted) = result,
                  next > 0, !messages.isEmpty || !omitted.isEmpty else { return .single(.finish(false)) }
            phase = verifying ? "RECHECK" : "CONTENT"
            guard messages.allSatisfy(eligible) else { return .single(.finish(false)) }

            if verifying {
                lastRead = Date()
                guard verifyExclusions(omitted) else { phase = "RECHECK-OMISSIONS"; return .single(.finish(false)) }
                for message in messages {
                    guard (!excluded.contains(message.id.id) || skippedAttachments[message.id.id] != nil), verifiedIds.insert(message.id).inserted, checks[message.id]?(message) == true else {
                        phase = "RECHECK-PAYLOAD"
                        return .single(.finish(false))
                    }
                }
                if let offset = offsets.popLast() { return .single(.advance(offset)) }
                guard verifiedIds.count == expected else { phase = "RECHECK-COUNT"; return .single(.finish(false)) }
                return enqueueVerifiedHistory() |> map { .finish($0) }
            }

            if offset == 0 {
                let top = max(messages.lazy.map { $0.id.id }.max() ?? 0, omitted.max() ?? 0)
                // A retried scan cannot silently grow the user's original range.
                guard originalTop == nil || originalTop == top else { phase = "SCOPE-COUNT"; return .single(.finish(false)) }
                originalTop = top
                upper = top
            }
            guard excluded.isDisjoint(with: omitted) else { phase = "SNAPSHOT-DUPLICATE"; return .single(.finish(false)) }
            excluded.formUnion(omitted)
            offsets.append(offset)
            if messages.isEmpty {
                if expected == scannedCount { return prepareForRecheck() |> map { .finish($0) } }
                return .single(.advance(next))
            }
            guard messages.allSatisfy(codecMatches) else { phase = "SNAPSHOT-INCOMPLETE"; return .single(.finish(false)) }
            // Never install provisional files over an already retained ID,
            // even if an old server page still names it.
            phase = "STAGE"
            return stage(messages, since: since)
            |> deliverOn(worker)
            |> mapToSignal { [self] existing -> Signal<Bool, NoError> in
                guard let existing else { return .single(false) }
                var transfers: [(Message, Media)] = []
                for message in messages {
                    if let prior = existing[message.id] {
                        retained[message.id] = jerkgramConversationInventory(prior).sizes
                        guard checkFor(message)?(prior) == true, registerPrior(prior) else {
                            phase = "VERIFY-RETAINED"
                            return .single(false)
                        }
                        if priorOrigins[prior.id] == nil {
                            for media in jerkgramConversationAttachments(message) {
                                guard let resource = jerkgramConversationResource(media) else { return .single(false) }
                                freshResources[resource.id] = resource
                            }
                        }
                        knownCopies[prior.id] = prior.stableVersion
                    } else {
                        transfers.append(contentsOf: jerkgramConversationAttachments(message).map { (message, $0) })
                    }
                }
                guard !transfers.isEmpty else { return .single(true) }
                phase = "FETCH"
                return retainedHistorySteps(on: worker, starting: 0) { [self] in retain(transfers, at: $0) }
            }
            |> mapToSignal { [self] ok -> Signal<RetainedStep<Int32>, NoError> in
                guard ok else { return .single(.finish(false)) }
                phase = "SNAPSHOT"
                return verifyStaged(messages) |> deliverOn(worker) |> mapToSignal { [self] saved -> Signal<RetainedStep<Int32>, NoError> in
                    guard saved else { return .single(.finish(false)) }
                    if expected == scannedCount { return prepareForRecheck() |> map { .finish($0) } }
                    return .single(.advance(next))
                }
            }
        }
    }

    func attempt() -> Signal<Bool, NoError> {
        return scan(0, verifying: false)
        |> deliverOn(worker)
        |> mapToSignal { [self] queued -> Signal<Bool, NoError> in
            // Retry only before a durable decision, under the same owner lease.
            // Never replace a mismatching stored row with an unconfirmed read.
            guard !queued, originalTop != nil, remainingRetries > 0, ownsArchive,
                  ["COUNT", "SNAPSHOT-PAYLOAD", "SNAPSHOT-MISSING", "VERIFY-PAYLOAD",
                   "VERIFY-COUNT", "VERIFY-MISSING", "RECHECK-COUNT", "RECHECK-PAYLOAD",
                   "TRANSACTION-PAYLOAD", "RECHECK-STALE"].contains(phase) else { return .single(queued) }
            remainingRetries -= 1
            phase = "RECOVERY"
            return jerkgramSettleConversationMedia(account: account)
            |> delay(remainingRetries == 1 ? 0.3 : 0.8, queue: worker)
            |> mapToSignal { [self] settled -> Signal<Bool, NoError> in
                guard settled, ownsArchive else { return .single(false) }
                expected = nil
                upper = 0
                excluded.removeAll()
                unavailable.removeAll()
                skippedAttachments.removeAll()
                exclusionsConfirmed = false
                offsets.removeAll()
                versions.removeAll()
                liveIdentities.removeAll()
                receipts.removeAll()
                receiptIds.removeAll()
                receiptResources.removeAll()
                freshResources.removeAll()
                priorOrigins.removeAll()
                origins.removeAll()
                digests.removeAll()
                upgrades.removeAll()
                knownCopies.removeAll()
                lastRead = nil
                previousVersions.removeAll()
                retainedChecks.removeAll()
                previousMedia.removeAll()
                verifiedIds.removeAll()
                retained.removeAll()
                checks.removeAll()
                phase = "ACCESS"
                return account.postbox.transaction { [self] tx in allowed(tx) }
                |> deliverOn(worker)
                |> mapToSignal { [self] ready -> Signal<Bool, NoError> in
                    return ready ? attempt() : .single(false)
                }
            }
        }
    }

    private func retain(_ items: [(Message, Media)], at i: Int) -> Signal<RetainedStep<Int>, NoError> {
        guard ownsArchive else { return .single(.finish(false)) }
        guard i < items.count else { return .single(.finish(true)) }
        let (m, media) = items[i]
        attachmentProgress?(i + 1, items.count, false)
        if unavailable.contains(m.id) { return .single(.advance(i + 1)) }
        let box = account.postbox.mediaBox
        guard let resource = jerkgramConversationResource(media) else { return .single(.finish(false)) }
        guard let size = resource.size, size > 0 else {
            unavailable.insert(m.id)
            return .single(.advance(i + 1))
        }
        let content: MediaResourceUserContentType
        if let file = media as? TelegramMediaFile {
            content = MediaResourceUserContentType(file: file)
        } else {
            content = .image
        }
        // A live row can already have an independent retained file, e.g.
        // after migration. A candidate is never proof: verifyOrigins must
        // match every byte to the DC before authorization.
        if let prior = jerkgramPriorConversationMedia(mediaBox: box, id: m.id, media: media, digest: nil) {
            retained[m.id, default: [:]][resource.id] = resource.size ?? 0
            receipts.append(prior)
            receiptIds.append(m.id)
            receiptResources.append(resource)
            return .single(.advance(i + 1))
        }
        let transfer: Signal<Bool, NoError>
        if box.completedResourcePath(resource) != nil {
            transfer = .single(true)
        } else {
            let ref = AnyMediaReference.message(message: MessageReference(m), media: media)
            transfer = fetchedMediaResource(mediaBox: box, userLocation: .other, userContentType: content, reference: ref.resourceReference(resource))
                |> filter { _ in false } |> map { _ in true }
                |> then(.single(true))
                |> `catch` { _ -> Signal<Bool, NoError> in .single(false) }
                |> timeout(180, queue: worker, alternate: .single(false))
        }
        return transfer |> deliverOn(worker) |> mapToSignal { [self] ready -> Signal<RetainedStep<Int>, NoError> in
            guard ownsArchive else { return .single(.finish(false)) }
            guard ready, let receipt = jerkgramPreserveBeforeRevoke(mediaBox: box, messageId: m.id, media: media) else {
                // A failed download is not proof of a copy. Keep scanning so the
                // user can review one precise count before deciding to proceed.
                unavailable.insert(m.id)
                return .single(.advance(i + 1))
            }
            retained[m.id, default: [:]][resource.id] = resource.size ?? 0
            receipts.append(receipt)
            receiptIds.append(m.id)
            receiptResources.append(resource)
            return .single(.advance(i + 1))
        }
    }
}

// A retained-history job may survive the app and the network that prepared it.
// A reconnect cancels the previous subscription. Restart always begins with
// a new lease, journal recovery, byte checks and a fresh server scan.
private enum RetainedDeliveryStep {
    case finish, busy, more, transient(Double)
}

// Network failure and proof failure have different consequences. A durable
// ticket survives a timeout or server overload, never a conflicting payload.
private func retainedHistoryRetryAfter(_ error: MTRpcError) -> Double? {
    let text = error.errorDescription ?? ""
    if error.errorCode == 420 || text.hasPrefix("FLOOD_") {
        if let suffix = text.split(separator: "_").last, let seconds = Int32(suffix), seconds > 0 {
            return Double(seconds)
        }
        return 60
    }
    return historyFillRequestErrorIsDefinite(error) ? nil : 0
}

private struct RetainedDeliveryBackoff {
    private var next = 2.0
    private var notBefore = 0.0

    mutating func reschedule(_ result: RetainedDeliveryStep, now: Double) -> Bool {
        let delay: Double
        switch result {
        case .finish: return false
        case .more:
            next = 2
            delay = 0.1
        case .busy:
            delay = min(next, 10)
            next = min(next * 2, 300)
        case let .transient(seconds):
            delay = max(next, seconds)
            next = min(next * 2, 300)
        }
        notBefore = now + delay
        return true
    }

    func remaining(at now: Double) -> Double {
        return max(0, notBefore - now)
    }
}

// One cold proof per attempt. Reconnecting cancels in-flight work, not the
// server's wait interval. The operation log owns the job across restarts.
private func retainedDeliveryLoop(online: Signal<Bool, NoError>, queue: Queue,
                                  step: @escaping () -> Signal<RetainedDeliveryStep, NoError>) -> Signal<Void, NoError> {
    return deferred {
        var backoff = RetainedDeliveryBackoff()
        return online
        |> distinctUntilChanged
        |> deliverOn(queue)
        |> mapToSignal { connected -> Signal<Void, NoError> in
            guard connected else { return .never() }
            return deferred { () -> Signal<RetainedDeliveryStep, NoError> in
                let wait = backoff.remaining(at: ProcessInfo.processInfo.systemUptime)
                return wait > 0 ? (deferred { step() } |> delay(wait, queue: queue)) : step()
            }
            |> deliverOn(queue)
            |> mapToSignalPromotingError { result -> Signal<Void, Bool> in
                guard backoff.reschedule(result, now: ProcessInfo.processInfo.systemUptime) else { return .fail(true) }
                // The commit can wake the outbox before preparation releases
                // the lease. A synchronous busy result would reenter restart
                // before it stores this subscription and cancel the retry.
                return Signal { subscriber in
                    queue.justDispatch { subscriber.putCompletion() }
                    return EmptyDisposable
                }
            }
            |> restart
            |> `catch` { _ -> Signal<Void, NoError> in .single(()) }
        }
        |> take(1)
    }
}

func jerkgramDeliverRetainedHistory(_ job: CloudChatClearHistoryOperation, index: Int32,
                                     network: Network, account: @escaping () -> Account?) -> Signal<Void, NoError> {
    let queue = Queue(name: "Jerkgram.RetainedDelivery")
    // Local retries can outlive a session. An acknowledgment must never be
    // applied to a replacement account or a new archive ownership revision.
    let acknowledged = Atomic<RetainedConversation.AcknowledgedExclusions?>(value: nil)
    func step() -> Signal<RetainedDeliveryStep, NoError> {
        // The classic worker also runs in Siri and Share. Completion there
        // removes the durable entry, even if the request was never sent.
        // Leave it for the main app. Disposal is owned by the account loop.
        guard let owner = account(), !owner.supplementary else { return .never() }
        func report(_ phase: String) {
            guard let request = job.retainedDialogRequest else { return }
            RetainedDeliveryFeedback.report(request, phase: phase)
        }
        guard owner.jerkgramArchiveAccessAllowed else { report("ACCESS"); return .single(.finish) }
        let id = owner.peerId.toInt64()
        guard let lease = JerkgramLocalStorageOperations.begin(accountPeerId: id) else { return .single(.busy) }
        let action = RetainedConversation(account: owner, peer: job.peerId, active: { [weak owner] in
            guard let owner else { return false }
            return owner === account()
        })
        func acknowledge() {
            if let ack = action.acknowledgment { _ = acknowledged.swap(ack) }
        }
        // A retry after acknowledgment is local-only. It neither settles
        // another media journal nor starts a new cloud proof.
        let preparation: Signal<Bool, NoError> = acknowledged.with({ $0 == nil })
            ? jerkgramSettleConversationMedia(account: owner) : .single(false)
        return preparation
        |> mapToSignal { ready -> Signal<Bool, NoError> in
            if acknowledged.with({ $0 != nil }) { return .single(false) }
            guard ready else {
                _ = action.deliveryRetry.swap(0)
                return .single(false)
            }
            return action.checkDelivery(job, index: index)
        }
        |> mapToSignal { valid -> Signal<RetainedDeliveryStep, NoError> in
            return deferred { () -> Signal<RetainedDeliveryStep, NoError> in
                guard owner === account(), owner.jerkgramArchiveAccessAllowed else { report("ACCESS"); return .single(.finish) }
                if acknowledged.with({ $0 != nil }) { return .single(.finish) }
                guard valid, action.readyToDispatch() else {
                    if let retry = action.deliveryRetry.with({ $0 }) { return .single(.transient(retry)) }
                    report("DELIVERY-CHECK")
                    return .single(.finish)
                }
                if action.confirmedRemoteAbsence {
                    report("ABSENT")
                    acknowledge()
                    return .single(.finish)
                }
                guard let input = action.deliveryPeer else { report("DELIVERY-CHECK"); return .single(.finish) }
                // Match removeChat for a newly confirmed dialog removal. Jobs from older
                // versions retain just_clear. Neither path can include later messages.
                let flags: Int32 = job.retainedDialogRequest == nil ? 3 : 2
                return network.request(Api.functions.messages.deleteHistory(flags: flags, peer: input,
                    maxId: job.topMessageId.id, minDate: nil, maxDate: nil), automaticFloodWait: false, failOnServerErrors: true)
                |> map { answer -> RetainedDeliveryStep in
                    switch answer {
                    case let .affectedHistory(value):
                        if value.offset == 0 {
                            acknowledge()
                            report("ACK")
                        } else if value.offset < 0 {
                            report("DELIVERY-RPC")
                        }
                        owner.stateManager.addUpdateGroups([.updatePts(pts: value.pts, ptsCount: value.ptsCount)])
                        return value.offset > 0 ? .more : .finish
                    }
                }
                |> `catch` { error -> Signal<RetainedDeliveryStep, NoError> in
                    if let retry = retainedHistoryRetryAfter(error) { return .single(.transient(retry)) }
                    report("DELIVERY-RPC")
                    return .single(.finish)
                }
                |> timeout(30, queue: queue, alternate: .single(.transient(0)))
            }
        }
        |> mapToSignal { result -> Signal<RetainedDeliveryStep, NoError> in
            guard let ack = acknowledged.with({ $0 }), owner === account() else { return .single(result) }
            return action.finishExclusions(ack, job: job, index: index)
        }
        |> afterDisposed {
            action.cancel()
            JerkgramLocalStorageOperations.end(accountPeerId: id, lease: lease)
        }
    }
    let online = network.connectionStatus |> map { status -> Bool in
        if case .online = status { return true }
        return false
    }
    return retainedDeliveryLoop(online: online, queue: queue, step: step)
}

// An observer belongs to one confirmation, never to the next attempt in the
// same chat. Only the durable outbox can dispatch or retry a deletion.
private enum RetainedDeliveryFeedback {
    private static let observers = Atomic<[String: ValuePromise<String>]>(value: [:])

    static func register(_ id: String) -> ValuePromise<String> {
        let value = ValuePromise<String>()
        _ = observers.modify { var next = $0; next[id] = value; return next }
        return value
    }

    static func report(_ id: String, phase: String) {
        observers.with { $0[id] }?.set(phase)
    }

    static func remove(_ id: String) {
        _ = observers.modify { var next = $0; next.removeValue(forKey: id); return next }
    }
}

// Read the approved range from Telegram, independently of locally retained rows.
// A stale or missing reply can never authorize a second delete.
private func retainedHistoryReadBack(account: Account, peer: PeerId, upper: Int32) -> Signal<String, NoError> {
    guard upper > 0, upper < Int32.max else { return .single("UNVERIFIED") }
    return account.postbox.transaction { tx -> Api.InputPeer? in
        guard account.jerkgramArchiveAccessAllowed, let user = tx.getPeer(peer) as? TelegramUser, user.id == peer else { return nil }
        return apiInputPeer(user)
    }
    |> mapToSignal { input -> Signal<String, NoError> in
        guard let input else { return .single("UNVERIFIED") }
        return account.network.request(Api.functions.messages.getHistory(peer: input, offsetId: upper + 1,
            offsetDate: 0, addOffset: 0, limit: 1, maxId: upper + 1, minId: 0, hash: 0),
            automaticFloodWait: false, failOnServerErrors: true)
        |> map { response -> String in
            switch response {
            case let .messages(data):
                return data.messages.isEmpty ? "VERIFIED" : "REMAINING"
            case let .messagesSlice(data):
                if !data.messages.isEmpty { return "REMAINING" }
                return data.count == 0 && (data.flags & 2) == 0 ? "VERIFIED" : "UNVERIFIED"
            default:
                return "UNVERIFIED"
            }
        }
        |> `catch` { _ in .single("UNVERIFIED") }
        |> timeout(10, queue: .concurrentDefaultQueue(), alternate: .single("UNVERIFIED"))
    }
}

public extension TelegramEngine.Messages {
    func retainAndRevokeHistory(peerId: PeerId, active: @escaping () -> Bool = { true },
        confirmOmissions: ((Int, Int, Int) -> Signal<Bool, NoError>)? = nil,
        attachmentProgress: ((Int, Int, Bool) -> Void)? = nil,
        waitForUndo: (() -> Signal<Bool, NoError>)? = nil
    ) -> Signal<(scheduled: Bool, phase: String), NoError> {
        return deferred { [self] () -> Signal<(scheduled: Bool, phase: String), NoError> in
            let operation = RetainedConversation(account: self.account, peer: peerId, active: active,
                confirmOmissions: confirmOmissions, waitForUndo: waitForUndo)
            operation.attachmentProgress = attachmentProgress
            let owner = self.account.peerId.toInt64()
            guard let lease = JerkgramLocalStorageOperations.begin(accountPeerId: owner) else { return .single((false, "BUSY")) }
            let account = self.account
            let request = UUID().uuidString
            operation.dialogRequest = request
            let feedback = RetainedDeliveryFeedback.register(request)
            let released = Atomic(value: false)
            let release = {
                if !released.swap(true) {
                    operation.cancel()
                    JerkgramLocalStorageOperations.end(accountPeerId: owner, lease: lease)
                }
            }
            let prepare = jerkgramSettleConversationMedia(account: account)
            |> mapToSignal { settled -> Signal<Bool, NoError> in
                guard settled else { return .single(false) }
                operation.phase = "ACCESS"
                return account.postbox.transaction { tx -> Bool? in
                    guard account.jerkgramArchiveAccessAllowed, !account.supplementary,
                          peerId.namespace == Namespaces.Peer.CloudUser, peerId != account.peerId,
                          let user = tx.getPeer(peerId) as? TelegramUser, user.botInfo == nil else { return false }
                    guard tx.getPeerCachedData(peerId: peerId) is CachedUserData else { return nil }
                    return operation.allowed(tx)
                }
                |> mapToSignal { ready -> Signal<Bool, NoError> in
                    if let ready { return .single(ready) }
                    // List entry can precede the first profile/chat data load.
                    // A missing flag set is never interpreted as permission.
                    return _internal_fetchAndUpdateCachedPeerData(accountPeerId: account.peerId, peerId: peerId, network: account.network, postbox: account.postbox)
                    |> take(1)
                    |> timeout(30, queue: operation.worker, alternate: .single(false))
                    |> mapToSignal { loaded -> Signal<Bool, NoError> in
                        guard loaded else { return .single(false) }
                        return account.postbox.transaction { operation.allowed($0) }
                    }
                }
            }
            |> mapToSignal { allowed -> Signal<Bool, NoError> in
                return allowed ? operation.attempt() : .single(false)
            }
            |> mapToSignal { scheduled -> Signal<Bool, NoError> in
                // Cleanup failure cannot undo an already committed outbox.
                // Retry from the same Postbox decision on restart/export.
                return jerkgramSettleConversationMedia(account: account)
                |> map { _ in scheduled }
                |> then(.single(scheduled))
                |> take(1)
            }
            |> then(.single(false))
            |> take(1)
            |> map { scheduled -> (scheduled: Bool, phase: String) in
                let phase = scheduled ? "QUEUED" : operation.phase
                release()
                return (scheduled, phase)
            }
            |> afterDisposed(release)
            // Release the preparation lease before waiting. The outbox needs
            // that same lease to authenticate the committed snapshot.
            return prepare
            |> mapToSignal { result -> Signal<(scheduled: Bool, phase: String), NoError> in
                guard result.scheduled else { return .single(result) }
                let upper = operation.upper
                return feedback.get()
                |> take(1)
                |> timeout(30, queue: .concurrentDefaultQueue(), alternate: .single("QUEUED"))
                |> mapToSignal { phase -> Signal<(scheduled: Bool, phase: String), NoError> in
                    guard phase == "ACK", active() else { return .single((true, phase)) }
                    return retainedHistoryReadBack(account: account, peer: peerId, upper: upper)
                    |> map { (true, $0) }
                }
            }
            |> afterDisposed { RetainedDeliveryFeedback.remove(request) }
        }
    }
}
