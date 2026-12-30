import Foundation
import Display
import SwiftSignalKit
import TelegramPresentationData
import TelegramCore
import AccountContext
import PremiumUI
import ItemListUI

private let emojiChoice = "jerkgram.LocalPremium.EmojiStatus"
private let colorChoice = "jerkgram.LocalPremium.ProfileColors"

private func premiumSections(options: JerkgramOptions, appearance: JerkgramLocalAppearanceSnapshot, presentation: PresentationData, isBotAccount: Bool) -> [JerkgramLocalPremiumSection] {
    let strings = presentation.strings.jerkgram
    let size = presentation.listsFontSize.itemListBaseFontSize
    let choices = options.current
    let enabled = choices.contains(.localPremium)
    let ru = strings.languageCode.hasPrefix("ru")
    let downloadBoost = options.downloadMode.rawValue
    var appearanceRows: [JerkgramLocalPremiumRow] = [
        .init(key: JerkgramOption.icons.rawValue, title: strings.languageCode == "ru" ? "Разблокировать Premium-иконки" : "Unlock Premium App Icons", value: choices.contains(.icons), enabled: enabled)
    ]
    if !isBotAccount {
        appearanceRows += [
            .init(key: emojiChoice, title: ru ? "Эмодзи-статусы" : "Emoji Statuses", value: appearance.settings.emojiEnabled, enabled: enabled),
            .init(key: colorChoice, title: ru ? "Цвета профиля, имени и фонов" : "Profile, Name and Background Colors", value: appearance.settings.colorsEnabled, enabled: enabled)
        ]
    }
    let boost = downloadBoost == "maximum" ? strings.downloadBoostMaximum : (downloadBoost == "medium" ? strings.downloadBoostMedium : strings.downloadBoostOff)
    return [
        .init(title: "", footer: strings.localPremiumScopeHint, fontSize: size, rows: [
            .init(key: JerkgramOption.localPremium.rawValue, title: ru ? "Включить локальный Premium" : "Enable Local Premium", value: enabled)
        ]),
        .init(title: strings.appearance, fontSize: size, rows: appearanceRows),
        .init(title: ru ? "Загрузки" : "Downloads", footer: strings.downloadBoostHint, fontSize: size, rows: [
            .init(key: "downloadBoost", title: strings.downloadBoost + ": " + boost, value: nil, enabled: enabled)
        ]),
        .init(title: ru ? "Остальные возможности" : "Other Features", fontSize: size, rows: [
            .init(key: JerkgramOption.removeSponsored.rawValue, title: strings.removeSponsored, value: choices.contains(.removeSponsored), enabled: enabled),
            .init(key: JerkgramOption.translation.rawValue, title: strings.localTranslation, value: choices.contains(.translation), enabled: enabled),
            .init(key: JerkgramOption.savedTags.rawValue, title: ru ? "Локальные теги Избранного" : "Local Saved Messages Tags", value: choices.contains(.savedTags), enabled: enabled)
        ])
    ]
}

func jerkgramLocalPremiumController(context: AccountContext) -> ViewController {
    let options = context.account.jerkgramOptions
    let appearance = context.jerkgramLocalAppearance
    let refresh = ValuePromise(false)
    let fallback = jerkgramSettingsIsBotAccount(context: context, peer: nil)
    let initial = context.sharedContext.currentPresentationData.with {
        premiumSections(options: options, appearance: appearance.snapshot, presentation: $0, isBotAccount: fallback)
    }
    let peer = context.engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.Peer(id: context.account.peerId))
    let updates = combineLatest(context.sharedContext.presentationData, options.changes, refresh.get(), peer, appearance.updates)
    |> deliverOnMainQueue
    |> map { data, _, _, accountPeer, snapshot in
        premiumSections(options: options, appearance: snapshot, presentation: data, isBotAccount: jerkgramSettingsIsBotAccount(context: context, peer: accountPeer))
    }
    weak var owner: ViewController?
    let controller = JerkgramLocalPremiumScreen(context: context, title: context.sharedContext.currentPresentationData.with { $0.strings.jerkgram.localPremium }, initial: initial, updates: updates, action: { key, desired in
        if key == "downloadBoost", options.current.contains(.localPremium) {
            guard let root = owner, let navigation = root.navigationController as? NavigationController,
                  navigation.topViewController === root else { return }
            navigation.pushViewController(downloadModeController(context: context))
        } else if (key == emojiChoice || key == colorChoice), let desired, options.current.contains(.localPremium) {
            appearance.update(completion: { saved in
                if !saved { refresh.set(true) }
            }) { settings in
                if key == emojiChoice { settings.emojiEnabled = desired }
                else { settings.colorsEnabled = desired }
            }
        } else if let option = JerkgramOption(rawValue: key), let desired {
            guard option == .localPremium || options.current.contains(.localPremium) else { return }
            options.set(option, enabled: desired)
        }
    })
    owner = controller
    controller.onWillAppear = { refresh.set(true) }
    return controller
}

private struct DownloadChoice: ItemListNodeEntry {
    let stableId: Int32
    let section: ItemListSectionId = 1
    let mode: JerkgramDownloadBoostMode
    let title: String
    let checked: Bool

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.stableId < rhs.stableId }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let select = arguments as! (JerkgramDownloadBoostMode) -> Void
        return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
            style: .right, checked: self.checked, zeroSeparatorInsets: false, sectionId: self.section, action: { select(self.mode) })
    }
}

private func downloadModeController(context: AccountContext) -> ViewController {
    let options = context.account.jerkgramOptions
    let selected = ValuePromise(options.downloadMode, ignoreRepeated: true)
    let action: (JerkgramDownloadBoostMode) -> Void = { mode in
        options.setDownloadMode(mode)
        selected.set(options.downloadMode)
    }
    let signal = combineLatest(context.sharedContext.presentationData, selected.get())
    |> deliverOnMainQueue
    |> map { data, current -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let strings = data.strings.jerkgram
        let labels: [(JerkgramDownloadBoostMode, String)] = [(.off, strings.downloadBoostOff), (.medium, strings.downloadBoostMedium), (.maximum, strings.downloadBoostMaximum)]
        let entries = labels.enumerated().map { index, pair in
            DownloadChoice(stableId: Int32(index), mode: pair.0, title: pair.1, checked: current == pair.0)
        }
        let presentation = ItemListPresentationData(data)
        let state = ItemListControllerState(presentationData: presentation, title: .text(strings.downloadBoost), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back), animateChanges: false)
        return (state, (ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks, animateChanges: false), action))
    }
    return ItemListController(context: context, state: signal)
}
