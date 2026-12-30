import Foundation
import Postbox
import SwiftSignalKit

public extension MessageReaction.Reaction {
    var localTagSymbol: String? {
        switch self {
        case let .builtin(symbol): return symbol
        case let .custom(id): return id == 0 ? nil : LocalSavedTag.customSymbol(id)
        case .stars: return nil
        }
    }

    static func localTagReaction(_ symbol: String) -> MessageReaction.Reaction {
        if let id = LocalSavedTag.customId(symbol) { return .custom(id) }
        return .builtin(symbol)
    }

    var localTagFileId: MediaId? {
        guard case let .custom(id) = self else { return nil }
        return MediaId(namespace: Namespaces.Media.CloudFile, id: id)
    }
}

public struct LocalSavedTagsSelectionSummary {
    public let selectedCount: Int
    public let assignedCounts: [String: Int]
}
public struct LocalSavedTagsContentRow {
    public let entry: LocalSavedTagMessage
    // nil means unavailable; the indexed entry remains selectable and retryable.
    public let message: Message?
}
public struct LocalSavedTagsContentPage {
    public let page: LocalSavedTagsPage
    public let rows: [LocalSavedTagsContentRow]
    public let windows: [[LocalSavedTagsContentRow]]
    // Cursors for the OUTER retained window boundaries; page is the most
    // recent request and may no longer describe both boundaries after reversal.
    public let earlier: LocalSavedTagsCursor?
    public let later: LocalSavedTagsCursor?
}
public enum LocalSavedTagsPageEvent {
    case progress
    case result(LocalSavedTagsContentPage)
    case failure(LocalSavedTagsError)
}

// One serial delivery domain is shared by the service and every provider.
// Invalidation is a synchronous fence against publication. A callback may
// reenter inline; it must never synchronously wait for teardown on another
// thread. No external callback executes under a state lock.
final class LocalSavedTagsDelivery {
    private let queue = DispatchQueue(label: "LocalSavedTagsService.delivery")
    private let key = DispatchSpecificKey<UInt8>()
    init() { self.queue.setSpecific(key: self.key, value: 1) }
    func sync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: self.key) != nil { return body() }
        return self.queue.sync(execute: body)
    }
    func async(_ body: @escaping () -> Void) { self.queue.async(execute: DispatchWorkItem(block: body)) }
}

// Create only for an active Saved Messages surface. Cold operations run on
// Postbox's queue; all publication is serialized on this private service queue.
public final class LocalSavedTagsService {
    public typealias Tag = LocalSavedTag
    public typealias Failure = LocalSavedTagsError
    public typealias Cursor = LocalSavedTagsCursor
    public typealias Direction = LocalSavedTagsDirection

    public let accountId: AccountRecordId
    public let testingEnvironment: Bool
    public let selfPeerId: PeerId
    fileprivate let account: Account
    fileprivate let delivery = LocalSavedTagsDelivery()
    private var generation: UInt64 = 0
    private var disposed = false
    private var subscriptions: [UUID: MetaDisposable] = [:]

    public init(account: Account) {
        self.account = account
        self.accountId = account.id
        self.testingEnvironment = account.testingEnvironment
        self.selfPeerId = account.peerId
    }
    deinit { self.dispose() }
    public func dispose() {
        let subscriptions: [MetaDisposable] = self.delivery.sync {
            self.disposed = true
            self.generation &+= 1
            let subscriptions = Array(self.subscriptions.values)
            self.subscriptions.removeAll()
            return subscriptions
        }
        for disposable in subscriptions { disposable.dispose() }
    }
    // Explicit service generation plus subscriber cancellation reject delayed
    // Postbox/network completions even when the underlying work already began.
    fileprivate func bind<T>(_ signal: Signal<T, NoError>) -> Signal<T, NoError> {
        return Signal { subscriber in
            let id = UUID()
            let policyGeneration = self.account.jerkgramOptions.tagsGeneration
            let disposable = MetaDisposable()
            let generation: UInt64? = self.delivery.sync {
                guard !self.disposed else { return nil }
                self.subscriptions[id] = disposable
                return self.generation
            }
            guard let generation = generation else {
                subscriber.putCompletion()
                return EmptyDisposable
            }
            disposable.set(signal.start(next: { value in
                self.delivery.async {
                    guard !self.disposed && self.generation == generation && self.subscriptions[id] != nil,
                        self.account.jerkgramOptions.tagsGeneration == policyGeneration else { return }
                    subscriber.putNext(value)
                }
            }, completed: {
                self.delivery.async {
                    guard !self.disposed && self.generation == generation && self.subscriptions.removeValue(forKey: id) != nil else { return }
                    subscriber.putCompletion()
                }
            }))
            return ActionDisposable {
                self.delivery.sync { _ = self.subscriptions.removeValue(forKey: id) }
                disposable.dispose()
            }
        }
    }
    fileprivate func transaction<T>(_ body: @escaping (Transaction) -> Result<T, LocalSavedTagsError>) -> Signal<Result<T, LocalSavedTagsError>, NoError> {
        return self.bind(self.account.postbox.transaction { transaction in
            let active = self.delivery.sync { !self.disposed }
            guard active, transaction.getPeer(self.selfPeerId)?.isPremium == false, self.account.jerkgramOptions.localFeature(.savedTags) else { return .failure(.unavailable) }
            guard let state = transaction.getState() as? AuthorizedAccountState,
                  state.peerId == self.selfPeerId, state.isTestingEnvironment == self.testingEnvironment else { return .failure(.wrongAccount) }
            return body(transaction)
        })
    }
    public func catalogue() -> Signal<Result<LocalSavedTagsCatalogue, LocalSavedTagsError>, NoError> {
        return self.transaction { $0.localSavedTagsCatalogue(selfPeerId: self.selfPeerId) }
    }
    public func pickerTagStats(updates: Bool = false) -> Signal<[MessageReaction.Reaction: Int], NoError> {
        let source = updates ? self.catalogueUpdates() : self.catalogue()
        let stats = source |> map { result -> [MessageReaction.Reaction: Int] in
            guard case let .success(catalogue) = result else { return [:] }
            var counts: [MessageReaction.Reaction: Int] = [:]
            for (symbol, count) in catalogue.pickerSymbols {
                counts[.localTagReaction(symbol)] = count
            }
            return counts
        }
        if updates { return stats |> distinctUntilChanged }
        // bind may reject a late result on an account policy change. Let
        // the transient menu finish even when the catalogue became stale.
        return stats |> then(.single([:])) |> take(1)
    }

    private var localAccount: Signal<Bool, NoError> {
        return self.account.postbox.peerView(id: self.selfPeerId)
        |> map { view in view.peers[view.peerId]?.isPremium == false }
        |> distinctUntilChanged
    }
    public func catalogueUpdates() -> Signal<Result<LocalSavedTagsCatalogue, LocalSavedTagsError>, NoError> {
        // Existing scalar preferences view is subscribed only by this cold signal.
        let policy = self.account.jerkgramOptions.changes
        |> map { $0.contains(.savedTags) && $0.contains(.localPremium) }
        |> distinctUntilChanged
        return combineLatest(policy, self.localAccount)
        |> mapToSignal { enabled, local -> Signal<Result<LocalSavedTagsCatalogue, LocalSavedTagsError>, NoError> in
            guard enabled && local else { return .single(.failure(.unavailable)) }
            return self.account.postbox.preferencesView(keys: [localSavedTagsRevisionKey()])
            |> map { $0.values[localSavedTagsRevisionKey()] }
            |> distinctUntilChanged
            |> mapToSignal { _ in self.catalogue() }
        }
    }

    // Only the checked Postbox path is allowed to publish a successful edit.
    // A late refusal rolls back every index and the scalar view revision.
    private func edit<T>(_ edit: LocalSavedTagsEdit, generation requested: UInt64? = nil, expected: (id: String, name: String)? = nil, transform: @escaping (LocalSavedTag?, Int64) -> T?) -> Signal<Result<T, LocalSavedTagsError>, NoError> {
        return self.bind(deferred {
            let failure = Atomic<LocalSavedTagsError>(value: .unavailable)
            let cancelled = Atomic(value: false)
            let options = self.account.jerkgramOptions
            let generation = requested ?? options.tagsGeneration
            let allowed = { !cancelled.with { $0 } && options.permitsSavedTags(generation) }
            return self.account.postbox.personalImport(allowed: allowed) { transaction -> T? in
                guard let auth = transaction.getState() as? AuthorizedAccountState, auth.peerId == self.selfPeerId,
                      auth.isTestingEnvironment == self.testingEnvironment else {
                    _ = failure.swap(.wrongAccount)
                    return nil
                }
                guard transaction.getPeer(self.selfPeerId)?.isPremium == false else { return nil }
                do {
                    let result = try transaction.editLocalSavedTags(owner: self.selfPeerId, edit: edit, expected: expected, excluding: isPersonalTagPlaceholder, allowed: allowed)
                    return transform(result.0, result.1)
                } catch let error as LocalSavedTagsError {
                    _ = failure.swap(error)
                } catch {
                    _ = failure.swap(.corruptStore)
                }
                return nil
            }
            |> map { result -> Result<T, LocalSavedTagsError> in
                guard let value = result else { return .failure(failure.with { $0 }) }
                return .success(value)
            }
            |> afterDisposed { _ = cancelled.swap(true) }
        })
    }

    public func tags(messageId: MessageId) -> Signal<Result<[String], LocalSavedTagsError>, NoError> {
        guard _internal_localSavedTagsEligible(messageId, selfPeerId: self.selfPeerId) else { return .single(.failure(.invalidMessage)) }
        return self.transaction { $0.localSavedTagsForMessages(selfPeerId: self.selfPeerId, ids: [messageId.id]).map { $0[messageId.id] ?? [] } }
    }
    public func create(name: String) -> Signal<Result<LocalSavedTag, LocalSavedTagsError>, NoError> {
        return self.edit(.create(name)) { tag, _ in tag }
    }
    public func rename(tagId: String, name: String) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        return self.edit(.rename(tagId, name)) { _, revision in revision }
    }
    public func rename(tagId: String, name: String, expectedName: String, generation: UInt64) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        return self.edit(.rename(tagId, name), generation: generation, expected: (tagId, expectedName)) { _, revision in revision }
    }

    public func migrateReaction(tagId: String, expectedName: String, to symbol: String, generation: UInt64) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        guard LocalSavedTag.reactionPrefix(symbol) == symbol else { return .single(.failure(.invalidTag)) }
        let title = LocalSavedTag.title(expectedName)
        // Reject an overlong title through the normal checked codec. Never
        // discard the tail of a user's label or replace its UUID.
        return self.rename(tagId: tagId, name: title.isEmpty ? symbol : symbol + " " + title,
                           expectedName: expectedName, generation: generation)
    }

    public func delete(tagId: String) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        return self.edit(.delete(tagId)) { _, revision in revision }
    }
    public func create(name: String, assigning ids: [MessageId]) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        return self.edit(.createAssigned(name, ids)) { _, revision in revision }
    }

    public func assignEmoji(_ emoji: String, messageIds: [MessageId], toggle: Bool, generation: UInt64, tagId: String?) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        return self.edit(.reaction(emoji, tagId, messageIds, toggle), generation: generation) { _, revision in revision }
    }

    private func selection(_ ids: Set<Int32>, in tx: Transaction) throws -> LocalSavedTagsSelectionSummary {
        let links = try tx.localSavedTagsForMessages(selfPeerId: self.selfPeerId, ids: ids).get()
        var counts: [String: Int] = [:]
        for list in links.values {
            for tag in list { counts[tag, default: 0] += 1 }
        }
        return LocalSavedTagsSelectionSummary(selectedCount: ids.count, assignedCounts: counts)
    }

    public func selectionSummary(messageIds: [MessageId]) -> Signal<Result<LocalSavedTagsSelectionSummary, LocalSavedTagsError>, NoError> {
        guard messageIds.count <= 1000 else { return .single(.failure(.batchLimit)) }
        guard messageIds.allSatisfy({ _internal_localSavedTagsEligible($0, selfPeerId: self.selfPeerId) }) else { return .single(.failure(.invalidMessage)) }
        let ids = Set(messageIds.map(\.id))
        return self.transaction { tx in
            do { return .success(try self.selection(ids, in: tx)) }
            catch { return .failure(error as? LocalSavedTagsError ?? .corruptStore) }
        }
    }

    public typealias Selection = (LocalSavedTagsCatalogue, LocalSavedTagsSelectionSummary)

    public func selectionWithCatalogue(_ ids: [MessageId]) -> Signal<Result<Selection, LocalSavedTagsError>, NoError> {
        guard ids.count <= 1000 else { return .single(.failure(.batchLimit)) }
        guard !ids.isEmpty, ids.allSatisfy({ _internal_localSavedTagsEligible($0, selfPeerId: self.selfPeerId) }) else { return .single(.failure(.invalidMessage)) }
        return self.transaction { tx in
            do {
                let catalogue = try tx.localSavedTagsCatalogue(selfPeerId: self.selfPeerId).get()
                return .success((catalogue, try self.selection(Set(ids.map(\.id)), in: tx)))
            } catch { return .failure(error as? LocalSavedTagsError ?? .corruptStore) }
        }
    }

    public func selectedEmoji(messageIds: [MessageId]) -> Signal<Set<String>, NoError> {
        return self.selectionWithCatalogue(messageIds) |> map { result -> Set<String> in
            guard case let .success((catalogue, summary)) = result else { return [] }
            return Set(catalogue.tags.compactMap { tag -> String? in
                guard summary.assignedCounts[tag.id] == summary.selectedCount,
                      let symbol = LocalSavedTag.reactionPrefix(tag.name) else { return nil }
                return symbol
            })
        }
    }

    // Only the active Saved Messages window observes the revision. Postbox
    // returns all edges in one batch, never one catalogue read per bubble.
    public func visibleTags(ids: [MessageId]) -> Signal<SavedMessageTags?, NoError> {
        let key = localSavedTagsRevisionKey()
        let revision = self.account.postbox.preferencesView(keys: [key])
        |> map { $0.values[key] }
        |> distinctUntilChanged
        return combineLatest(self.localAccount, revision)
        |> mapToSignal { local, _ -> Signal<SavedMessageTags?, NoError> in
            guard local else { return .single(nil) }
            let snapshot: Signal<Result<SavedMessageTags, LocalSavedTagsError>, NoError> = self.transaction { tx in
                guard case let .success(catalogue) = tx.localSavedTagsCatalogue(selfPeerId: self.selfPeerId) else { return .failure(.corruptStore) }
                var byId: [String: MessageReaction.Reaction] = [:]
                var tags: [SavedMessageTags.Tag] = []
                let keys = catalogue.tags.compactMap { LocalSavedTag.reactionKey($0.name) }
                let occurrences = Dictionary(grouping: keys, by: { $0 }).mapValues { $0.count }
                for tag in catalogue.tags {
                    guard let key = LocalSavedTag.reactionKey(tag.name),
                          let symbol = LocalSavedTag.reactionPrefix(tag.name) else { continue }
                    let emoji = MessageReaction.Reaction.localTagReaction(symbol)
                    byId[tag.id] = emoji
                    guard occurrences[key] == 1 else { continue }
                    let title = LocalSavedTag.title(tag.name)
                    tags.append(SavedMessageTags.Tag(reaction: emoji, title: title.isEmpty ? nil : title, count: Int(tag.count)))
                }
                let result = SavedMessageTags(hash: catalogue.revision, tags: tags)
                var window: [MessageId: [MessageReaction.Reaction]] = [:]
                if !byId.isEmpty {
                    let eligible = ids.filter { _internal_localSavedTagsEligible($0, selfPeerId: self.selfPeerId) }
                    for start in stride(from: 0, to: eligible.count, by: 1000) {
                        let group = eligible[start..<min(start + 1000, eligible.count)]
                        guard case let .success(links) = tx.localSavedTagsForMessages(selfPeerId: self.selfPeerId, ids: Set(group.map(\.id))) else { return .failure(.corruptStore) }
                        for id in group {
                            guard let keys = links[id.id], !keys.isEmpty else { continue }
                            var values: [MessageReaction.Reaction] = []
                            for key in keys {
                                if let value = byId[key], !values.contains(value) { values.append(value) }
                            }
                            if !values.isEmpty { window[id] = values }
                        }
                    }
                }
                result.localWindow = window
                return .success(result)
            }
            return snapshot |> map { try? $0.get() }
        }
    }
    public func set(tagId: String, messageIds: [MessageId], assigned: Bool, generation: UInt64? = nil, expectedName: String? = nil) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        return self.edit(.assign(tagId, messageIds, assigned), generation: generation, expected: expectedName.map { (tagId, $0) }) { _, revision in revision }
    }
    public func remove(tagId: String, entries: [LocalSavedTagMessage]) -> Signal<Result<Int64, LocalSavedTagsError>, NoError> {
        return self.set(tagId: tagId, messageIds: entries.map(\.id), assigned: false)
    }
    public func makePageProvider(tagId: String) -> LocalSavedTagsPageProvider {
        return LocalSavedTagsPageProvider(service: self, tagId: tagId)
    }
    fileprivate func page(tagId: String, cursor: LocalSavedTagsCursor?, direction: LocalSavedTagsDirection) -> Signal<LocalSavedTagsPageEvent, NoError> {
        return self.transaction { transaction in
            _internal_localSavedTagsPage(transaction: transaction, selfPeerId: self.selfPeerId, tagId: tagId, cursor: cursor, direction: direction)
        }
        |> mapToSignal { result -> Signal<LocalSavedTagsPageEvent, NoError> in
            switch result {
            case let .failure(error): return .single(.failure(error))
            case let .success((page, cached)):
                let cachedIds = Set(cached.map { $0.id })
                let missing = page.messages.map { $0.id }.filter { !cachedIds.contains($0) }
                let load: Signal<GetMessagesResult, NoError>
                // The ordinary loader indexes messageIds[0]. Empty pages and fully
                // cached pages MUST bypass it, including an empty tag catalogue.
                guard !missing.isEmpty else { return self.finish(page: page) }
                load = _internal_getMessagesLoadIfNecessary(missing, postbox: self.account.postbox, network: self.account.network, accountPeerId: self.selfPeerId)
                |> `catch` { _ -> Signal<GetMessagesResult, NoError> in .single(.result([])) }
                return load |> mapToSignal { result -> Signal<LocalSavedTagsPageEvent, NoError> in
                    switch result {
                    case .progress: return .single(.progress)
                    case .result: return self.finish(page: page)
                    }
                }
            }
        }
    }
    private func finish(page: LocalSavedTagsPage) -> Signal<LocalSavedTagsPageEvent, NoError> {
        return self.transaction { transaction -> Result<[LocalSavedTagsContentRow], LocalSavedTagsError> in
            guard case let .success(catalogue) = transaction.localSavedTagsCatalogue(selfPeerId: self.selfPeerId),
                  catalogue.revision == page.revision else { return .failure(.invalidPage) }
            return .success(page.messages.map { entry in
                var message = transaction.getMessage(entry.id)
                if message?.media.contains(where: isPersonalTagPlaceholder) == true { message = nil }
                return LocalSavedTagsContentRow(entry: entry, message: message)
            })
        }
        |> mapToSignal { result -> Signal<LocalSavedTagsPageEvent, NoError> in
            switch result {
            case let .failure(error): return .single(.failure(error))
            case let .success(rows):
                let changed = rows.compactMap { row -> MessageId? in
                    guard let message = row.message, row.entry.timestamp != message.timestamp || row.entry.threadId != message.threadId else { return nil }
                    return message.id
                }
                if !changed.isEmpty {
                    return self.edit(.refresh(changed)) { _, revision in revision }
                    |> map { result in
                        switch result {
                        case let .failure(error): return .failure(error)
                        case .success: return .failure(.invalidPage)
                        }
                    }
                }
                return .single(.result(LocalSavedTagsContentPage(page: page, rows: rows, windows: [], earlier: page.earlier, later: page.later)))
            }
        }
    }
}

public final class LocalSavedTagsPageProvider {
    private let service: LocalSavedTagsService
    public let tagId: String
    private var generation: UInt64 = 0
    private var disposed = false
    private var active: MetaDisposable?
    private var revision: Int64?
    private var windows: [[LocalSavedTagsContentRow]] = []
    private var windowPages: [LocalSavedTagsPage] = []
    fileprivate init(service: LocalSavedTagsService, tagId: String) { self.service = service; self.tagId = tagId }
    deinit { self.dispose() }
    public func reset() {
        let active: MetaDisposable? = self.service.delivery.sync {
            self.generation &+= 1
            let active = self.active; self.active = nil
            self.windows.removeAll(); self.windowPages.removeAll(); self.revision = nil
            return active
        }
        active?.dispose()
    }
    public func dispose() {
        self.service.delivery.sync {
            self.disposed = true
            self.reset()
        }
    }
    public func request(cursor: LocalSavedTagsCursor? = nil, direction: LocalSavedTagsDirection = .earlier) -> Signal<LocalSavedTagsPageEvent, NoError> {
        return Signal { subscriber in
            return self.service.delivery.sync { () -> Disposable in
                guard !self.disposed else { subscriber.putCompletion(); return EmptyDisposable }
                self.generation &+= 1
                let generation = self.generation
                let previous = self.active
                let active = MetaDisposable(); self.active = active
                let boundary = direction == .earlier ? self.windowPages.last?.earlier : self.windowPages.first?.later
                if cursor == nil || cursor != boundary {
                    self.windows.removeAll(); self.windowPages.removeAll(); self.revision = nil
                }
                previous?.dispose()
                active.set(self.service.bind(self.service.page(tagId: self.tagId, cursor: cursor, direction: direction)).start(next: { event in
                    self.service.delivery.sync {
                        guard !self.disposed && self.generation == generation else { return }
                        let output: LocalSavedTagsPageEvent
                        switch event {
                        case let .result(content):
                            if self.revision != content.page.revision { self.windows.removeAll(); self.windowPages.removeAll() }
                            self.revision = content.page.revision
                            let ids = Set(content.rows.map { $0.entry.id })
                            for index in self.windows.indices.reversed() where self.windows[index].contains(where: { ids.contains($0.entry.id) }) {
                                self.windows.remove(at: index); self.windowPages.remove(at: index)
                            }
                            if !content.rows.isEmpty {
                                if direction == .earlier {
                                    self.windows.append(content.rows); self.windowPages.append(content.page)
                                } else {
                                    self.windows.insert(content.rows, at: 0); self.windowPages.insert(content.page, at: 0)
                                }
                            }
                            while self.windows.count > 3 {
                                let index = direction == .earlier ? 0 : self.windows.count - 1
                                self.windows.remove(at: index); self.windowPages.remove(at: index)
                            }
                            output = .result(LocalSavedTagsContentPage(page: content.page, rows: content.rows, windows: self.windows, earlier: self.windowPages.isEmpty ? content.page.earlier : self.windowPages[self.windowPages.count - 1].earlier, later: self.windowPages.isEmpty ? content.page.later : self.windowPages[0].later))
                        case .failure(.invalidPage):
                            self.windows.removeAll(); self.windowPages.removeAll(); self.revision = nil
                            output = event
                        default: output = event
                        }
                        subscriber.putNext(output)
                    }
                }, completed: {
                    self.service.delivery.sync {
                        guard self.generation == generation && !self.disposed else { return }
                        self.active = nil
                        subscriber.putCompletion()
                    }
                }))
                return ActionDisposable {
                    self.service.delivery.sync {
                        if self.generation == generation { self.generation &+= 1; self.active = nil }
                    }
                    active.dispose()
                }
            }
        }
    }
}
