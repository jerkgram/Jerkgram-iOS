import Foundation
import UIKit
import AlertUI
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import ItemListUI
import ItemListPeerItem
import ItemListPeerActionItem
import PresentationDataUtils
import AccountContext

private let ghostExceptionFlags: [JerkgramGhostFlag] = [
    .readMessages, .anonymousStories, .typingActions, .recordingActions, .uploadingActions,
    .stickerActivity, .gameActivity, .emojiActivity
]

private func ghostExceptionTitle(_ flag: JerkgramGhostFlag, russian: Bool) -> String {
    switch flag {
    case .readMessages: return russian ? "Скрывать прочтение сообщений" : "Hide read receipts"
    case .anonymousStories: return russian ? "Анонимный просмотр историй" : "View stories anonymously"
    case .typingActions: return russian ? "Скрывать набор текста" : "Hide typing"
    case .recordingActions: return russian ? "Скрывать запись голоса и видео" : "Hide voice and video recording"
    case .uploadingActions: return russian ? "Скрывать загрузку медиа и файлов" : "Hide media and file uploads"
    case .stickerActivity: return russian ? "Скрывать выбор стикеров" : "Hide sticker activity"
    case .gameActivity: return russian ? "Скрывать игровую активность" : "Hide game activity"
    case .emojiActivity: return russian ? "Скрывать действия с эмодзи" : "Hide emoji interactions"
    case .presence, .scheduledSend: return ""
    }
}

private func ghostExceptionValue(_ value: JerkgramGhostPeerOverride, russian: Bool) -> String {
    switch value {
    case .inherit: return russian ? "По общей настройке" : "Use account setting"
    case .suppress: return russian ? "Скрывать" : "Hide"
    case .allow: return russian ? "Показывать" : "Show"
    }
}

private struct GhostExceptionsState: Equatable {
    var peerIds: Set<Int64>
    var expanded: Set<Int64> = []
    var editing = false
    var revealed: Int64?
    var overrides: [Int64: [JerkgramGhostFlag: JerkgramGhostPeerOverride]]
}

// Show the saved choice even while the account's master switch is off.
private func ghostExceptionSwitchValue(_ stored: JerkgramGhostPeerOverride, accountId: Int64, flag: JerkgramGhostFlag) -> Bool {
    return stored == .inherit ? JerkgramGhostModePolicy.shared.configuredValue(accountPeerId: accountId, flag: flag) : stored == .suppress
}

private func ghostExceptionsUnavailable(russian: Bool) -> String {
    return russian ? "Режим призрака недоступен. Исключения сейчас не действуют."
        : "Ghost Mode is unavailable. Exceptions are not in effect."
}

private final class GhostExceptionsArguments {
    let context: AccountContext
    let add: () -> Void
    let open: (EnginePeer) -> Void
    let expand: (Int64) -> Void
    let remove: (Int64) -> Void
    let reveal: (EnginePeer.Id?, EnginePeer.Id?) -> Void
    let choose: (Int64, JerkgramGhostFlag, JerkgramGhostPeerOverride) -> Void

    init(context: AccountContext, add: @escaping () -> Void, open: @escaping (EnginePeer) -> Void,
         expand: @escaping (Int64) -> Void, remove: @escaping (Int64) -> Void,
         reveal: @escaping (EnginePeer.Id?, EnginePeer.Id?) -> Void,
         choose: @escaping (Int64, JerkgramGhostFlag, JerkgramGhostPeerOverride) -> Void) {
        self.context = context
        self.add = add
        self.open = open
        self.expand = expand
        self.remove = remove
        self.reveal = reveal
        self.choose = choose
    }
}

private enum GhostExceptionEntryId: Hashable {
    case add
    case explanation
    // Resolution changes replace the native node type (fallback vs avatar row).
    case peer(Int64, Bool)
    case flag(Int64, JerkgramGhostFlag)
    case remove(Int64)
}

private struct GhostExceptionEntry: ItemListNodeEntry {
    let stableId: GhostExceptionEntryId
    let index: Int
    let section: ItemListSectionId
    let peer: EnginePeer?
    let title: String
    let label: String
    let expanded: Bool
    let value: Bool
    let inherited: Bool
    let editing: Bool
    let revealed: Bool
    let dateTimeFormat: PresentationDateTimeFormat
    let nameOrder: PresentationPersonNameOrder

    static func < (lhs: GhostExceptionEntry, rhs: GhostExceptionEntry) -> Bool { lhs.index < rhs.index }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! GhostExceptionsArguments
        switch self.stableId {
        case .add:
            return ItemListPeerActionItem(presentationData: presentationData, systemStyle: .glass,
                icon: PresentationResourcesItemList.plusIconImage(presentationData.theme), title: self.title,
                sectionId: self.section, height: .compactPeerList, editing: false, action: arguments.add)
        case .explanation:
            return ItemListTextItem(presentationData: presentationData, text: .plain(self.title), sectionId: self.section)
        case let .peer(id, _):
            if let peer = self.peer {
                let base = ItemListPeerItem(presentationData: presentationData, systemStyle: .glass,
                    dateTimeFormat: self.dateTimeFormat, nameDisplayOrder: self.nameOrder,
                    context: arguments.context, peer: peer, presence: nil, text: .none, label: .disclosure(""),
                    editing: ItemListPeerItemEditing(editable: true, editing: self.editing, revealed: self.revealed),
                    enabled: true, selectable: true, sectionId: self.section,
                    action: { arguments.open(peer) }, setPeerIdWithRevealedOptions: arguments.reveal,
                    removePeer: { _ in arguments.remove(id) })
                base.inlineDisclosureAction = { arguments.expand(id) }
                base.inlineDisclosureExpanded = self.expanded
                base.inlineDisclosureAccessibilityLabel = self.label
                return base
            } else {
                // Unavailable peers remain removable; never fabricate a Peer.
                return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass,
                    title: self.title,
                    attributedTitle: NSAttributedString(string: self.title, font: Font.regular(presentationData.fontSize.itemListBaseFontSize), textColor: presentationData.theme.list.itemPrimaryTextColor),
                    label: "", sectionId: self.section, style: .blocks,
                    action: { arguments.expand(id) }, inlineDisclosureExpanded: self.expanded)
            }
        case let .flag(id, flag):
            let resetTitle = presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru") ? "Использовать общую настройку" : "Use Account Setting"
            let resetItem: ItemListTextItem? = self.inherited ? nil : ItemListTextItem(
                presentationData: presentationData, text: .markdown("[\(resetTitle)](jerkgram-inherit)"), sectionId: self.section,
                linkAction: { action in
                    if case let .tap(url) = action, url == "jerkgram-inherit" { arguments.choose(id, flag, .inherit) }
                })
            let item = ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass,
                title: self.title, text: self.inherited ? self.label : nil, value: self.value, maximumNumberOfLines: 0,
                sectionId: self.section, style: .blocks,
                updated: { arguments.choose(id, flag, $0 ? .suppress : .allow) },
                action: { arguments.choose(id, flag, self.value ? .allow : .suppress) },
                detailTextItem: resetItem)
            // A rejected write leaves the list diff empty. Restore the actual
            // value immediately, without rebuilding a row or observing defaults.
            let accountId = arguments.context.account.jerkgramPreferenceId
            item.confirmedValue = {
                let stored = JerkgramGhostModePolicy.shared.peerOverrides(accountPeerId: accountId)[id]?[flag] ?? .inherit
                return ghostExceptionSwitchValue(stored, accountId: accountId, flag: flag)
            }
            return item
        case let .remove(id):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass,
                title: self.title, kind: .destructive, alignment: .natural, sectionId: self.section,
                style: .blocks, action: { arguments.remove(id) })
        }
    }
}

public func jerkgramGhostExceptionsController(context: AccountContext) -> ViewController {
    let policy = JerkgramGhostModePolicy.shared
    let accountId = context.account.jerkgramPreferenceId
    policy.reload(accountPeerId: accountId)
    let stored = policy.peerOverrides(accountPeerId: accountId)
    let initial = GhostExceptionsState(peerIds: Set(stored.keys), overrides: stored)
    let stateValue = Atomic(value: initial)
    // Emission on the existing didAppear lifecycle also re-evaluates inherited
    // account values; no defaults observer or additional state model is needed.
    let statePromise = ValuePromise(initial, ignoreRepeated: false)
    let updateState: (@escaping (GhostExceptionsState) -> GhostExceptionsState) -> Void = { f in
        statePromise.set(stateValue.modify(f))
    }
    var presentImpl: ((ViewController, ViewControllerPresentationArguments?) -> Void)?
    weak var failureAlert: ViewController?
    func showWriteFailure() {
        guard failureAlert == nil else { return }
        let data = context.sharedContext.currentPresentationData.with { $0 }
        let russian = data.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        let message = policy.isReady(accountPeerId: accountId)
            ? (russian ? "Не удалось изменить исключение. Попробуйте ещё раз." : "Could not update the exception. Please try again.")
            : ghostExceptionsUnavailable(russian: russian)
        let alert = textAlertController(context: context, title: nil, text: message,
            actions: [TextAlertAction(type: .defaultAction, title: data.strings.Common_OK, action: {})])
        failureAlert = alert
        presentImpl?(alert, nil)
    }
    var openProfileImpl: ((EnginePeer) -> Void)?
    let disposables = DisposableSet()
    let pickerDisposable = MetaDisposable()
    disposables.add(pickerDisposable)

    let arguments = GhostExceptionsArguments(context: context, add: {
        let data = context.sharedContext.currentPresentationData.with { $0 }
        let russian = data.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        let picker = context.sharedContext.makeContactMultiselectionController(ContactMultiselectionControllerParams(
            context: context, mode: .chatSelection(ContactMultiselectionControllerMode.ChatSelection(
                title: russian ? "Добавить исключения" : "Add Exceptions",
                searchPlaceholder: data.strings.PrivacySettings_SearchUsersPlaceholder,
                selectedChats: Set(), additionalCategories: nil, chatListFilters: nil,
                onlyUsers: false, disableChannels: true, disableBots: false, disableContacts: false)),
            filters: [.excludeSelf], alwaysEnabled: true))
        picker.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
        pickerDisposable.set((picker.result |> take(1) |> deliverOnMainQueue).start(next: { [weak picker] result in
            guard case let .result(peerIds, _) = result else { return }
            let ids = peerIds.compactMap { value -> Int64? in
                guard case let .peer(id) = value else { return nil }
                return id.toInt64()
            }
            // No arbitrary suppress/allow default: new peers expand with inherit.
            // A draft becomes persistent when the user picks an actual override.
            updateState { current in
                var state = current
                state.peerIds.formUnion(ids)
                state.expanded.formUnion(ids)
                return state
            }
            picker?.dismiss()
        }))
        presentImpl?(picker, ViewControllerPresentationArguments(presentationAnimation: .modalSheet))
    }, open: { peer in
        openProfileImpl?(peer)
    }, expand: { id in
        updateState { current in
            var state = current
            if state.expanded.contains(id) { state.expanded.remove(id) }
            else { state.expanded.insert(id) }
            return state
        }
    }, remove: { id in
        guard stateValue.with({ $0.peerIds.contains(id) }) else { return }
        let removed = policy.removePeerOverride(accountPeerId: accountId, peerId: id)
        let snapshot = policy.peerOverrides(accountPeerId: accountId)
        updateState { current in
            var state = current
            if removed {
                state.peerIds.remove(id)
                state.expanded.remove(id)
            }
            state.overrides = snapshot
            if state.revealed == id { state.revealed = nil }
            return state
        }
        if !removed { showWriteFailure() }
    }, reveal: { id, fromId in
        updateState { current in
            var state = current
            if (id == nil && fromId?.toInt64() == state.revealed) || (id != nil && fromId == nil) {
                state.revealed = id?.toInt64()
            }
            return state
        }
    }, choose: { id, flag, value in
        guard stateValue.with({ $0.peerIds.contains(id) }) else { return }
        policy.update(accountPeerId: accountId, peerOverrides: [id: [flag: value]])
        let snapshot = policy.peerOverrides(accountPeerId: accountId)
        updateState { current in
            var state = current
            state.overrides = snapshot
            return state
        }
        if (snapshot[id]?[flag] ?? .inherit) != value || !policy.isReady(accountPeerId: accountId) {
            showWriteFailure()
        }
    })

    let peers = statePromise.get()
    |> map { $0.peerIds }
    |> distinctUntilChanged
    |> mapToSignal { ids -> Signal<[Int64: EnginePeer], NoError> in
        if ids.isEmpty { return .single([:]) }
        return context.engine.data.subscribe(EngineDataMap(ids.map { TelegramEngine.EngineData.Item.Peer.Peer(id: EnginePeer.Id($0)) }))
        |> map { values -> [Int64: EnginePeer] in
            var result: [Int64: EnginePeer] = [:]
            for (id, maybePeer) in values {
                if let peer = maybePeer { result[id.toInt64()] = peer }
            }
            return result
        }
    }
    let signal = combineLatest(context.sharedContext.presentationData, statePromise.get(), peers)
    |> deliverOnMainQueue
    |> map { data, state, peers -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let russian = data.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        var entries: [GhostExceptionEntry] = []
        func append(_ id: GhostExceptionEntryId, section: Int32, peer: EnginePeer? = nil,
            title: String = "", label: String = "", expanded: Bool = false, revealed: Bool = false, value: Bool = false, inherited: Bool = true) {
            entries.append(GhostExceptionEntry(stableId: id, index: entries.count, section: section,
                peer: peer, title: title, label: label, expanded: expanded, value: value, inherited: inherited, editing: state.editing,
                revealed: revealed, dateTimeFormat: data.dateTimeFormat, nameOrder: data.nameDisplayOrder))
        }
        append(.add, section: 0, title: russian ? "Добавить исключение" : "Add Exception")
        if policy.isReady(accountPeerId: accountId) {
            append(.explanation, section: 0, title: russian
                ? "Исключения действуют, когда режим призрака включён. По общей настройке — использовать переключатель аккаунта."
                : "Exceptions apply while Ghost Mode is on. Use account setting follows the account's switch.")
        } else {
            append(.explanation, section: 0, title: ghostExceptionsUnavailable(russian: russian))
        }
        for (index, id) in state.peerIds.sorted().enumerated() {
            let section = Int32(index + 1)
            let expanded = state.expanded.contains(id)
            append(.peer(id, peers[id] != nil), section: section, peer: peers[id],
                title: russian ? "Недоступный чат · \(id)" : "Unavailable chat · \(id)",
                label: expanded ? (russian ? "Свернуть настройки" : "Collapse settings")
                    : (russian ? "Развернуть настройки" : "Expand settings"),
                expanded: expanded, revealed: state.revealed == id)
            if expanded {
                for flag in ghostExceptionFlags {
                    let stored = state.overrides[id]?[flag] ?? .inherit
                    let inherited = stored == .inherit
                    let value = ghostExceptionSwitchValue(stored, accountId: accountId, flag: flag)
                    append(.flag(id, flag), section: section, title: ghostExceptionTitle(flag, russian: russian),
                        label: russian ? "По общей настройке" : "Uses Account Setting", value: value, inherited: inherited)
                }
            }
            if expanded || state.editing {
                append(.remove(id), section: section, title: russian ? "Удалить исключение" : "Delete Exception")
            }
        }
        let navigationButton: ItemListNavigationButton? = state.peerIds.isEmpty ? nil : ItemListNavigationButton(
            content: .text(state.editing ? data.strings.Common_Done : data.strings.Common_Edit),
            style: state.editing ? .bold : .regular, enabled: true, action: {
                updateState { current in
                    var state = current
                    state.editing = !state.editing
                    state.revealed = nil
                    return state
                }
            })
        let presentation = ItemListPresentationData(data)
        return (ItemListControllerState(presentationData: presentation,
            title: .text(russian ? "Исключения" : "Exceptions"), leftNavigationButton: nil,
            rightNavigationButton: navigationButton, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back),
            animateChanges: true),
            (ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks,
                emptyStateItem: nil, animateChanges: true), arguments))
    }
    |> afterDisposed { disposables.dispose() }
    let controller = ItemListController(context: context, state: signal)
    controller.didAppear = { _ in
        policy.reload(accountPeerId: accountId)
        updateState { current in
            var refreshed = current
            refreshed.overrides = policy.peerOverrides(accountPeerId: accountId)
            return refreshed
        }
    }
    presentImpl = { [weak controller] child, arguments in
        controller?.present(child, in: .window(.root), with: arguments)
    }
    openProfileImpl = { [weak controller] peer in
        Task { @MainActor [weak controller] in
            guard let controller, controller.navigationController != nil else { return }
            context.sharedContext.pushPeerInfoController(context: context, peer: peer, source: controller, push: { [weak controller] child in
                (controller?.navigationController as? NavigationController)?.pushViewController(child)
            })
        }
    }
    return controller
}
