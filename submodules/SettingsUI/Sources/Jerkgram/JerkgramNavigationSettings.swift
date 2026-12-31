import Foundation
import AccountContext
import Display
import ItemListUI
import NewsFeedSupport
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences

// The options are masks on Telegram's tabs, never a way to grant a feed or calls.
extension JerkgramTabs {
    enum Change: Equatable {
        case showContacts(Bool), showCalls(Bool), showNews(Bool, contacts: Bool)
    }

    static func applying(_ change: Change, to flags: Set<String>) -> Set<String> {
        var result = flags
        switch change {
        case let .showContacts(visible):
            result.subtract(["contacts", "hideContacts"])
            result.insert(visible ? "contacts" : "hideContacts")
        case let .showCalls(visible):
            if visible { result.remove("hideCalls") } else { result.insert("hideCalls") }
        case let .showNews(visible, contacts):
            // In legacy stores Contacts follows News until a user edits either switch.
            // Keep the Contacts state displayed before the tap, without a migration on open.
            if !result.contains("contacts") && !result.contains("hideContacts") {
                result.insert(contacts ? "contacts" : "hideContacts")
            }
            if visible { result.remove("hideNews") } else { result.insert("hideNews") }
        }
        return result
    }

    static func update(_ change: Change, account: Int64, owner: Int64) {
        let old = JerkgramTabs(account: account, owner: owner).keys
        let next = applying(change, to: old)
        guard next != old else { return }
        JerkgramTabs(portable: Array(next))?.store(account: account, owner: owner)
    }
}

private enum Choice: Equatable {
    case contacts, calls, news(contacts: Bool)
}

private struct PreferenceEntry: ItemListNodeEntry {
    enum Kind: Equatable {
        case header
        case toggle(Choice, Bool, Bool)
    }
    let stableId: Int
    let section: ItemListSectionId
    let kind: Kind
    let title: String
    init(_ id: Int, _ section: Int32, _ kind: Kind, _ title: String) {
        self.stableId = id
        self.section = section
        self.kind = kind
        self.title = title
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.stableId < rhs.stableId }
    func item(presentationData p: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let select = arguments as! (Choice, Bool) -> Void
        switch kind {
        case .header:
            return ItemListSectionHeaderItem(presentationData: p, text: title, sectionId: section)
        case let .toggle(choice, value, enabled):
            return ItemListSwitchItem(presentationData: p, systemStyle: .glass, title: title, value: value,
                enabled: enabled, maximumNumberOfLines: 0, sectionId: section, style: .blocks,
                updated: { if enabled { select(choice, $0) } },
                action: { if enabled { select(choice, !value) } })
        }
    }
}

private func preferencePage(context: AccountContext, content: Signal<(PresentationData, String, [PreferenceEntry]), NoError>,
                            select: @escaping (Choice, Bool) -> Void) -> ViewController {
    let state = content |> deliverOnMainQueue
    |> map { data, title, rows -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let p = ItemListPresentationData(data)
        let controller = ItemListControllerState(presentationData: p, title: .text(title), leftNavigationButton: nil,
            rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        let list = ItemListNodeState(presentationData: p, entries: rows, style: .blocks, animateChanges: false)
        return (controller, (list, select as Any))
    }
    let controller = ItemListController(context: context, state: state)
    controller.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
    return controller
}

func jerkgramTabBarController(context: AccountContext) -> ViewController {
    let account = context.account.id.int64
    let owner = context.account.jerkgramPreferenceId
    let changes = Signal<Void, NoError> { subscriber in
        let profile = JerkgramSettingsProfile.observe(.tabs) { subscriber.putNext(()) }
        let observer = NotificationCenter.default.addObserver(forName: JerkgramTabs.changed, object: nil, queue: .main) { note in
            if (note.object as? Int64) == account { subscriber.putNext(()) }
        }
        subscriber.putNext(())
        return ActionDisposable {
            NotificationCenter.default.removeObserver(observer)
            withExtendedLifetime(profile) {}
        }
    }
    let calls = context.sharedContext.accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.callListSettings])
    |> map { view -> Bool in
        (view.entries[ApplicationSpecificSharedDataKeys.callListSettings]?.get(CallListSettings.self) ?? .defaultSettings).showTab
    } |> distinctUntilChanged
    let own = context.engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.Peer(id: context.account.peerId))
    let configuration = context.engine.data.subscribe(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: PreferencesKeys.appConfiguration))
    |> map { $0?.get(AppConfiguration.self) ?? AppConfiguration.defaultValue }
    |> distinctUntilChanged
    let content = combineLatest(context.sharedContext.presentationData, changes, calls, configuration, own)
    |> deliverOnMainQueue
    |> map { data, _, calls, configuration, peer -> (PresentationData, String, [PreferenceEntry]) in
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        let news = isNewsFeedEnabled(appConfiguration: configuration, isPremium: peer?.isPremium ?? false)
        let canCall = calls && !jerkgramSettingsIsBotAccount(context: context, peer: peer)
        let tabs = JerkgramTabs(account: account, owner: owner).visibility(calls: canCall, news: news)
        return (data, ru ? "Нижняя панель" : "Tab Bar", [
            .init(0, 0, .toggle(.contacts, tabs.contacts, true), ru ? "Контакты" : "Contacts"),
            .init(1, 0, .toggle(.calls, tabs.calls, canCall), ru ? "Звонки" : "Calls"),
            .init(2, 0, .toggle(.news(contacts: tabs.contacts), tabs.news, news), ru ? "Новости" : "News")
        ])
    }
    return preferencePage(context: context, content: content) { choice, value in
        switch choice {
        case .contacts: JerkgramTabs.update(.showContacts(value), account: account, owner: owner)
        case .calls: JerkgramTabs.update(.showCalls(value), account: account, owner: owner)
        case let .news(contacts): JerkgramTabs.update(.showNews(value, contacts: contacts), account: account, owner: owner)
        }
    }
}
