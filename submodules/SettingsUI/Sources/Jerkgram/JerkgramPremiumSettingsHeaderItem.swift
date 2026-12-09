import Foundation
import Postbox
import Display
import SwiftSignalKit
import TelegramPresentationData
import TelegramCore
import AccountContext
import PremiumUI

// Premium is a full native intro scroll composition, not an ItemList header item.
// The caller owns the existing preference callbacks and account-scoped state feed.
func jerkgramLocalPremiumSettingsController(
    context: AccountContext,
    title: String,
    initial: [JerkgramLocalPremiumSection],
    updates: Signal<[JerkgramLocalPremiumSection], NoError>,
    onWillAppear: @escaping () -> Void = {},
    action: @escaping (String, Bool?) -> Void
) -> ViewController {
    let controller = JerkgramLocalPremiumScreen(context: context, title: title, initial: initial, updates: updates, action: action)
    controller.onWillAppear = onWillAppear
    return controller
}

func jerkgramLocalPremiumSections(context: AccountContext, state: GhostBaseSettingsState, strings: JerkgramStrings, isBotAccount: Bool) -> [JerkgramLocalPremiumSection] {
    let ru = strings.languageCode.hasPrefix("ru")
    let enabled = JerkgramLocalPremiumPolicy.enabled
    let appearance = context.jerkgramLocalAppearance.snapshot
    var appearanceRows: [JerkgramLocalPremiumRow] = [
        .init(key: JerkgramAppIconAccess.preferenceKey, title: JerkgramAppIconAccess.title(languageCode: strings.languageCode), value: JerkgramAppIconAccess.storedUnlockEnabled, enabled: enabled)
    ]
    if !isBotAccount {
        appearanceRows += [
            .init(key: "jerkgram.LocalPremium.EmojiStatus", title: ru ? "Эмодзи-статусы" : "Emoji Statuses", value: appearance.settings.emojiEnabled, enabled: enabled),
            .init(key: "jerkgram.LocalPremium.ProfileColors", title: ru ? "Цвета профиля, имени и фонов" : "Profile, Name and Background Colors", value: appearance.settings.colorsEnabled, enabled: enabled)
        ]
    }
    let boost = state.downloadBoost == "maximum" ? strings.downloadBoostMaximum : (state.downloadBoost == "medium" ? strings.downloadBoostMedium : strings.downloadBoostOff)
    return [
        .init(title: "", footer: strings.localPremiumScopeHint, rows: [
            .init(key: JerkgramLocalPremiumPolicy.preferenceKey, title: ru ? "Включить локальный Premium" : "Enable Local Premium", value: enabled)
        ]),
        .init(title: strings.appearance, rows: appearanceRows),
        .init(title: ru ? "Загрузки" : "Downloads", footer: strings.downloadBoostHint, rows: [
            .init(key: "downloadBoost", title: strings.downloadBoost + ": " + boost, value: nil, enabled: enabled)
        ]),
        .init(title: ru ? "Остальные возможности" : "Other Features", rows: [
            .init(key: JerkgramSponsoredContentPolicy.preferenceKey, title: strings.removeSponsored, value: state.removeSponsored, enabled: enabled),
            .init(key: JerkgramTranslationSettings.preferenceKey, title: strings.localTranslation, value: state.enhancedTranslation, enabled: enabled),
            .init(key: JerkgramLocalPremiumPolicy.savedTagsKey, title: ru ? "Локальные теги Избранного" : "Local Saved Messages Tags", value: JerkgramLocalPremiumPolicy.storedTagsEnabled(accountPeerId: context.account.peerId.toInt64()), enabled: enabled)
        ])
    ]
}
