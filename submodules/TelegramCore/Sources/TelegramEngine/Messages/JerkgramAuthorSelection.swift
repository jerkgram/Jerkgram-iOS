import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit

// Native message selection needs Postbox rows. Cache only missing search
// results using the native random insertion path. Never replace a retained row, mark a
// range as read, fill a history hole, or schedule a mutation of the dialogue.
public enum JerkgramAuthorSelection {
    public enum Progress {
        case searching(Int)
        case rechecking(Int, Int)
        case checkingTopic(Int)
        case checkingSender(Int)
        case floodWait(Int)
        case verifying(Int)
        case omitted(Int)
    }

    public enum Failure {
        case search, topicHistory, topicMismatch, localRead, changed, missingRows, missingAnchor
    }

    private enum Source {
        case retained(Int32)
        case cloud(Input)
    }

    private struct Input {
        let chat: Api.InputPeer
        let author: Api.InputPeer?
        let forum: Bool
        let forumTopic: Int32?
        let localUpper: Int32
        let onFloodWait: (String) -> Void

        var history: Input {
            return Input(chat: chat, author: nil, forum: forum, forumTopic: forumTopic, localUpper: localUpper, onFloodWait: onFloodWait)
        }
    }

    private struct Page {
        let ids: [MessageId]
        let next: Int32
        let wire: [Int32]
        let exactTotal: Int?
        let dates: [Int32?]
    }

    private struct SearchRange {
        let minId: Int32
        let maxId: Int32
        let minDate: Int32
        let maxDate: Int32
    }

    // Older Postbox rows may have filled a missing private from_id with
    // the recipient. Only correct that exact case. Keep explicit send-as
    // identities, forwarded attribution, topics and Saved Messages separate.
    public static func sender(of message: Message, accountPeerId: PeerId) -> PeerId? {
        let chat = message.id.peerId
        if chat.namespace == Namespaces.Peer.CloudUser, chat != accountPeerId,
           message.author?.id == chat, !message.flags.contains(.Incoming) {
            return accountPeerId
        }
        return message.author?.id
    }

    public static func isSelectable(_ message: Message) -> Bool {
        return !excluded(message.media, attributes: message.attributes)
    }

    public static func isRetained(_ message: Message) -> Bool {
        return jerkgramIsSavedHistoryDeletion(message)
    }

    private static func owned(_ transaction: Transaction, by account: Account) -> Bool {
        guard let state = transaction.getState() as? AuthorizedAccountState else { return false }
        return state.peerId == account.peerId && state.isTestingEnvironment == account.testingEnvironment
    }

    private static func page(account: Account, input: Input, offset: Int32, chatId: PeerId, authorId: PeerId, threadId: Int64?, through: Int32?, verifyOnly: Bool = false, range: SearchRange? = nil, overlapAnchor: Int32? = nil, olderOnly: Bool = false, deferCaching: Set<Int32> = []) -> Signal<Page?, NoError> {
        // The sender index can lag the initial local snapshot. A later hit
        // between the two heads is evidence, not a row to cache or accept.
        // A dated recovery already has a stricter seam from getReplies.
        let upper = through ?? Int32.max
        let evidenceUpper = !olderOnly && input.forumTopic != nil && input.author != nil ? max(upper, input.localUpper) : upper
        let since = FetchedAnswerAge.now()
        let request: Signal<Api.messages.Messages, MTRpcError>
        if chatId.namespace != Namespaces.Peer.CloudUser, let author = input.author {
            let topic = threadId.flatMap { Int32(exactly: $0) }.flatMap { $0 > 0 ? $0 : nil }
            request = account.network.request(Api.functions.messages.search(flags: topic == nil ? 1 : 3, peer: input.chat, q: "", fromId: author, savedPeerId: nil, savedReaction: nil, topMsgId: topic, filter: .inputMessagesFilterEmpty, minDate: range?.minDate ?? 0, maxDate: range?.maxDate ?? 0, offsetId: offset, addOffset: 0, limit: 100, maxId: range?.maxId ?? 0, minId: range?.minId ?? 0, hash: 0), failOnServerErrors: true, onFloodWaitError: input.onFloodWait)
        } else if let topic = input.forumTopic {
            // Inexact sender searches need the history of this topic only.
            // General is topic 1. Monoforums and Saved Messages use other IDs.
            request = account.network.request(Api.functions.messages.getReplies(peer: input.chat, msgId: topic,
                offsetId: offset, offsetDate: 0, addOffset: 0, limit: 100, maxId: 0, minId: 0, hash: 0), failOnServerErrors: true, onFloodWaitError: input.onFloodWait)
        } else {
            request = account.network.request(Api.functions.messages.getHistory(peer: input.chat, offsetId: offset, offsetDate: 0, addOffset: 0, limit: 100, maxId: 0, minId: 0, hash: 0), failOnServerErrors: true, onFloodWaitError: input.onFloodWait)
        }
        // A page is consumed once. Release the snapshot before delivering
        // the result so accumulating exclusions never copies the entire set
        // at every page of a long search. Retries precede take(1).
        let deferred = deferCaching.isEmpty ? nil : Atomic(value: deferCaching)
        return request
        |> map { Optional($0) }
        |> `catch` { error -> Signal<Api.messages.Messages?, NoError> in
            // Retry only the failed read, once. The transport owns flood
            // waits. A denied or invalid cursor cannot start a new search.
            guard (500 ..< 600).contains(error.errorCode) else { return .single(nil) }
            return request
            |> delay(1.0, queue: .concurrentDefaultQueue())
            |> map { Optional($0) }
            |> `catch` { _ -> Signal<Api.messages.Messages?, NoError> in .single(nil) }
        }
        |> then(.single(nil))
        |> take(1)
        |> mapToSignal { response -> Signal<Page?, NoError> in
            guard let response else { return .single(nil) }
            let rows: [Api.Message]
            let exactTotal: Int?
            let channelPts: Int32?
            switch response {
            case let .messages(data):
                rows = data.messages
                channelPts = nil
                exactTotal = offset == (range?.maxId ?? 0) ? rows.count : nil
            case let .messagesSlice(data):
                guard data.searchFlood == nil else { return .single(nil) }
                rows = data.messages
                channelPts = nil
                exactTotal = data.flags & (1 << 1) == 0 ? Int(data.count) : nil
            case let .channelMessages(data):
                rows = data.messages
                channelPts = data.pts
                exactTotal = data.flags & (1 << 1) == 0 ? Int(data.count) : nil
            case .messagesNotModified: return .single(nil)
            }
            // Count wire ids, including nonselectable rows. The strict offset
            // and page-local uniqueness make the count unique across pages.
            let sorted = rows.sorted { $0.rawId > $1.rawId }
            let wire = sorted.map { $0.rawId }
            guard wire.count <= 100, Set(wire).count == wire.count,
                  rows.allSatisfy({ $0.peerId == nil || $0.peerId == chatId }),
                  (wire.last ?? 1) > 0, offset == 0 || (wire.first ?? 0) < offset,
                  exactTotal.map({ $0 >= wire.count }) ?? true else { return .single(nil) }
            let next = wire.last ?? 0
            // In a forum a date-boundary probe also needs to check the
            // row itself. It must not import anything into the chat.
            if wire.isEmpty || (verifyOnly && (input.forumTopic == nil || input.author == nil)) {
                return .single(Page(ids: [], next: next, wire: wire, exactTotal: exactTotal, dates: []))
            }
            return account.postbox.transaction { transaction -> Page? in
                let deferredIds = deferred?.swap([]) ?? []
                guard owned(transaction, by: account), !FetchedAnswerAge.isTooOldToStore(answeredAt: since) else { return nil }
                var matches = [StoreMessage]()
                for row in rows {
                    guard case .message = row, row.rawId <= evidenceUpper || row.rawId == overlapAnchor else { continue }
                    guard let message = StoreMessage(apiMessage: row, accountPeerId: account.peerId, peerIsForum: input.forum),
                          case let .Id(id) = message.id, id.peerId == chatId, id.namespace == Namespaces.Message.Cloud else { return nil }
                    guard message.authorId == authorId, threadId == nil || threadId == message.threadId,
                          !excluded(message.media, attributes: message.attributes) else { continue }
                    // Same version as a normal history fill. Unversioned
                    // channel rows can trigger a second validation and edit
                    // while the selection is reading back its own inserts.
                    if let channelPts {
                        var attributes = message.attributes
                        attributes.append(ChannelMessageStateVersionAttribute(pts: channelPts))
                        matches.append(message.withUpdatedAttributes(attributes))
                    } else {
                        matches.append(message)
                    }
                }
                // A concurrent erase wins, including after a restart with
                // cloud deletions still in the operation log. Reconcile edits
                // before importing any missing message into normal history.
                let surviving = fetchedMessagesWithoutRecentDeletions(transaction: transaction, messages: matches, logTag: "AuthorSelection", logPrefix: "page")
                let refreshed = fetchedMessagesWithRecentEdits(transaction: transaction, messages: surviving, since: since, logTag: "AuthorSelection", logPrefix: "page")
                var ids = [MessageId]()
                var insert = [StoreMessage]()
                for message in refreshed {
                    guard case let .Id(id) = message.id, id.peerId == chatId,
                          message.authorId == authorId, threadId == nil || threadId == message.threadId,
                          !excluded(message.media, attributes: message.attributes) else { continue }
                    if let stored = transaction.getMessage(id) {
                        // Retained rows are included later under local visibility rules.
                        if !isSelectable(stored) || isRetained(stored) { continue }
                    } else if !verifyOnly && id.id <= upper && !deferredIds.contains(id.id) {
                        insert.append(message)
                    }
                    // Report conflicts too. A retry alone cannot restore
                    // an earlier exclusion to sparse history.
                    ids.append(id)
                }
                if !insert.isEmpty {
                    transaction.addSparseHistory(insert)
                }
                return Page(ids: ids, next: next, wire: wire, exactTotal: exactTotal, dates: sorted.map { $0.timestamp })
            }
        }
    }

    private static func excluded(_ media: [Media], attributes: [MessageAttribute]) -> Bool {
        return media.contains(where: {
            $0 is TelegramMediaAction || $0 is TelegramMediaExpiredContent || ($0 as? TelegramMediaStory)?.isMention == true
        }) || attributes.contains(where: { attribute in
            if attribute is EphemeralMessageAttribute || attribute is AutoclearTimeoutMessageAttribute { return true }
            if let timer = attribute as? AutoremoveTimeoutMessageAttribute {
                return isMediaViewTimer(timeout: timer.timeout, countdownBeginTime: timer.countdownBeginTime, media: media)
            }
            return false
        })
    }

    // Each subscription owns one cursor. A queue hop separates pages so
    // disposal cancels the active RPC and no chain of older pages is retained.
    public static func ids(account: Account, anchor: MessageId, authorId: PeerId, threadId: Int64?, showDeleted: Bool, retainedOnly: Bool, confirmTopicScan: ((Int?) -> Signal<Bool, NoError>)? = nil, failed: ((Failure) -> Void)? = nil, progress: ((Progress) -> Void)? = nil) -> Signal<[MessageId]?, NoError> {
        let chatId = anchor.peerId
        guard JerkgramAuthorRules.supports(chatId), anchor.namespace == Namespaces.Message.Cloud, anchor.id > 0 else { return .single(nil) }
        return Signal { subscriber in
            let queue = Queue(name: "Jerkgram.AuthorSelection")
            let active = MetaDisposable()
            let observer = MetaDisposable()
            let cancelled = Atomic(value: false)
            var through: Int32?
            var firstPage: [Int32] = []
            var uncheckedIds: [Int32] = []
            var uncheckedDates: [Int32?] = []
            var expected: Int?
            var beganInexact = false
            var growth = 0
            var retried = false
            var received = 0
            var pending = Set<MessageId>()
            var unconfirmedTopicIds = Set<Int32>()
            var remainingHistoryIds = [Int32]()
            var rejectedTopicIds = Set<Int32>()
            var selected = Set<MessageId>()
            var verified = 0
            var scannedAgain = false
            var reported = 0
            var checkingTopic = false
            var historyPages = 0
            var allowedLongHistory = false
            // Keep at most five automatic history pages. The wire ID of an
            // expired row is still authoritative. A missing ID is not.
            var historyPrefix = Set<Int32>()
            var topicProof: (history: Input, cursor: Int32, headIds: [MessageId]?)?
            // These observations belong to one local scan. A retry must
            // discard them without forgetting evidence from the server.
            var localGaps = Set<Int32>()
            var datedPositions = [Int32: Int]()
            var datedRows = [(id: Int32, date: Int32)]()
            var splitCounts = [(head: Int32, after: Int32, count: Int)]()
            func reportProgress() {
                if pending.count > reported {
                    reported = pending.count
                    progress?(.searching(reported))
                }
            }
            let lower = MessageIndex.lowerBound(peerId: chatId, namespace: Namespaces.Message.Cloud)
            let upper = MessageIndex.upperBound(peerId: chatId, namespace: Namespaces.Message.Cloud)
            // Choose one order per subscription, including its retries.
            var useThreadIndex = false
            var scanStart: MessageIndex { useThreadIndex ? upper : lower }
            var scanEnd: MessageIndex { useThreadIndex ? lower : upper }
            func finish(_ result: [MessageId]?, _ reason: Failure? = nil) {
                observer.dispose()
                guard !cancelled.with({ $0 }) else { return }
                if result == nil { failed?(reason ?? (checkingTopic ? .topicHistory : .search)) }
                subscriber.putNext(result)
                subscriber.putCompletion()
            }
            let authors: Set<PeerId> = chatId.namespace == Namespaces.Peer.CloudUser && authorId == account.peerId
                ? [chatId, authorId] : [authorId]
            func scan(_ from: MessageIndex, localUpper: Int32, checkingHeadOf topic: Input? = nil, watching: Atomic<Bool>? = nil) {
                guard remainingHistoryIds.isEmpty, topicProof != nil || unconfirmedTopicIds.isEmpty else {
                    finish(nil, .topicMismatch)
                    return
                }
                // A locally retained row can be newer than the server's first
                // surviving row. New arrivals beyond both snapshots stay out.
                let bound = MessageId(peerId: chatId, namespace: anchor.namespace, id: max(localUpper, through ?? anchor.id))
                let changed = watching ?? Atomic(value: false)
                guard !cancelled.with({ $0 }) else { return }
                if watching == nil { progress?(.verifying(pending.count)) }
                let signal = account.postbox.transaction { transaction -> ([MessageId], [MessageId], [MessageId], MessageIndex?) in
                    guard owned(transaction, by: account) else { return ([], [], [], from) }
                    if watching == nil {
                        observer.set(transaction.observeHistoryScan(through: bound, threadId: threadId) {
                            let _ = changed.swap(true)
                        })
                    }
                    guard let page = transaction.checkedAuthorHistoryPage(from: from, to: scanEnd, limit: 128, authors: authors, threadId: threadId) else {
                        return ([], [], [], from)
                    }
                    var eligible = [MessageId]()
                    var retained = [MessageId]()
                    var excludedIds = [MessageId]()
                    for row in page.rows where row.id.peerId == chatId && row.id.namespace == anchor.namespace && row.id.id > 0 && row.id.id <= bound.id && sender(of: row, accountPeerId: account.peerId) == authorId && (threadId == nil || row.threadId == threadId) {
                        // Consumption or a hidden tombstone can win after an RPC.
                        // Resolve the id without selecting or replacing its content.
                        if !isSelectable(row) {
                            excludedIds.append(row.id)
                        } else if isRetained(row) {
                            if row.isVisibleInJerkgramHistory(showDeleted: showDeleted) { retained.append(row.id) }
                            else { excludedIds.append(row.id) }
                        } else if !retainedOnly {
                            eligible.append(row.id)
                        }
                    }
                    return (eligible, retained, excludedIds, page.next)
                }
                active.set((signal |> deliverOn(queue)).start(next: { eligible, retained, excludedIds, next in
                    // Preserve the wire set across one local retry. One id has
                    // one index within a stable scan, so verification is linear.
                    if changed.with({ $0 }) {
                        guard !scannedAgain else { finish(nil, .changed); return }
                        scannedAgain = true
                        selected.removeAll(keepingCapacity: true)
                        localGaps.removeAll(keepingCapacity: true)
                        verified = 0
                        queue.justDispatch { scan(scanStart, localUpper: localUpper, checkingHeadOf: topic) }
                        return
                    }
                    // A consistent count can still describe a lagging search
                    // index. Only newer, eligible rows of this author in this
                    // topic justify a history read. Never select on cache alone.
                    if let topic, let top = through, eligible.contains(where: { $0.id > top }) {
                        observer.set(nil)
                        selected.removeAll(keepingCapacity: true)
                        verified = 0
                        restartFromHistory(topic)
                        return
                    }
                    if let proof = topicProof {
                        for id in eligible where !pending.contains(id) {
                            if id.id >= proof.cursor {
                                // An edit or expiry on the topic page wins. An
                                // absent ID above its cursor cannot be recovered
                                // by continuing below that cursor.
                                guard historyPrefix.contains(id.id) else { finish(nil, .topicMismatch); return }
                                continue
                            }
                            // Keep scanning. The sequential plan can see an
                            // older gap before an irrecoverable head gap.
                            localGaps.insert(id.id)
                        }
                    } else if checkingTopic && !allowedLongHistory {
                        // A short topic can finish without ever asking for
                        // confirmation. Account for every known match here too.
                        guard eligible.allSatisfy({ historyPrefix.contains($0.id) }) else {
                            finish(nil, .topicMismatch)
                            return
                        }
                    }
                    for id in eligible where pending.contains(id) {
                        selected.insert(id)
                        verified += 1
                    }
                    for id in excludedIds where pending.contains(id) { verified += 1 }
                    for id in retained {
                        selected.insert(id)
                        if pending.contains(id) { verified += 1 }
                    }
                    if let next {
                        guard useThreadIndex ? next < from : next > from else { finish(nil, .localRead); return }
                        queue.justDispatch { scan(next, localUpper: localUpper, checkingHeadOf: topic, watching: changed) }
                    } else if let proof = topicProof, proof.headIds == nil || !localGaps.isEmpty {
                        observer.set(nil)
                        topicProof = nil
                        unconfirmedTopicIds.formUnion(localGaps)
                        localGaps.removeAll()
                        if let headIds = proof.headIds { pending = Set(headIds) }
                        selected.removeAll(keepingCapacity: true)
                        verified = 0
                        askToReadHistory(proof.history, from: proof.cursor)
                    } else {
                        guard verified == pending.count else { finish(nil, .missingRows); return }
                        guard selected.contains(anchor) else { finish(nil, .missingAnchor); return }
                        // Compare actual returned IDs, never the estimate from search.
                        // Local retained rows and newer arrivals cannot mask omissions.
                        if !datedPositions.isEmpty, let through {
                            let omitted = datedPositions.keys.reduce(into: 0) { count, id in
                                if id <= through && !selected.contains(MessageId(peerId: chatId, namespace: anchor.namespace, id: id)) {
                                    count += 1
                                }
                            }
                            if omitted > 0 { progress?(.omitted(omitted)) }
                        }
                        finish(Array(selected))
                    }
                }))
            }
            func restart(_ input: Input, recoverWith sender: Input? = nil) {
                guard !retried else { finish(nil); return }
                retried = true
                pending.removeAll(keepingCapacity: true)
                firstPage = []
                uncheckedIds.removeAll(keepingCapacity: true)
                uncheckedDates.removeAll(keepingCapacity: true)
                expected = nil
                growth = 0
                received = 0
                queue.justDispatch { load(input, 0, recoverWith: sender) }
            }
            // Only overlapping searches need negative evidence. Ordinary
            // pages keep the existing cursor and candidate set. Never infer
            // an exclusion for a row outside the original snapshot.
            func exclusions(_ wire: [Int32], matching hits: Set<MessageId>, below cursor: Int32? = nil, localUpper: Int32 = 0) -> Set<Int32> {
                var ids = Set<Int32>()
                for id in wire where id <= max(through ?? Int32.max, localUpper) {
                    if let cursor, id >= cursor { continue }
                    if !hits.contains(MessageId(peerId: chatId, namespace: anchor.namespace, id: id)) { ids.insert(id) }
                }
                return ids
            }
            func restartFromHistory(_ input: Input, after page: Page? = nil) {
                // A precise reply count alone cannot disprove a matching row
                // from the sender search. Require the topic to account for
                // each ID, then use its latest visibility and author.
                if input.forumTopic != nil {
                    guard !retried, input.author != nil else { finish(nil); return }
                    checkingTopic = true
                    unconfirmedTopicIds.formUnion(pending.lazy.map(\.id))
                    if let page {
                        unconfirmedTopicIds.formUnion(page.ids.lazy.map(\.id))
                        rejectedTopicIds.formUnion(exclusions(page.wire, matching: Set(page.ids), localUpper: input.localUpper))
                    }
                    unconfirmedTopicIds.insert(anchor.id)
                    // Preserve both snapshots, even if an empty search never
                    // produced a head. Only a short nonempty approximate first
                    // page needs getReplies to establish the original upper ID.
                    if let top = through {
                        through = max(top, input.localUpper)
                    } else if !beganInexact || firstPage.isEmpty {
                        through = input.localUpper
                    }
                    datedPositions.removeAll()
                    datedRows.removeAll()
                    splitCounts.removeAll()
                    progress?(.checkingTopic(0))
                }
                restart(input.history, recoverWith: input.forumTopic == nil ? nil : input)
            }
            // Only a well-formed but inconclusive sender result can switch
            // to getReplies. Never widen to the whole forum or retry a denial.
            func inconclusive(_ input: Input, page: Page? = nil, retry: Bool = false) {
                if input.author != nil && input.forumTopic != nil {
                    restartFromHistory(input, after: page)
                } else if retry {
                    restart(input)
                } else {
                    finish(nil)
                }
            }
            func verify(_ input: Input) {
                if input.author != nil && input.forumTopic != nil && (!pending.contains(anchor) || !unconfirmedTopicIds.isEmpty) {
                    restartFromHistory(input)
                } else {
                    let checkHead = input.author != nil && input.forumTopic != nil && (through ?? input.localUpper) < input.localUpper
                    if !checkHead { rejectedTopicIds.removeAll() }
                    queue.justDispatch { scan(scanStart, localUpper: input.localUpper, checkingHeadOf: checkHead ? input : nil) }
                }
            }
            // A sender result can be observed first on a seed, an
            // approximate parent, or a narrow verification page. Check
            // every overlap before trusting its count or replacing rows.
            // Only keep provisional hits that are not in the result yet.
            func agreesWithTopic(_ input: Input, _ batch: Page, probe: Bool = false) -> Bool {
                guard input.forumTopic != nil, input.author != nil else { return true }
                if let through, through < input.localUpper, batch.ids.contains(where: { $0.id > through }) {
                    // Even an exact shift can expose an older, missed match.
                    // Validate it against the topic before changing selection.
                    restartFromHistory(input, after: batch)
                    return false
                }
                if batch.wire.count != batch.ids.count {
                    let missing = exclusions(batch.wire, matching: Set(batch.ids), localUpper: input.localUpper)
                    rejectedTopicIds.formUnion(missing)
                    if !unconfirmedTopicIds.isDisjoint(with: missing) || missing.contains(where: {
                        pending.contains(MessageId(peerId: chatId, namespace: anchor.namespace, id: $0))
                    }) {
                        restartFromHistory(input, after: batch)
                        return false
                    }
                }
                if !rejectedTopicIds.isEmpty, batch.ids.contains(where: { rejectedTopicIds.contains($0.id) }) {
                    restartFromHistory(input, after: batch)
                    return false
                }
                if probe {
                    for id in batch.ids where !pending.contains(id) { unconfirmedTopicIds.insert(id.id) }
                }
                return true
            }
            func acceptCandidates(_ page: Page) {
                pending.formUnion(page.ids)
                if !unconfirmedTopicIds.isEmpty { unconfirmedTopicIds.subtract(page.ids.lazy.map(\.id)) }
            }
            func replaceCandidates(_ page: Page) {
                // An unchanged ID can now be an expired attachment or an edit
                // outside this selection. The latest eligible subset wins.
                for id in page.wire {
                    pending.remove(MessageId(peerId: chatId, namespace: anchor.namespace, id: id))
                }
                acceptCandidates(page)
            }
            func checkRange(_ input: Input, start: Int, matched: Int = 0) {
                guard !cancelled.with({ $0 }) else { return }
                // Fallback when the server does not count ID windows. Check
                // every wire ID, not just the first page of a larger window.
                // Leave both ends open and keep equal timestamps together.
                let limit = min(start + 100, uncheckedIds.count)
                var end = limit
                if end < uncheckedDates.count {
                    while end > start, let date = uncheckedDates[end], date == uncheckedDates[end - 1] {
                        end -= 1
                    }
                    if end == start { end = limit }
                }
                let upper = start == 0 ? 0 : uncheckedIds[start - 1]
                let minId = end == uncheckedIds.count ? 0 : uncheckedIds[end]
                let from: Int32
                if end < uncheckedDates.count, let older = uncheckedDates[end], let newer = uncheckedDates[end - 1],
                   older > 0, older < newer {
                    from = older
                } else {
                    from = 0
                }
                let to = start == 0 ? 0 : uncheckedDates[start].flatMap { $0 > 0 && $0 < Int32.max ? $0 + 1 : nil } ?? 0
                let range = SearchRange(minId: minId, maxId: upper, minDate: from, maxDate: to)
                let offset = matched == 0 ? upper : uncheckedIds[start + matched - 1]
                let signal = page(account: account, input: input, offset: offset, chatId: chatId, authorId: authorId, threadId: threadId, through: through, range: range, deferCaching: rejectedTopicIds)
                active.set((signal |> deliverOn(queue)).start(next: { proof in
                    guard let proof else { finish(nil); return }
                    guard agreesWithTopic(input, proof) else { return }
                    if matched == 0 && proof.exactTotal == nil {
                        restartFromHistory(input, after: proof)
                        return
                    }
                    let next = start + matched + proof.wire.count
                    guard proof.exactTotal.map({ $0 == end - start }) ?? true, !proof.wire.isEmpty,
                          next <= end, proof.wire.elementsEqual(uncheckedIds[(start + matched) ..< next]) else {
                        inconclusive(input, page: proof)
                        return
                    }
                    replaceCandidates(proof)
                    progress?(.verifying(next))
                    if next < end {
                        queue.justDispatch { checkRange(input, start: start, matched: next - start) }
                    } else if end == uncheckedIds.count {
                        verify(input)
                    } else {
                        queue.justDispatch { checkRange(input, start: end) }
                    }
                }))
            }
            // After two approximate pages, read exact, contiguous ID intervals
            // directly. Only the two seed pages overlap. Begin at the real
            // head so a missing newest ID cannot become the snapshot bound.
            func loadWindow(_ input: Input, upper: Int32, span: Int64, cursor: Int32 = 0, count: Int? = nil, seen: Int = 0) {
                guard !cancelled.with({ $0 }) else { return }
                guard let top = uncheckedIds.first, let seed = uncheckedIds.last else { finish(nil); return }
                let high = upper == 0 ? Int64(top) : Int64(upper) - 1
                let span = min(span, high)
                let low = Int32(high - span)
                let range = SearchRange(minId: low, maxId: upper, minDate: 0, maxDate: 0)
                let signal = page(account: account, input: input, offset: cursor == 0 ? upper : cursor, chatId: chatId, authorId: authorId, threadId: threadId, through: through, range: range, deferCaching: rejectedTopicIds)
                active.set((signal |> deliverOn(queue)).start(next: { page in
                    guard let page else { finish(nil); return }
                    guard agreesWithTopic(input, page, probe: true) else { return }
                    // Some servers count all dates before applying ID filters.
                    // An unsupported initial window resumes the original search.
                    if upper == 0, seen == 0, (page.exactTotal ?? Int.max) > 2_500 {
                        if page.exactTotal == nil, span / 2 >= Int64(top - seed) + 1 {
                            queue.justDispatch { loadWindow(input, upper: upper, span: span / 2) }
                        } else {
                            queue.justDispatch { load(input, seed) }
                        }
                        return
                    }
                    if page.exactTotal == nil, seen == 0, span > 100 {
                        queue.justDispatch { loadWindow(input, upper: upper, span: span / 2) }
                        return
                    }
                    // A zero on an empty page can refer to just the tail.
                    // The preceding count still requires independent verification.
                    let reported = page.wire.isEmpty && page.exactTotal == 0 ? count ?? 0 : page.exactTotal
                    guard let total = reported ?? count, count == nil || count == total,
                          page.wire.isEmpty || page.next > low, seen + page.wire.count <= total else {
                        inconclusive(input, page: page)
                        return
                    }
                    if (upper != 0 && Int64(total) > span) ||
                       (upper == 0 && low > 0 && page.wire.isEmpty && seen == uncheckedIds.count && seen < total) {
                        // A date-only count can exceed the IDs in a window.
                        // Resume at the last contiguous ID and verify the whole
                        // sequence independently before publishing a selection.
                        if input.forumTopic != nil {
                            for id in pending where id.id < seed { unconfirmedTopicIds.insert(id.id) }
                        }
                        pending = pending.filter { $0.id >= seed }
                        queue.justDispatch { load(input, seed) }
                        return
                    }
                    if upper == 0 {
                        let overlap = uncheckedIds.dropFirst(seen).prefix(page.wire.count)
                        guard page.wire.prefix(overlap.count).elementsEqual(overlap), total >= uncheckedIds.count else {
                            inconclusive(input, page: page)
                            return
                        }
                        uncheckedIds.append(contentsOf: page.wire.dropFirst(overlap.count))
                        uncheckedDates.append(contentsOf: page.dates.dropFirst(overlap.count))
                        received = uncheckedIds.count
                        replaceCandidates(page)
                    } else {
                        acceptCandidates(page)
                    }
                    reportProgress()
                    let loaded = seen + page.wire.count
                    if loaded < total {
                        guard page.next > low else { inconclusive(input, page: page); return }
                        queue.justDispatch { loadWindow(input, upper: upper, span: span, cursor: page.next, count: total, seen: loaded) }
                    } else if low == 0 {
                        verify(input)
                    } else {
                        // Both API bounds are exclusive. Expand sparse windows
                        // geometrically to jump long gaps without issuing floods.
                        let nextSpan = total < 500 ? min(Int64(Int32.max), span * 2) : span
                        queue.justDispatch { loadWindow(input, upper: low + 1, span: nextSpan) }
                    }
                }))
            }
            func checkHead(_ input: Input, _ count: Int) {
                guard !cancelled.with({ $0 }) else { return }
                // Even a perfect shift of the IDs can hide a change of
                // author, topic or visibility. Compare both directions
                // before accepting the count or trying a dated search.
                let inTopic = input.forumTopic != nil
                let rejected = inTopic && input.author == nil ? exclusions(firstPage, matching: pending) : rejectedTopicIds
                let signal = page(account: account, input: input, offset: 0, chatId: chatId, authorId: authorId, threadId: threadId, through: through, verifyOnly: !inTopic, deferCaching: rejected)
                active.set((signal |> deliverOn(queue)).start(next: { head in
                    guard let head else { finish(nil); return }
                    guard agreesWithTopic(input, head) else { return }
                    if inTopic && input.author == nil {
                        let missing = exclusions(head.wire, matching: Set(head.ids))
                        if head.ids.contains(where: { rejected.contains($0.id) }) || missing.contains(where: {
                            pending.contains(MessageId(peerId: chatId, namespace: anchor.namespace, id: $0))
                        }) {
                            finish(nil, .topicMismatch)
                            return
                        }
                    }
                    // If the count grew while paging, confirm the additions
                    // precede the original head. A count alone cannot show this.
                    let added: Int
                    if let total = head.exactTotal {
                        added = total - count
                    } else if growth > 0, firstPage.count == 100, head.wire.count == 100 {
                        // The precise total came from a later page. Use only
                        // the ids of this approximate page to witness the shift.
                        added = growth
                    } else {
                        inconclusive(input, page: head, retry: true)
                        return
                    }
                    guard added >= growth, added < head.wire.count,
                          let top = firstPage.first, head.wire.prefix(added).allSatisfy({ $0 > top }),
                          head.wire.dropFirst(added).elementsEqual(firstPage.prefix(head.wire.count - added)) else {
                        inconclusive(input, page: head, retry: true)
                        return
                    }
                    verify(input)
                }))
            }
            // Some searches cap the cursor or the reported total at 10,000.
            // Partition by time instead of replaying that same cursor. Every
            // interval needs an exact count. Keep the old prefix as a witness
            // until it has been matched in full, including non-selectable IDs.
            var datedSnapshotCount = 0
            var datedMinimum = 0
            func verifyDateCounts(_ input: Input, from: Int = 0) {
                guard !cancelled.with({ $0 }) else { return }
                guard datedRows.count >= datedMinimum, datedSnapshotCount >= max(uncheckedIds.count, expected ?? 0) else {
                    finish(nil)
                    return
                }
                // A count belongs to the interval starting at its own head.
                // Later arrivals and previously scanned seconds cannot replace
                // missing rows. An inclusive upper edge can reuse an earlier ID.
                for index in from ..< splitCounts.count {
                    let sample = splitCounts[index]
                    guard let start = datedPositions[sample.head], sample.count <= datedRows.count - start else {
                        finish(nil)
                        return
                    }
                    let last = start + sample.count - 1
                    let edge = datedRows[last]
                    if edge.date > sample.after { continue }
                    guard edge.date == sample.after, sample.after < Int32.max else { finish(nil); return }
                    // This second was read in a neighbouring window. Only
                    // credit its ID if the same lower bound actually returns
                    // it. Keep the probe narrow to avoid the 10,000-row cap.
                    let range = SearchRange(minId: 0, maxId: 0, minDate: sample.after, maxDate: sample.after + 1)
                    let signal = page(account: account, input: input, offset: datedRows[last - 1].id, chatId: chatId,
                                      authorId: authorId, threadId: threadId, through: through, verifyOnly: true, range: range, deferCaching: rejectedTopicIds)
                    active.set((signal |> deliverOn(queue)).start(next: { proof in
                        guard let proof, proof.wire.first == edge.id else { finish(nil); return }
                        guard agreesWithTopic(input, proof, probe: true) else { return }
                        queue.justDispatch { verifyDateCounts(input, from: index + 1) }
                    }))
                    return
                }
                verify(input)
            }
            func loadDates(_ input: Input, before: Int32 = 0, after: Int32 = 0, cursor: Int32 = 0,
                           count: Int? = nil, seen: Int = 0, sample: Page? = nil) {
                guard !cancelled.with({ $0 }) else { return }
                let range = SearchRange(minId: 0, maxId: 0, minDate: after, maxDate: before)
                let signal: Signal<Page?, NoError>
                if let sample {
                    signal = .single(sample)
                } else {
                    signal = page(account: account, input: input, offset: cursor, chatId: chatId, authorId: authorId,
                                  threadId: threadId, through: through, range: range, deferCaching: rejectedTopicIds)
                }
                active.set((signal |> deliverOn(queue)).start(next: { batch in
                    guard let batch else { finish(nil); return }
                    let splitting = seen == 0 && (batch.exactTotal ?? Int.max) >= 10_000
                    guard agreesWithTopic(input, batch, probe: splitting) else { return }
                    // A count can become precise only when switching to date
                    // windows. Splitting must not discard that lower bound.
                    datedMinimum = max(datedMinimum, batch.exactTotal ?? 0)
                    if before == 0, after == 0, cursor == 0, let total = batch.exactTotal,
                       let through, let newer = batch.wire.firstIndex(of: through) {
                        expected = max(expected ?? 0, total - newer)
                    }
                    if splitting {
                        if let total = batch.exactTotal {
                            guard let head = batch.wire.first else { finish(nil); return }
                            splitCounts.append((head, after, total))
                        }
                        // Sample this interval itself. Sparse months need no
                        // scans of empty days and equal timestamps stay together.
                        let sampleDates = batch.dates.compactMap { $0 }
                        guard let first = sampleDates.first, let oldest = sampleDates.last, first > 1,
                              before == 0 || first <= before else { finish(nil); return }
                        let newest = before == 0 ? first : min(first, before - 1)
                        guard newest - 1 > after else { finish(nil); return }
                        // Aim for half the 10,000 limit on a precise 100-row
                        // sample. Keep the smaller estimate for uncertain
                        // counts and short pages. Dense windows still bisect.
                        let pages: Int64 = batch.exactTotal != nil && sampleDates.count == 100 ? 50 : 15
                        let span = max(1, (Int64(newest) - Int64(oldest) + 1) * pages)
                        let next = Int32(max(Int64(after) + 1, Int64(newest) - span))
                        let start = after == 0 ? next : newest - (newest - after) / 2
                        queue.justDispatch { loadDates(input, before: before, after: start) }
                        return
                    }
                    guard let total = count ?? batch.exactTotal,
                          batch.exactTotal == nil || batch.exactTotal == total,
                          seen + batch.wire.count <= total,
                          batch.dates.count == batch.wire.count else { finish(nil); return }
                    for (id, timestamp) in zip(batch.wire, batch.dates) {
                        guard let date = timestamp, date >= after, before == 0 || date <= before else { finish(nil); return }
                        // Count each whole second in exactly one interval, even
                        // when the response repeats a boundary. A late post
                        // counts on the wire but cannot prove a snapshot ID.
                        if date == after || date == before { continue }
                        guard datedPositions.updateValue(datedRows.count, forKey: id) == nil else { finish(nil); return }
                        datedRows.append((id, date))
                        if id > (through ?? Int32.max) { continue }
                        guard datedSnapshotCount >= uncheckedIds.count || uncheckedIds[datedSnapshotCount] == id else {
                            finish(nil)
                            return
                        }
                        datedSnapshotCount += 1
                    }
                    replaceCandidates(batch)
                    if datedSnapshotCount < uncheckedIds.count {
                        progress?(.rechecking(datedSnapshotCount, uncheckedIds.count))
                    }
                    reportProgress()
                    let loaded = seen + batch.wire.count
                    if loaded < total {
                        guard batch.next > 0 else { finish(nil); return }
                        queue.justDispatch { loadDates(input, before: before, after: after, cursor: batch.next,
                                                       count: total, seen: loaded) }
                    } else if after > 0 {
                        queue.justDispatch { loadDates(input, before: after + 1) }
                    } else {
                        queue.justDispatch { verifyDateCounts(input) }
                    }
                }))
            }
            // A large topic is never an implicit retry budget. Keep the
            // cursor and snapshot while the user decides. Disposing this
            // subscription must also dispose the decision.
            func checkBeforeContinuing(_ history: Input, from offset: Int32) {
                topicProof = (history, offset, nil)
                queue.justDispatch { scan(scanStart, localUpper: history.localUpper) }
            }
            func askToReadHistory(_ history: Input, from offset: Int32) {
                // A page may complete synchronously inside active.set(start()).
                // Install the decision on the next turn so the page's returned
                // disposable cannot overwrite a pending user response.
                queue.justDispatch {
                    guard !cancelled.with({ $0 }) else { return }
                    guard !allowedLongHistory, let confirmTopicScan else { finish(nil, .topicHistory); return }
                    let decision = confirmTopicScan(expected.map { $0 + growth }) |> then(.single(false)) |> take(1)
                    active.set((decision |> deliverOn(queue)).start(next: { approved in
                        guard !cancelled.with({ $0 }) else { return }
                        guard approved else { finish(nil, .topicHistory); return }
                        allowedLongHistory = true
                        rejectedTopicIds.removeAll()
                        // History is strictly descending. Order the remaining
                        // witnesses once, off the main queue, then consume
                        // them in step with the wire IDs of each page.
                        historyPrefix.removeAll()
                        remainingHistoryIds = unconfirmedTopicIds.sorted()
                        unconfirmedTopicIds.removeAll()
                        progress?(.checkingTopic(received))
                        queue.justDispatch { load(history, offset) }
                    }))
                }
            }
            // getReplies supplies a trustworthy head even if search is
            // behind. Bound the older sender search by the date of the
            // seam. Include its whole second, then use IDs to disambiguate.
            // A fresh count is useful only together with all earlier IDs.
            func checkOlderMatches(_ input: Input, head: Page) {
                let history = input.history
                func unresolved() { checkBeforeContinuing(history, from: head.next) }
                // With no older witness include the head in the dated query.
                // A second empty search cannot validate an index that just
                // missed the original message.
                let edge = unconfirmedTopicIds.isEmpty ? head.dates.first : head.dates.last
                guard let stamp = edge ?? nil, stamp > 0, stamp < Int32.max,
                      head.next > 1, let through,
                      unconfirmedTopicIds.isDisjoint(with: rejectedTopicIds) else { unresolved(); return }
                let budget = min(64, 6 + unconfirmedTopicIds.count / 100)
                let upper = min(through, head.next - 1)
                // When the only witness is in the head, check the actual
                // anchor through the same eligibility filters as older hits.
                // It already belongs to the snapshot and to the topic page.
                let overlapAnchor = unconfirmedTopicIds.isEmpty && anchor.id <= through && pending.contains(anchor) ? anchor.id : nil
                var requests = 0
                var covered = Set<Int32>()
                var matches = Set<MessageId>()
                func read(before: Int32, after: Int32 = 0, cursor: Int32 = 0, count: Int? = nil, seen: Int = 0) {
                    guard !cancelled.with({ $0 }) else { return }
                    guard requests < budget else { unresolved(); return }
                    requests += 1
                    let range = SearchRange(minId: 0, maxId: 0, minDate: after, maxDate: before)
                    let result = page(account: account, input: input, offset: cursor, chatId: chatId, authorId: authorId,
                                      threadId: threadId, through: upper, range: range, overlapAnchor: overlapAnchor, olderOnly: true,
                                      deferCaching: rejectedTopicIds)
                    active.set((result |> deliverOn(queue)).start(next: { batch in
                        guard let batch else { finish(nil, .search); return }
                        // Preserve negative observations even on an uncounted
                        // parent window. Only getReplies can resolve an ID
                        // observed on both sides of the eligibility filter.
                        let missing = exclusions(batch.wire, matching: Set(batch.ids), below: head.next)
                        var conflict = !unconfirmedTopicIds.isDisjoint(with: missing)
                        for id in batch.ids where id.id < head.next {
                            unconfirmedTopicIds.insert(id.id)
                            if rejectedTopicIds.contains(id.id) { conflict = true }
                        }
                        guard !conflict else { unresolved(); return }
                        rejectedTopicIds.formUnion(missing)
                        guard batch.wire.count == batch.dates.count,
                              batch.dates.allSatisfy({ date in
                                  guard let date else { return false }
                                  return date > 0 && date >= after && date <= before
                              }),
                              batch.wire.allSatisfy({ $0 < head.next || head.wire.contains($0) }) else {
                            unresolved()
                            return
                        }
                        // Only split an uncounted window. A precise count,
                        // including the 10,000 cap, is a lower bound. It may
                        // exceed the entire budget, and smaller child counts
                        // must never silently replace it.
                        if cursor == 0, after == 0, batch.exactTotal == nil {
                            guard let oldest = batch.dates.last ?? nil, oldest > 1, oldest < before else {
                                unresolved()
                                return
                            }
                            queue.justDispatch { read(before: before, after: oldest - 1) }
                            return
                        }
                        let loaded = seen + batch.wire.count
                        guard let total = count ?? batch.exactTotal, total < 10_000, total >= loaded,
                              batch.exactTotal == total, loaded == total || !batch.wire.isEmpty,
                              total - loaded <= (budget - requests) * 100 else { unresolved(); return }
                        covered.formUnion(batch.wire)
                        for id in batch.wire {
                            matches.remove(MessageId(peerId: chatId, namespace: anchor.namespace, id: id))
                        }
                        matches.formUnion(batch.ids)
                        let overlap = overlapAnchor != nil && matches.contains(anchor) ? 1 : 0
                        progress?(.checkingSender(pending.count + matches.count - overlap))
                        if loaded < total {
                            queue.justDispatch { read(before: before, after: after, cursor: batch.next, count: total, seen: loaded) }
                        } else if after > 0 {
                            queue.justDispatch { read(before: after + 1) }
                        } else {
                            // A row that changed author or topic, expired or
                            // became a service message is not a second match.
                            // Only the topic history can resolve that conflict.
                            guard unconfirmedTopicIds.allSatisfy({ id in
                                      matches.contains(MessageId(peerId: chatId, namespace: anchor.namespace, id: id))
                                  }),
                                  !matches.isEmpty, overlapAnchor == nil || matches.contains(anchor),
                                  matches.contains(anchor) || pending.contains(anchor) else { unresolved(); return }
                            if let expected, covered.lazy.filter({ $0 < head.next }).count + head.wire.count > expected {
                                unresolved()
                                return
                            }
                            pending.formUnion(matches)
                            rejectedTopicIds.removeAll()
                            topicProof = (history, head.next, head.ids)
                            queue.justDispatch { scan(scanStart, localUpper: input.localUpper) }
                        }
                    }))
                }
                progress?(.checkingSender(pending.count))
                read(before: stamp + 1)
            }
            func load(_ input: Input, _ offset: Int32, recoverWith sender: Input? = nil) {
                guard !cancelled.with({ $0 }) else { return }
                let signal = page(account: account, input: input, offset: offset, chatId: chatId, authorId: authorId, threadId: threadId, through: through, deferCaching: input.author == nil ? [] : rejectedTopicIds)
                active.set((signal |> deliverOn(queue)).start(next: { result in
                    guard let page = result else { finish(nil); return }
                    if input.author == nil && input.forumTopic != nil {
                        // No later page can recover a skipped ID at or above
                        // this cursor. An expired row still has a wire ID.
                        if allowedLongHistory {
                            for id in page.wire {
                                guard let required = remainingHistoryIds.last else { break }
                                guard id >= required else { finish(nil, .topicMismatch); return }
                                if id == required { remainingHistoryIds.removeLast() }
                            }
                        } else {
                            // At most five automatic history pages. The set
                            // is still needed for a bounded sender retry.
                            historyPrefix.formUnion(page.wire)
                            unconfirmedTopicIds.subtract(page.wire)
                            if page.next > 0, unconfirmedTopicIds.contains(where: { $0 >= page.next }) {
                                finish(nil, .topicMismatch)
                                return
                            }
                        }
                    }
                    if offset == 0 {
                        firstPage = page.wire
                        beganInexact = page.exactTotal == nil
                        // Keep the original snapshot across retries. A short
                        // approximate search may not contain the newest match.
                        if through == nil, page.exactTotal != nil || input.author == nil || chatId.namespace == Namespaces.Peer.CloudUser || page.wire.count == 100 {
                            through = firstPage.first
                        }
                    }
                    let senderSearch = input.author != nil && chatId.namespace != Namespaces.Peer.CloudUser
                    let switchToDates = senderSearch && received >= 5_000 &&
                        (page.exactTotal == 10_000 || page.wire.isEmpty || (page.exactTotal.map { $0 < (expected ?? 0) + growth } ?? false))
                    guard agreesWithTopic(input, page, probe: switchToDates) else { return }
                    if switchToDates {
                        datedMinimum = page.exactTotal ?? 0
                        queue.justDispatch { loadDates(input) }
                        return
                    }
                    // A terminal page can describe only its own empty slice.
                    // Keep the exact count already witnessed on the last full page.
                    if page.wire.isEmpty, page.exactTotal == 0, expected == received, beganInexact {
                        if growth > 0 {
                            queue.justDispatch { checkHead(input, received) }
                        } else {
                            verify(input)
                        }
                        return
                    }
                    if page.wire.isEmpty, expected == nil, !uncheckedIds.isEmpty,
                       (page.exactTotal ?? 0) < received {
                        queue.justDispatch { checkRange(input, start: 0) }
                        return
                    }
                    if let total = page.exactTotal {
                        let initial = expected ?? total
                        guard total >= initial + growth else { inconclusive(input, page: page, retry: true); return }
                        expected = initial
                        growth = total - initial
                    } else if senderSearch && expected == nil {
                        // Even a short tail can precede a precise terminal count.
                        // Keep advancing the sender cursor after a full first page.
                        // No unverified empty result can complete the selection.
                        if offset == 0 && page.wire.count < 100 {
                            restartFromHistory(input, after: page)
                            return
                        }
                    }
                    if senderSearch {
                        uncheckedIds.append(contentsOf: page.wire)
                        uncheckedDates.append(contentsOf: page.dates)
                    }
                    received += page.wire.count
                    acceptCandidates(page)
                    if input.author == nil && input.forumTopic != nil {
                        checkingTopic = true
                        if page.wire.contains(anchor.id), !pending.contains(anchor) {
                            finish(nil, .missingAnchor)
                            return
                        }
                        historyPages += 1
                        if !page.wire.isEmpty {
                            progress?(.checkingTopic(received))
                        }
                        // Short server pages must not turn a small total into
                        // an unbounded series of automatic requests either.
                        if page.next > 0, received != expected, !allowedLongHistory,
                           (expected ?? Int.max) > 500 || historyPages >= 5 {
                            if let sender, offset == 0 {
                                queue.justDispatch { checkOlderMatches(sender, head: page) }
                            } else {
                                checkBeforeContinuing(input, from: page.next)
                            }
                            return
                        }
                    } else {
                        reportProgress()
                    }
                    // Even an accurate large total can have a cursor capped at
                    // 10,000. Split on the first sample instead of replaying the
                    // first 100 pages when that cursor later returns empty.
                    let largeHead = offset == 0 && (expected ?? 0) > 10_000
                        && page.dates.count == 100 && page.dates.allSatisfy { ($0 ?? 0) > 1 }
                    if senderSearch && ((received >= 5_000 && expected == nil) || expected == 10_000 || largeHead) {
                        queue.justDispatch { loadDates(input, sample: offset == 0 ? page : nil) }
                    } else if expected == nil, uncheckedIds.count == 200, let top = uncheckedIds.first, page.next > 1 {
                        // Estimate a 2,000-message interval from the seed. Always
                        // set an actual lower bound for the initial window.
                        let span = min(Int64(top) - 1, 10 * (Int64(top - page.next) + 1))
                        queue.justDispatch { loadWindow(input, upper: 0, span: span) }
                    } else if let expected, received == expected {
                        if beganInexact, page.wire.count == 100, page.next > 1 {
                            // A rounded count turning exact on a full page must
                            // not truncate a previously inexact sender search.
                            queue.justDispatch { load(input, page.next) }
                        } else if growth > 0 {
                            queue.justDispatch { checkHead(input, expected) }
                        } else {
                            verify(input)
                        }
                    } else if page.next == 0, let expected, received > 0, received < expected,
                              page.exactTotal != nil, input.author != nil, chatId.namespace != Namespaces.Peer.CloudUser {
                        // The first precise count can arrive after new messages.
                        // Prove the difference against the original head.
                        growth += expected - received
                        queue.justDispatch { checkHead(input, received) }
                    } else if page.next == 0 || (expected.map { received > $0 } ?? false) {
                        // An empty approximate page or a short result is not proof.
                        inconclusive(input, page: page, retry: true)
                    } else {
                        queue.justDispatch { load(input, page.next) }
                    }
                }))
            }
            let input = account.postbox.transaction { transaction -> (Source, Bool)? in
                guard owned(transaction, by: account), let message = transaction.getMessage(anchor),
                      isRetained(message) == retainedOnly,
                      sender(of: message, accountPeerId: account.peerId) == authorId, isSelectable(message),
                      threadId == nil || threadId == message.threadId else { return nil }
                guard let localUpper = transaction.messageIdsInRange(peerId: chatId, namespace: anchor.namespace,
                    range: 1 ... Int32.max, limit: 1, fromUpperBound: true).first?.id, localUpper >= anchor.id else { return nil }
                // A checked sequential read is cheaper than a key lookup per
                // message for a dense topic. Use locally accumulated counts
                // only as a cost hint, never for scope, paging or completion.
                var indexed = threadId != nil
                if let threadId,
                   let topic = transaction.getMessageTagSummary(peerId: chatId, threadId: threadId, tagMask: [], namespace: anchor.namespace, customTag: nil),
                   let all = transaction.getMessageTagSummary(peerId: chatId, threadId: nil, tagMask: [], namespace: anchor.namespace, customTag: nil),
                   topic.range.maxId == 0, all.range.maxId == 0, topic.count > 0, topic.count <= all.count,
                   Int64(topic.count) * 4 >= Int64(all.count) * 3 {
                    indexed = false
                }
                if retainedOnly {
                    guard message.isVisibleInJerkgramHistory(showDeleted: showDeleted) else { return nil }
                    return (.retained(localUpper), indexed)
                }
                guard let peer = transaction.getPeer(chatId), let chat = apiInputPeerOrSelf(peer, accountPeerId: account.peerId),
                      let author = transaction.getPeer(authorId) else { return nil }
                let topic = chatId.namespace == Namespaces.Peer.CloudChannel && peer.isForum && !peer.isMonoForum
                    ? threadId.flatMap { Int32(exactly: $0) }.flatMap { $0 > 0 ? $0 : nil } : nil
                return (.cloud(Input(chat: chat, author: apiInputPeerOrSelf(author, accountPeerId: account.peerId),
                                    forum: peer.isForumOrMonoForum, forumTopic: topic, localUpper: localUpper, onFloodWait: { text in
                    // Report only a wait actually supplied by the transport.
                    // MTProto still owns the delay and its cancellation.
                    guard text.hasPrefix("FLOOD_WAIT_") || text.hasPrefix("FLOOD_PREMIUM_WAIT_"),
                          let suffix = text.split(separator: "_").last, let seconds = Int32(suffix), seconds > 0 else { return }
                    queue.justDispatch {
                        if !cancelled.with({ $0 }) { progress?(.floodWait(Int(seconds))) }
                    }
                })), indexed)
            }
            queue.justDispatch {
                guard !cancelled.with({ $0 }) else { return }
                active.set((input |> deliverOn(queue)).start(next: { value in
                    guard let (value, indexed) = value else { finish(nil); return }
                    useThreadIndex = indexed
                    switch value {
                    case let .retained(localUpper):
                        queue.justDispatch { scan(scanStart, localUpper: localUpper) }
                    case let .cloud(input):
                        queue.justDispatch { load(input, 0) }
                    }
                }))
            }
            return ActionDisposable {
                let _ = cancelled.swap(true)
                observer.dispose()
                active.dispose()
            }
        }
    }
}
