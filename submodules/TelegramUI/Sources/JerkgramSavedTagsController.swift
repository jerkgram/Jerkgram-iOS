import Foundation
import UIKit
import Display
import TelegramCore
import SwiftSignalKit
import TelegramPresentationData
import TelegramUIPreferences
import AccountContext
import ChatPresentationInterfaceState
import ItemListUI
import PresentationDataUtils
import AlertComponent
import SavedTagNameAlertController

// Shared feedback for the native tag picker and filtered history.
struct JerkgramSavedTagsStrings {
    let ru: Bool
    init(_ strings: PresentationStrings) { self.ru = strings.jerkgram.languageCode.hasPrefix("ru") }
    func text(_ en: String, _ ru: String) -> String { return self.ru ? ru : en }
    var title: String { return self.text("Local tags", "Локальные теги") }
    var query: String { return self.text("Text search within a local tag is unavailable. Choose Search in Saved Messages for ordinary search.", "Поиск по тексту внутри локального тега недоступен. Для обычного поиска выберите «Поиск» в Избранном.") }
    func error(_ error: LocalSavedTagsService.Failure) -> String {
        switch error {
        case .invalidName: return self.text("Use a nonempty name, up to 64 characters / 256 UTF-8 bytes, without control characters.", "Введите непустое имя: до 64 символов / 256 байт UTF-8, без управляющих символов.")
        case .duplicateName: return self.text("A tag with this name already exists.", "Тег с таким именем уже существует.")
        case .tagLimit: return self.text("Limit: 256 local tags per account.", "Лимит: 256 локальных тегов на аккаунт.")
        case .messageTagLimit: return self.text("Limit: 16 tags per message. The entire assignment was rejected.", "Лимит: 16 тегов на сообщение. Всё назначение отклонено.")
        case .membershipLimit: return self.text("Limit: 100,000 tag assignments per account. The entire assignment was rejected.", "Лимит: 100 000 назначений тегов на аккаунт. Всё назначение отклонено.")
        case .batchLimit: return self.text("Select at most 1,000 messages. Nothing was truncated or assigned.", "Выберите не более 1000 сообщений. Список не обрезан, теги не назначены.")
        case .invalidMessage: return self.text("Some selected messages are unavailable or are not current Saved cloud messages. The entire assignment was rejected.", "Часть выбранных сообщений недоступна или не является текущими облачными сообщениями Избранного. Всё назначение отклонено.")
        case .wrongAccount: return self.text("This account is no longer active. Reopen Local tags in the current account.", "Этот аккаунт больше не активен. Откройте локальные теги в текущем аккаунте.")
        case .invalidPage: return self.text("Tags changed while loading. Retry to restart the local filter.", "Теги изменились во время загрузки. Повторите, чтобы начать фильтр заново.")
        case .invalidTag, .tagNotFound: return self.text("This tag no longer exists. Choose another tag.", "Этот тег больше не существует. Выберите другой.")
        case .corruptStore: return self.text("Local tags could not be read safely. No changes were applied.", "Не удалось безопасно прочитать локальные теги. Изменения не внесены.")
        case .unavailable: return self.text("Local tags are unavailable. Retry or reopen this screen.", "Локальные теги недоступны. Повторите или откройте этот экран заново.")
        }
    }
}

// On a return to the same tag the request generation still has to match.
func jerkgramClearingLocalSavedTagsFilter(_ filter: ChatPresentationInterfaceState.HistoryFilter?, expectedId: String?, generation: UInt64, expectedGeneration: UInt64) -> ChatPresentationInterfaceState.HistoryFilter? {
    guard generation == expectedGeneration, let expectedId, filter?.localSavedTagId == expectedId else { return filter }
    return nil
}

// Clear the history override synchronously before replaying a jump. The later
// interface-state callback is idempotent and cannot restore the previous anchor.
func jerkgramResolveLocalSavedTagsNavigation(clearHistory: () -> Void, replayLocation: () -> Void, notifyFilterCleared: () -> Void) {
    clearHistory()
    replayLocation()
    notifyFilterCleared()
}

// Owned by the existing Saved history node. The accepted indexed provider owns
// the 45-row requests / three-window bound. No chat scan or cloud tag API.
final class JerkgramLocalSavedTagsHistory {
    let tagId: String
    private let context: AccountContext
    private let service: LocalSavedTagsService
    private let provider: LocalSavedTagsPageProvider
    private struct PageRequest {
        let cursor: LocalSavedTagsService.Cursor?
        let direction: LocalSavedTagsService.Direction
    }
    private let messageDisposable = MetaDisposable()
    private var messageGeneration: UInt64 = 0
    private var observedIds = Set<EngineMessage.Id>()
    private var observedMessages: [EngineMessage.Id: EngineRawMessage] = [:]
    // Only retained indexed memberships own retry metadata (at most135 IDs).
    private var rowRequests: [EngineMessage.Id: PageRequest] = [:]
    private var lastRequest = PageRequest(cursor: nil, direction: .earlier)
    private var failedRequest: PageRequest?
    private var unavailableRequest: PageRequest?
    private let requestDisposable = MetaDisposable()
    private let catalogueDisposable = MetaDisposable()
    private let accountDisposable = MetaDisposable()
    private let views = Promise<(EngineRawMessageHistoryView, EngineViewUpdateType)>()
    private var generation: UInt64 = 0
    private var disposed = false
    private var loading = false
    private var content: LocalSavedTagsContentPage?
    private var revision: Int64?
    private var first = true
    private var cleared: () -> Void
    var status: ((String) -> Void)?
    private var strings: JerkgramSavedTagsStrings {
        return JerkgramSavedTagsStrings(self.context.sharedContext.currentPresentationData.with { $0.strings })
    }

    init(context: AccountContext, tagId: String, cleared: @escaping () -> Void) {
        self.context = context
        self.tagId = tagId
        self.cleared = cleared
        self.service = LocalSavedTagsService(account: context.account)
        self.provider = self.service.makePageProvider(tagId: tagId)
        self.publish(loading: true)
        self.accountDisposable.set((context.sharedContext.activeAccountContexts |> deliverOnMainQueue).start(next: { [weak self] value in
            guard let self, !self.disposed else { return }
            guard let primary = value.primary, primary.account.id == context.account.id,
                primary.account.peerId == context.account.peerId,
                primary.account.testingEnvironment == context.account.testingEnvironment else {
                self.dispose(); DispatchQueue.main.async { [weak self] in self?.cleared() }; return
            }
        }))
        self.catalogueDisposable.set((self.service.catalogueUpdates() |> deliverOnMainQueue).start(next: { [weak self] result in
            guard let self, !self.disposed else { return }
            switch result {
            case let .success(catalogue):
                guard catalogue.tags.contains(where: { $0.id == self.tagId }) else {
                    self.dispose(); DispatchQueue.main.async { [weak self] in self?.cleared() }; return
                }
                guard self.revision != catalogue.revision else { return }
                self.revision = catalogue.revision
                self.requestDisposable.set(nil)
                self.generation &+= 1
                self.provider.reset(); self.content = nil; self.loading = false
                self.resetRetainedMessages()
                self.rowRequests.removeAll(); self.failedRequest = nil; self.unavailableRequest = nil
                self.request(cursor: nil, direction: .earlier)
            case .failure:
                if !self.context.account.jerkgramOptions.localFeature(.savedTags) {
                    self.dispose(); DispatchQueue.main.async { [weak self] in self?.cleared() }; return
                }
                self.status?(self.strings.text("Local tags unavailable. Clear the filter and retry.", "Локальные теги недоступны. Сбросьте фильтр и повторите."))
            }
        }))
    }
    deinit { self.dispose() }
    func dispose() {
        guard !self.disposed else { return }
        self.disposed = true; self.generation &+= 1
        self.resetRetainedMessages()
        self.requestDisposable.dispose(); self.catalogueDisposable.dispose(); self.accountDisposable.dispose()
        self.provider.dispose(); self.service.dispose()
    }
    var signal: Signal<(EngineRawMessageHistoryView, EngineViewUpdateType), NoError> { return self.views.get() }
    private func resetRetainedMessages() {
        self.messageGeneration &+= 1
        self.messageDisposable.set(nil)
        self.observedIds.removeAll(); self.observedMessages.removeAll()
    }
    private func observeRetainedMessages() {
        let rows = self.content?.windows.flatMap { $0 } ?? []
        let ids = Set(rows.map { $0.entry.id })
        // Request progress, scrolling, typing and ordinary edits do not rebuild
        // the subscription. One Postbox view follows the bounded retained set.
        guard ids != self.observedIds else { return }
        self.resetRetainedMessages()
        self.observedIds = ids
        for row in rows { if let message = row.message { self.observedMessages[row.entry.id] = message } }
        guard !ids.isEmpty else { return }
        let messageGeneration = self.messageGeneration
        self.messageDisposable.set((self.context.engine.data.subscribe(TelegramEngine.EngineData.Item.Messages.Messages(ids: ids)) |> deliverOnMainQueue).start(next: { [weak self] messages in
            guard let self, !self.disposed, self.messageGeneration == messageGeneration,
                self.observedIds == ids else { return }
            self.observedMessages = messages.filter { ids.contains($0.key) }.mapValues { $0._asMessage() }
            self.selectUnavailableRetry()
            self.publish(loading: self.loading, reportUnavailable: false)
        }))
    }
    private func selectUnavailableRetry() {
        self.unavailableRequest = self.content?.windows.joined().first(where: { self.observedMessages[$0.entry.id] == nil }).flatMap { self.rowRequests[$0.entry.id] }
    }
    private func publish(loading: Bool, reportUnavailable: Bool = true) {
        let rows = self.content?.windows.flatMap { $0 } ?? []
        let messages = rows.compactMap { self.observedMessages[$0.entry.id] }.sorted { $0.index < $1.index }
        // Local boundaries are NOT Postbox holes. Only loadBoundary below may
        // request an adjacent indexed page; ordinary hole filling stays disabled.
        let view = EngineRawMessageHistoryView(tag: nil, namespaces: .all,
            entries: messages.map { EngineRawMessageHistoryEntry(message: $0, isRead: true, location: nil, monthLocation: nil, attributes: EngineRawMutableMessageHistoryEntryAttributes(authorIsContact: false)) },
            holeEarlier: false, holeLater: false, isLoading: loading && messages.isEmpty)
        self.views.set(.single((view, self.first ? .Initial : .Generic)))
        self.first = false
        let missing = rows.filter { self.observedMessages[$0.entry.id] == nil }.count
        if reportUnavailable && missing > 0 { self.status?(self.strings.text("\(missing) tagged messages unavailable in this window. Tap Retry; membership is preserved.", "\(missing) сообщений с тегом в этом окне недоступны. Нажмите «Повторить»; назначения тегов сохранены.")) }
    }
    private func request(cursor: LocalSavedTagsService.Cursor?, direction: LocalSavedTagsService.Direction) {
        guard !self.disposed, !self.loading else { return }
        self.generation &+= 1
        let generation = self.generation
        let request = PageRequest(cursor: cursor, direction: direction)
        self.lastRequest = request
        self.loading = true; self.publish(loading: true)
        self.requestDisposable.set((self.provider.request(cursor: cursor, direction: direction) |> deliverOnMainQueue).start(next: { [weak self] event in
            guard let self, !self.disposed, self.generation == generation else { return }
            switch event {
            case .progress: break
            case let .result(content):
                self.content = content; self.loading = false; self.failedRequest = nil
                let retainedIds = Set(content.windows.flatMap { $0 }.map { $0.entry.id })
                self.rowRequests = self.rowRequests.filter { retainedIds.contains($0.key) }
                for row in content.rows { self.rowRequests[row.entry.id] = request }
                self.observeRetainedMessages()
                self.selectUnavailableRetry()
                self.publish(loading: false)
            case .failure(.invalidPage):
                self.loading = false; self.content = nil; self.provider.reset()
                self.resetRetainedMessages(); self.rowRequests.removeAll(); self.unavailableRequest = nil
                self.failedRequest = PageRequest(cursor: nil, direction: .earlier)
                self.publish(loading: false)
                self.status?(self.strings.text("Tags changed while loading. Tap Retry to refresh the local filter.", "Теги изменились во время загрузки. Нажмите «Повторить», чтобы обновить локальный фильтр."))
            case .failure:
                self.failedRequest = request
                self.loading = false; self.publish(loading: false)
                self.status?(self.strings.text("Local tagged messages could not load. Tap Retry.", "Не удалось загрузить сообщения с локальным тегом. Нажмите «Повторить»."))
            }
        }))
    }
    @discardableResult func loadBoundary(earlier: Bool) -> Bool {
        guard !self.disposed, let content = self.content else { return false }
        if let cursor = earlier ? content.earlier : content.later {
            self.request(cursor: cursor, direction: earlier ? .earlier : .later)
            return true
        }
        return false
    }
    func retry() {
        guard !self.disposed else { return }
        let request = self.failedRequest ?? self.unavailableRequest ?? self.lastRequest
        self.requestDisposable.set(nil); self.generation &+= 1; self.loading = false
        // Reuse the store-issued page boundary. A nonboundary retry may reseed
        // the provider's bounded window, but never substitutes the newest page.
        self.request(cursor: request.cursor, direction: request.direction)
    }
    func contains(_ index: EngineMessage.Index) -> Bool {
        return self.content?.windows.joined().contains(where: { $0.entry.id == index.id }) == true
    }
}

extension ChatControllerImpl {
    var usesLocalSavedTagPicker: Bool {
        let state = self.presentationInterfaceState
        return !self.context.isPremium && !state.isPremium && state.supportsLocalSavedTags && self.context.account.jerkgramOptions.localFeature(.savedTags)
    }

    func applyLocalReactionTag(_ reaction: MessageReaction.Reaction, ids: [EngineMessage.Id], toggle: Bool, generation: UInt64, failed: @escaping () -> Void = {}, success: @escaping () -> Void) {
        let strings = JerkgramSavedTagsStrings(self.presentationData.strings)
        let report: (LocalSavedTagsService.Failure) -> Void = { [weak self] error in
            failed()
            guard let self else { return }
            self.present(textAlertController(context: self.context, title: strings.title, text: strings.error(error),
                actions: [TextAlertAction(type: .defaultAction, title: self.presentationData.strings.Common_OK, action: {})]), in: .window(.root))
        }
        // A share into Saved Messages may originate outside that chat.
        guard self.canEditLocalTags(generation) else { failed(); return }
        guard let emoji = reaction.localTagSymbol else { report(.invalidTag); return }
        self.chooseLocalTag(emoji, ids: ids, generation: generation, filtering: false, failed: failed) { [weak self] service, tagId in
            guard let self, self.canEditLocalTags(generation) else { failed(); return }
            let _ = (service.assignEmoji(emoji, messageIds: ids, toggle: toggle, generation: generation, tagId: tagId)
            |> deliverOnMainQueue).startStandalone(next: { [weak self] result in
                guard let self, self.canEditLocalTags(generation) else { failed(); return }
                switch result {
                case .success: success()
                case let .failure(error): report(error)
                }
            })
        }
    }

    private func canEditLocalTags(_ generation: UInt64) -> Bool {
        !self.context.isPremium && !self.presentationInterfaceState.isPremium && self.context.account.jerkgramOptions.permitsSavedTags(generation)
    }

    func chooseLocalTag(_ emoji: String, ids: [EngineMessage.Id], generation: UInt64, filtering: Bool, failed: @escaping () -> Void = {}, completion: @escaping (LocalSavedTagsService, String?) -> Void) {
        let service = LocalSavedTagsService(account: context.account)
        guard let key = LocalSavedTagsService.Tag.reactionKey(emoji), self.canEditLocalTags(generation) else { failed(); return }
        let _ = (service.selectionWithCatalogue(ids)
        |> deliverOnMainQueue).startStandalone(next: { [weak self] selection in
            guard let self, self.canEditLocalTags(generation) else { failed(); return }
            guard case let .success((list, counts)) = selection else {
                failed()
                let strings = JerkgramSavedTagsStrings(self.presentationData.strings)
                self.present(textAlertController(context: self.context, title: strings.title, text: strings.error(.unavailable),
                    actions: [TextAlertAction(type: .defaultAction, title: self.presentationData.strings.Common_OK, action: {})]), in: .window(.root))
                return
            }
            let matches = list.tags.filter { LocalSavedTagsService.Tag.reactionKey($0.name) == key }
            if matches.count > 1 {
                failed()
                let strings = self.presentationData.strings
                let text = strings.jerkgram.languageCode.hasPrefix("ru")
                    ? "У нескольких тегов одинаковая реакция. Удерживайте один из этих тегов в верхней полосе и выберите другую реакцию."
                    : "Several tags share this reaction. Hold one of them in the tag bar and choose another reaction."
                self.present(textAlertController(context: self.context, title: nil, text: text,
                    actions: [TextAlertAction(type: .defaultAction, title: strings.Common_OK, action: {})]), in: .window(.root))
                return
            }
            if filtering {
                guard let match = matches.first, counts.assignedCounts[match.id] == counts.selectedCount else { failed(); return }
            }
            completion(service, matches.first?.id)
        })
    }
}
