import AccountContext
import AlertUI
import Display
import Foundation
import ItemListPeerActionItem
import ItemListPeerItem
import ItemListUI
import LocalizedPeerData
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import UIKit

private typealias AuthorRule = JerkgramAuthorRule

// These checks limit new choices only. Existing rows, including ones
// whose author or chat is no longer available, stay removable.
private enum AuthorDestination: Equatable {
    case direct(AuthorRule)
    case participants
    case unavailable

    static func canChoose(_ id: EnginePeer.Id, owner: EnginePeer.Id) -> Bool {
        id.namespace == Namespaces.Peer.CloudUser && id != owner && !id.isTelegramNotifications && !id.isRepliesOrVerificationCodes
    }

    static func resolve(_ chatId: EnginePeer.Id, owner: EnginePeer.Id, action: AuthorRule.Action) -> Self {
        guard JerkgramAuthorRules.supports(chatId) else { return .unavailable }
        guard chatId.namespace == Namespaces.Peer.CloudUser else { return .participants }
        guard canChoose(chatId, owner: owner) else { return .unavailable }
        return .direct(AuthorRule(authorId: chatId, chatId: chatId, action: action))
    }
}

private struct AuthorRow: ItemListNodeEntry {
    enum Id: Hashable {
        case add
        case hint
        // Telegram can update a node in place only while its concrete item type stays the same.
        case rule(AuthorRule, resolved: Bool)
    }
    let stableId: Id
    let index: Int
    let section: ItemListSectionId
    let peer: EnginePeer?
    let title: String
    let detail: String
    let dateTimeFormat: PresentationDateTimeFormat
    let nameOrder: PresentationPersonNameOrder

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.index < rhs.index }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! AuthorActions
        switch stableId {
        case .add:
            return ItemListPeerActionItem(presentationData: presentationData, systemStyle: .glass,
                icon: PresentationResourcesItemList.plusIconImage(presentationData.theme), title: title,
                sectionId: section, height: .compactPeerList, editing: false, action: { actions.chooseAction() })
        case .hint:
            return ItemListTextItem(presentationData: presentationData, text: .plain(title), sectionId: section)
        case let .rule(rule, _):
            let remove = { actions.confirmRemoval(rule, author: self.title, detail: self.detail) }
            guard let peer else {
                // A missing author or chat must never make a stored rule impossible to undo.
                return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass,
                    title: title, label: detail, sectionId: section, style: .blocks, action: remove)
            }
            return ItemListPeerItem(presentationData: presentationData, systemStyle: .glass,
                dateTimeFormat: dateTimeFormat, nameDisplayOrder: nameOrder, context: actions.context,
                peer: peer, presence: nil, text: .text(detail, .secondary), label: .disclosure(""),
                editing: ItemListPeerItemEditing(editable: false, editing: false, revealed: false),
                enabled: true, selectable: true, sectionId: section, action: remove,
                setPeerIdWithRevealedOptions: { _, _ in }, removePeer: { _ in remove() })
        }
    }
}

private final class AuthorActions {
    let context: AccountContext
    weak var owner: ItemListController?
    private let selection = MetaDisposable()
    private var data: PresentationData { context.sharedContext.currentPresentationData.with { $0 } }

    init(context: AccountContext) { self.context = context }
    deinit { selection.dispose() }

    private func update(add: Set<AuthorRule> = [], remove: Set<AuthorRule> = []) {
        // Each transaction changes only its own keys. Never replace the list with a UI snapshot.
        let result = JerkgramAuthorRules.update(account: context.account, add: add, remove: remove)
        let _ = (result |> deliverOnMainQueue).startStandalone(next: { [weak self] success in
            guard !success, let self else { return }
            let ru = self.data.strings.jerkgram.languageCode.hasPrefix("ru")
            self.owner?.present(textAlertController(context: self.context, title: nil,
                text: ru ? "Не удалось изменить исключения. Попробуйте ещё раз." : "Could not update exceptions. Please try again.",
                actions: [TextAlertAction(type: .defaultAction, title: self.data.strings.Common_OK, action: {})]), in: .window(.root))
        })
    }

    func confirmRemoval(_ rule: AuthorRule, author: String, detail: String) {
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        owner?.present(textAlertController(context: context, title: ru ? "Удалить исключение?" : "Remove Exception?",
            text: author + "\n" + detail, actions: [
                TextAlertAction(type: .genericAction, title: data.strings.Common_Cancel, action: {}),
                TextAlertAction(type: .destructiveAction, title: data.strings.Common_Delete, action: { [weak self] in
                    self?.update(remove: [rule])
                })
            ]), in: .window(.root))
    }

    func chooseAction() {
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        let sheet = ActionSheetController(presentationData: data)
        var choice: (AuthorRule.Action, Bool)?
        func option(_ title: String, _ action: AuthorRule.Action, all: Bool) -> ActionSheetButtonItem {
            ActionSheetButtonItem(title: title, action: { [weak sheet] in
                guard choice == nil else { return }
                choice = (action, all)
                sheet?.dismissAnimated()
            })
        }
        sheet.setItemGroups([
            ActionSheetItemGroup(items: [
                ActionSheetTextItem(title: ru ? "Во всех чатах" : "All Chats"),
                option(ru ? "Отключить уведомления" : "Mute Notifications", .mute, all: true),
                option(ru ? "Скрыть сообщения" : "Hide Messages", .hide, all: true)
            ]),
            ActionSheetItemGroup(items: [
                ActionSheetTextItem(title: ru ? "В одном чате" : "One Chat"),
                option(ru ? "Отключить уведомления" : "Mute Notifications", .mute, all: false),
                option(ru ? "Скрыть сообщения" : "Hide Messages", .hide, all: false)
            ]),
            ActionSheetItemGroup(items: [ActionSheetButtonItem(title: data.strings.Common_Cancel,
                action: { [weak sheet] in sheet?.dismissAnimated() })])
        ])
        sheet.dismissed = { [weak self] cancelled in
            guard !cancelled, let (action, all) = choice else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.owner?.viewIfLoaded?.window != nil else { return }
                if all { self.chooseAuthors(action, chatId: nil) }
                else { self.chooseChat(action) }
            }
        }
        owner?.present(sheet, in: .window(.root))
    }

    // A picker can still have a window while a pop or account switch is in
    // flight. Only the current owner and its own topmost picker may advance.
    private func navigation(for source: ViewController) -> NavigationController? {
        guard let owner, let navigation = owner.navigationController as? NavigationController,
              navigation.topViewController === source, source.viewIfLoaded?.window != nil,
              !source.isBeingDismissed,
              source === owner || navigation.viewControllers.dropLast().last === owner else { return nil }
        return navigation
    }

    private func chooseChat(_ action: AuthorRule.Action) {
        guard let owner, let navigation = self.navigation(for: owner) else { return }
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        let picker = context.sharedContext.makePeerSelectionController(PeerSelectionControllerParams(
            context: context, filter: [.excludeSecretChats, .excludeSavedMessages, .removeSearchHeader, .excludeRecent, .doNotSearchMessages],
            title: ru ? "Выберите чат" : "Choose Chat"))
        picker.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
        let ownerId = context.account.peerId
        weak var prompt: ViewController?
        var presenting = false
        var promptGeneration = 0
        picker.peerSelected = { [weak self, weak picker] peer, _ in
            guard let self, let picker, picker.peerSelected != nil, self.context.account.peerId == ownerId,
                  self.navigation(for: picker) != nil else { return }
            if let prompt, presenting || prompt.viewIfLoaded?.window != nil { return }
            promptGeneration += 1
            let alert: ViewController
            switch AuthorDestination.resolve(peer.id, owner: ownerId, action: action) {
            case .unavailable:
                alert = textAlertController(context: self.context, title: nil,
                    text: ru ? "Выберите личный чат, группу или канал." : "Choose a private chat, group or channel.",
                    actions: [TextAlertAction(type: .defaultAction, title: self.data.strings.Common_OK, action: {})])
            case .direct(let rule):
                // Confirm on the picker itself. Cancelling leaves the chat
                // list in place. PeerSelectionController.dismiss has no callback.
                let data = self.data
                let name = peer.displayTitle(strings: data.strings, displayOrder: data.nameDisplayOrder)
                let label = name.isEmpty ? "ID \(peer.id.toInt64())" : name
                let verb = action == .mute
                    ? (ru ? "Отключить уведомления" : "Mute Notifications")
                    : (ru ? "Скрыть сообщения" : "Hide Messages")
                // Choosing the same peer again must not revive a detached
                // confirmation or let its delayed cancel affect the new one.
                let generation = promptGeneration
                alert = textAlertController(context: self.context, title: verb + "?",
                    text: label + "\n" + (ru ? "Только в этом чате" : "Only in this chat"), actions: [
                        TextAlertAction(type: .genericAction, title: data.strings.Common_Cancel, action: {
                            if promptGeneration == generation { promptGeneration += 1 }
                        }),
                        TextAlertAction(type: .defaultAction, title: verb, action: { [weak self, weak picker] in
                            guard let self, let picker, promptGeneration == generation, self.navigation(for: picker) != nil,
                                  self.context.account.peerId == ownerId, picker.peerSelected != nil else { return }
                            picker.peerSelected = nil
                            picker.dismiss()
                            self.update(add: [rule])
                        })
                    ])
            case .participants:
                picker.peerSelected = nil
                self.chooseAuthors(action, chatId: peer.id, replacing: picker)
                return
            }
            prompt = alert
            presenting = true
            picker.present(alert, in: .window(.root), completion: { [weak alert] in
                if let alert, prompt === alert { presenting = false }
            })
        }
        navigation.pushViewController(picker)
    }

    private func chooseAuthors(_ action: AuthorRule.Action, chatId: EnginePeer.Id?, replacing previous: ViewController? = nil) {
        guard let owner, let navigation = self.navigation(for: previous ?? owner) else { return }
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        let accountId = context.account.peerId
        let picker = context.sharedContext.makeContactMultiselectionController(ContactMultiselectionControllerParams(
            context: context, title: ru ? "Выберите авторов" : "Choose Authors",
            mode: .peerSelection(searchChatList: true, searchGroups: false, searchChannels: false),
            filters: [.excludeSelf], isPeerEnabled: { AuthorDestination.canChoose($0.id, owner: accountId) }))
        picker.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
        selection.set((picker.result |> take(1) |> deliverOnMainQueue).start(next: { [weak self, weak picker] result in
            guard case let .result(ids, _) = result, let self, let picker,
                  self.context.account.peerId == accountId, self.navigation(for: picker) != nil else { return }
            let rules = Set(ids.compactMap { value -> AuthorRule? in
                guard case let .peer(id) = value, AuthorDestination.canChoose(id, owner: accountId) else { return nil }
                return AuthorRule(authorId: id, chatId: chatId, action: action)
            })
            picker.dismiss()
            if !rules.isEmpty { self.update(add: rules) }
        }))
        if previous != nil {
            // Replace the chat picker in one transition. Cancel still returns to
            // the exceptions page, without briefly showing it between pickers.
            navigation.replaceTopController(picker, animated: true)
        } else {
            owner.present(picker, in: .window(.root), with: ViewControllerPresentationArguments(presentationAnimation: .modalSheet))
        }
    }
}

func jerkgramAuthorExceptionsController(context: AccountContext) -> ViewController {
    let actions = AuthorActions(context: context)
    let rules = JerkgramAuthorRules.rules(account: context.account) |> distinctUntilChanged
    let peers = rules |> mapToSignal { rules -> Signal<(Set<AuthorRule>, [EnginePeer.Id: EnginePeer]), NoError> in
        let ids = Set(rules.map(\.authorId)).union(rules.compactMap(\.chatId))
        if ids.isEmpty { return .single((rules, [:])) }
        return context.engine.data.subscribe(EngineDataMap(ids.map { TelegramEngine.EngineData.Item.Peer.Peer(id: $0) }))
        |> map { values -> (Set<AuthorRule>, [EnginePeer.Id: EnginePeer]) in
            (rules, values.compactMapValues { $0 })
        }
    }
    let signal = combineLatest(context.sharedContext.presentationData, peers)
    |> deliverOnMainQueue
    |> map { data, snapshot -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let (rules, peers) = snapshot
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        func name(_ id: EnginePeer.Id) -> String {
            if let title = peers[id]?.displayTitle(strings: data.strings, displayOrder: data.nameDisplayOrder), !title.isEmpty {
                return title
            }
            return "ID \(id.toInt64())"
        }
        var entries: [AuthorRow] = []
        func append(_ id: AuthorRow.Id, _ title: String, _ detail: String = "", _ peer: EnginePeer? = nil) {
            let section: ItemListSectionId
            switch id {
            case .add, .hint: section = 0
            case .rule: section = 1
            }
            entries.append(AuthorRow(stableId: id, index: entries.count, section: section,
                peer: peer, title: title, detail: detail, dateTimeFormat: data.dateTimeFormat, nameOrder: data.nameDisplayOrder))
        }
        append(.add, ru ? "Добавить исключение" : "Add Exception")
        append(.hint, ru ? "Нажмите на исключение, чтобы удалить его. Остальные правила автора сохранятся." : "Tap an exception to remove it. Other rules for that author will stay in effect.")
        let titles = Dictionary(uniqueKeysWithValues: Set(rules.map(\.authorId)).map { ($0, name($0)) })
        let ordered = rules.sorted { a, b in
            if a.authorId != b.authorId {
                let order = (titles[a.authorId] ?? "").localizedCaseInsensitiveCompare(titles[b.authorId] ?? "")
                return order == .orderedSame ? a.authorId.toInt64() < b.authorId.toInt64() : order == .orderedAscending
            }
            if a.chatId != b.chatId {
                guard let left = a.chatId else { return true }
                guard let right = b.chatId else { return false }
                return left.toInt64() < right.toInt64()
            }
            return a.action == .mute && b.action == .hide
        }
        for rule in ordered {
            let scope = rule.chatId.map(name) ?? (ru ? "Все чаты" : "All Chats")
            let action = rule.action == .mute ? (ru ? "Без уведомлений" : "Muted") : (ru ? "Сообщения скрыты" : "Messages hidden")
            let peer = peers[rule.authorId]
            append(.rule(rule, resolved: peer != nil), titles[rule.authorId] ?? name(rule.authorId), action + " · " + scope, peer)
        }
        let presentation = ItemListPresentationData(data)
        return (ItemListControllerState(presentationData: presentation,
            title: .text(ru ? "Исключения авторов" : "Author Exceptions"), leftNavigationButton: nil,
            rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back),
            animateChanges: true),
            (ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks,
                emptyStateItem: nil, animateChanges: true), actions))
    }
    let controller = ItemListController(context: context, state: signal)
    actions.owner = controller
    return controller
}
