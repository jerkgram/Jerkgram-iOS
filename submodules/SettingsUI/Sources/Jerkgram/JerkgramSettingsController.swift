import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import ItemListUI
import PresentationDataUtils
import AccountContext
import AlertUI
import ChatListFilterSettingsHeaderItem

// Only the live navigation stack can own a route. Weak identities prevent
// accidental reuse after logout, account reactivation or a root replacement.
final class JerkgramSettingsRoute {
    weak var root: AnyObject?
    weak var account: AnyObject?
    let page: JerkgramSettingsPage

    init(root: AnyObject, account: AnyObject, page: JerkgramSettingsPage) {
        self.root = root
        self.account = account
        self.page = page
    }

    func matches(root: AnyObject, account: AnyObject, page: JerkgramSettingsPage) -> Bool {
        return self.root === root && self.account === account && self.page == page
    }
}

final class JerkgramPageController: ItemListController {
    var route: JerkgramSettingsRoute?
}

public func jerkgramSettingsIsBotAccount(context: AccountContext, peer: EnginePeer?) -> Bool {
    if case let .user(user) = peer, user.botInfo != nil { return true }
    return UserDefaults.standard.bool(forKey: "jerkgram.BotAccount.\(context.account.jerkgramPreferenceId)")
}

extension JerkgramSettingsPage {
    private static let icons = Dictionary(uniqueKeysWithValues: allCases.map { page -> (JerkgramSettingsPage, UIImage?) in
        let descriptor = page.descriptor
        return (page, renderSettingsIcon(name: descriptor.asset, backgroundColors: [UIColor(rgb: descriptor.color)]))
    })

    public var icon: UIImage? { Self.icons[self] ?? nil }

    public func open(from root: ViewController, context: AccountContext, configureList: @escaping (ItemListController) -> Void, push: (ViewController) -> Void) {
        guard let navigation = root.navigationController as? NavigationController else { return }
        if let page = navigation.viewControllers.last(where: { controller in
            (controller as? JerkgramPageController)?.route?.matches(root: root, account: context, page: self) == true
        }) {
            if navigation.topViewController !== page {
                _ = navigation.popToViewController(page, animated: root.traitCollection.horizontalSizeClass != .regular)
            }
            return
        }
        let list = self.makeList(context: context, configureList: configureList)
        list.route = JerkgramSettingsRoute(root: root, account: context, page: self)
        configureList(list)
        push(list)
    }

    private func makeList(context: AccountContext, configureList: ((ItemListController) -> Void)?) -> JerkgramPageController {
        switch self {
        case .about: return jerkgramAboutController(context: context)
        case .ghostMode:
            return ghostPage(context: context, configureList: configureList)
        case .protectedContent, .mediaStories:
            return contentPage(context: context, page: self, configureList: configureList)
        case .home:
            return homePage(context: context, configureList: configureList)
        case .messages:
            return messagesPage(context: context, configureList: configureList)
        case .appearance:
            return appearancePage(context: context)
        }
    }
}

private func jerkgramDurationTitle(_ value: JerkgramHistoryDuration, strings: JerkgramStrings) -> String {
    switch value {
    case .disabled: return strings.disabled
    case .days7: return strings.days(7)
    case .days30: return strings.days(30)
    case .days90: return strings.days(90)
    case .forever: return strings.forever
    }
}

private func jerkgramMediaLimitTitle(_ value: JerkgramMediaByteLimit, strings: JerkgramStrings) -> String {
    switch value {
    case .disabled: return strings.disabled
    case .megabytes250: return "250 MB"
    case .megabytes500: return "500 MB"
    case .gigabytes1: return "1 GB"
    case .gigabytes2: return "2 GB"
    case .gigabytes5: return "5 GB"
    case .unlimited: return strings.unlimited
    }
}

private func ruleDurationTitle(_ strings: JerkgramStrings) -> String {
    strings.languageCode.hasPrefix("ru") ? "Срок хранения истории сообщений" : "Message History Duration"
}

private func archiveRules(_ account: Account, _ config: JerkgramRetentionConfiguration?) -> JerkgramRetentionConfiguration? {
    guard account.jerkgramArchiveAccessAllowed else {
        return nil
    }
    return config
}

private func ruleSheet(context: AccountContext, controller: ViewController, chatId: Int64?, duration: Bool) {
    let store = context.account.jerkgramOptions.retention
    guard let config = archiveRules(context.account, store.current) else { return }
    let profile = JerkgramSettingsProfile.sharedPrefix(accountId: config.accountPeerId)
    let data = context.sharedContext.currentPresentationData.with { $0 }
    let strings = data.strings.jerkgram
    let sheet = ActionSheetController(presentationData: data)
    let selected = config.chatOverrides.first { $0.chatPeerId == chatId }
    var choices: [ActionSheetItem] = []
    func add(_ title: String, _ checked: Bool, _ history: JerkgramHistoryDuration?, _ media: JerkgramMediaByteLimit?) {
        choices.append(ActionSheetCheckboxItem(title: title, label: "", value: checked, action: { [weak sheet, weak controller] _ in
            sheet?.dismissAnimated()
            guard let controller, controller.navigationController != nil else { return }
            guard context.account.jerkgramArchiveAccessAllowed, config == store.current,
                  profile == JerkgramSettingsProfile.sharedPrefix(accountId: config.accountPeerId),
                  store.update(confirming: duration ? .history : .media, { value in
                if let chatId {
                    value.updateChat(chatId) { rule in
                        if duration { rule.historyDuration = history } else { rule.mediaByteLimit = media }
                    }
                } else if let history {
                    value.accountPolicy.historyDuration = history
                } else if let media {
                    value.accountPolicy.mediaByteLimit = media
                }
            }) else {
                let text = strings.languageCode.hasPrefix("ru") ? "Не удалось сохранить правило." : "Could not save this rule."
                controller.present(textAlertController(context: context, title: nil, text: text,
                    actions: [TextAlertAction(type: .defaultAction, title: data.strings.Common_OK, action: {})]), in: .window(.root))
                return
            }
        }))
    }
    if chatId != nil {
        add(strings.languageCode.hasPrefix("ru") ? "По общей настройке" : "Use Account Setting",
            duration ? selected?.historyDuration == nil : selected?.mediaByteLimit == nil, nil, nil)
    }
    if duration {
        let current = chatId == nil ? config.accountPolicy.historyDuration : selected?.historyDuration
        for period in JerkgramHistoryDuration.allCases { add(jerkgramDurationTitle(period, strings: strings), current == period, period, nil) }
    } else {
        let current = chatId == nil ? config.accountPolicy.mediaByteLimit : selected?.mediaByteLimit
        for size in JerkgramMediaByteLimit.allCases { add(jerkgramMediaLimitTitle(size, strings: strings), current == size, nil, size) }
    }
    sheet.setItemGroups([ActionSheetItemGroup(items: choices), ActionSheetItemGroup(items: [
        ActionSheetButtonItem(title: data.strings.Common_Cancel, action: { [weak sheet] in sheet?.dismissAnimated() })
    ])])
    controller.present(sheet, in: .window(.root))
}

private func chatRulePage(context: AccountContext, chatId: Int64) -> JerkgramPageController {
    let store = context.account.jerkgramOptions.retention
    let rows = store.changes |> map { config -> RowBuilder in
        return { data in
            let strings = data.strings.jerkgram
            guard let (capture, policy) = archiveRules(context.account, config)?.effectivePolicy(chatPeerId: chatId) else {
                return [Row(5, 0, strings.archiveErrorGeneric, .hint)]
            }
            return [
                Row(0, 0, strings.perChatRules, .header),
                Row(1, 0, strings.saveThisChat, .toggle(.chatCapture, capture)),
                Row(2, 0, ruleDurationTitle(strings), .rule(jerkgramDurationTitle(policy.historyDuration, strings: strings))),
                Row(3, 0, strings.recoveredMediaLimit, .rule(jerkgramMediaLimitTitle(policy.mediaByteLimit, strings: strings))),
                Row(4, 0, strings.chatRuleHint(chatId), .hint)
            ]
        }
    }
    return pageController(context: context, page: .home, nestedTitle: { $0.perChatRules }, rows: rows, perform: { controller, id in
        ruleSheet(context: context, controller: controller, chatId: chatId, duration: id == 2)
    }, update: { _, enabled in
        guard context.account.jerkgramArchiveAccessAllowed else { return }
        store.update { $0.updateChat(chatId) { $0.captureEnabled = enabled } }
    }, confirmed: { _ in archiveRules(context.account, store.current)?.effectivePolicy(chatPeerId: chatId).0 }, refresh: { store.refresh() })
}

private func transferPage(context: AccountContext, configureList: ((ItemListController) -> Void)?) -> JerkgramPageController {
    let transfer = PersonalSettingsTransfer(context: context)
    let store = context.account.jerkgramOptions.retention
    let rows = combineLatest(transfer.storage, store.changes, transfer.cleaning) |> map { storage, config, cleaning -> RowBuilder in
        return { data in
            let strings = JerkgramSettingsStrings(language: data.strings.baseLanguageCode)
            let labels = data.strings.jerkgram
            var rows: [Row] = []
            let unavailable = storage.ownerUnavailable || !context.account.jerkgramArchiveAccessAllowed
            if !unavailable, let display = storage.measurement {
                let measured = display.selectable
                rows.append(Row(0, 0, "", .storage(measured, cleaning)))
                let kept = [
                    (strings.russian ? "медиа" : "media", display.keptMediaBytes),
                    (strings.russian ? "история сообщений" : "message history", display.keptMessageBytes),
                    (strings.russian ? "история профилей" : "profile history", display.keptProfileBytes)
                ].compactMap { title, bytes in
                    bytes > 0 ? "\(title) — \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))" : nil
                }
                if !kept.isEmpty {
                    let sizes = kept.joined(separator: ", ")
                    let text = strings.russian
                        ? "Вне очистки остаются служебные или непроверенные данные (\(sizes)). Они не входят в выбранный объём."
                        : "Service data and items that could not be verified (\(sizes)) are kept and excluded from the selected size."
                    rows.append(Row(1, 0, text, .hint))
                }
                if measured.profileHistoryBytes > 0 || display.keptProfileBytes > 0 {
                    let database = ByteCountFormatter.string(fromByteCount: measured.profileDatabaseBytes, countStyle: .file)
                    let journal = ByteCountFormatter.string(fromByteCount: measured.profileJournalBytes, countStyle: .file)
                    let auxiliary = ByteCountFormatter.string(fromByteCount: measured.profileAuxiliaryBytes, countStyle: .file)
                    rows.append(Row(2, 0, strings.russian ? "История профилей: база \(database), журнал SQLite \(journal), другие файлы \(auxiliary). Это размеры файлов на устройстве; размер экспортированного архива может отличаться." : "Profile history: database \(database), SQLite journal \(journal), other files \(auxiliary). These are local file sizes; the exported archive size can differ.", .hint))
                }
            }
            if !unavailable {
                rows.append(Row(10, 1, labels.retentionRules, .header))
                if let policy = archiveRules(context.account, config)?.accountPolicy {
                    rows += [
                        Row(11, 1, ruleDurationTitle(labels), .rule(jerkgramDurationTitle(policy.historyDuration, strings: labels))),
                        Row(12, 1, labels.recoveredMediaLimit, .rule(jerkgramMediaLimitTitle(policy.mediaByteLimit, strings: labels))),
                        Row(13, 1, labels.archiveSecretChats, .toggle(.secretChats, policy.archiveSecretChats)),
                        Row(14, 1, labels.perChatRules, .rule("", opensChat: true))
                    ]
                    if policy.historyDuration == .forever && policy.mediaByteLimit == .unlimited {
                        rows.append(Row(15, 1, labels.foreverUnlimitedWarning, .hint))
                    }
                } else {
                    rows.append(Row(16, 1, labels.archiveErrorGeneric, .hint))
                }
            }
            if !unavailable, storage.measurement?.selectable.incomplete == true {
                rows.append(Row(20, 2, strings.russian ? "Часть файлов недоступна. Показан неполный объём." : "Some files are unavailable. The measured size is incomplete.", .hint))
            }
            rows.append(Row(30, 3, labels.backup, .header))
            rows.append(Row(31, 3, labels.exportArchive, .archiveAction))
            rows.append(Row(32, 3, labels.importArchive, .archiveAction))
            rows.append(Row(33, 3, labels.backupAccountHint(context.account.peerId.toInt64()), .hint))
            if JerkgramSettingsProfile.sharedPrefix(accountId: context.account.jerkgramPreferenceId) != nil {
                rows.append(Row(34, 3, strings.russian
                    ? "Архив содержит личные настройки этого аккаунта. Чтобы увидеть их после импорта, выключите общие настройки."
                    : "The archive contains this account’s personal settings. Turn off shared settings to see them after import.", .hint))
            }
            if unavailable {
                rows.append(Row(35, 4, strings.russian
                    ? "Локальный архив недоступен для этого сеанса. Сохранённые файлы не удалены."
                    : "The local archive is unavailable for this session. Existing files have not been deleted.", .hint))
            } else {
                if store.confirmationNeeded {
                    rows.append(Row(35, 4, strings.russian ? "Подтвердите сроки хранения истории сообщений и лимит медиа для этого аккаунта, чтобы включить автоматическую очистку. Старые данные сохраняются до подтверждения." : "Confirm the message-history duration and media limit for this account to enable automatic cleanup. Existing data is retained until confirmed.", .hint))
                }
                if let capture = storage.captureStatus, capture.storageUnavailable || capture.droppedNewEvents > 0 {
                    var warning: String
                    if capture.storageUnavailable {
                        warning = strings.russian
                            ? "Хранилище истории временно недоступно. Ранее сохранённые данные не удалены."
                            : "History storage is temporarily unavailable. Previously committed data has not been deleted."
                    } else {
                        warning = strings.russian
                            ? "В этом сеансе возникал сбой записи истории."
                            : "History capture encountered a write failure in this session."
                    }
                    if capture.droppedNewEvents > 0 {
                        warning += strings.russian
                            ? " Новые записи, не сохранённые после сбоя: \(capture.droppedNewEvents)."
                            : " New captures not persisted after the failure: \(capture.droppedNewEvents)."
                    }
                    rows.append(Row(36, 5, warning, .hint))
                }
                if let verification = storage.verification {
                    let status: String
                    switch verification {
                    case .matching:
                        status = strings.russian ? "Запись об импорте осталась. Операция в базе завершена, настройки совпадают с файлом." : "The import marker remains. The database operation completed and settings match the file."
                    case .changed:
                        status = strings.russian ? "Настройки отличаются от последнего импорта. Они могли измениться позже или не сохраниться. Проверьте их перед повтором." : "Settings differ from the last import. They may have changed later or failed to persist. Check them before retrying."
                    case .unavailable:
                        status = strings.russian ? "Не удалось проверить результат импорта. Проверьте данные перед повтором." : "Could not verify the last import. Check your data before retrying."
                    }
                    rows.append(Row(40, 6, status, .hint))
                    if storage.canRecover {
                        let title = verification == .matching
                            ? (strings.russian ? "Завершить импорт" : "Finish Import")
                            : (strings.russian ? "Повторно применить настройки" : "Reapply Imported Settings")
                        rows.append(Row(41, 6, title, .link("")))
                    }
                } else if let phase = storage.phase {
                    let status: String
                    switch phase {
                    case .mutationStarted:
                        status = strings.russian ? "Импорт прерван. Некоторые настройки могли измениться." : "Import interrupted. Some settings may have changed."
                    case .storesApplied:
                        status = strings.russian ? "Импорт не завершён. Проверьте настройки, папки и метки." : "Import unfinished. Check settings, folders and tags."
                    case .foldersApplied:
                        status = strings.russian ? "Изменения были применены, но запись об импорте осталась. Проверьте данные." : "Changes were applied, but the import marker remains. Check your data."
                    }
                    rows.append(Row(40, 6, status + (strings.russian ? " Для повтора снова выберите файл и подтвердите изменения." : " To retry, select the file again and confirm changes."), .hint))
                }
                if storage.bytes > 0 {
                    rows.append(Row(42, 6, strings.russian ? "Временные файлы импорта" : "Temporary Import Files", .link(strings.byteCount(storage.bytes))))
                }
                if storage.incomplete {
                    rows.append(Row(43, 6, strings.russian ? "Некоторые временные файлы не удалось проверить." : "Some temporary files could not be checked.", .hint))
                }
                if storage.legacyImportPending {
                    rows.append(Row(44, 7, strings.russian ? "Импорт мог быть прерван. Повторите импорт исходного файла для завершения; ранее очищенные данные не восстанавливаются автоматически." : "An import may have been interrupted. Re-select the original file to finish; cleared data is never restored automatically.", .hint))
                }
                if let pending = storage.pendingClear {
                    if !pending.isEmpty {
                        let names = PersonalSettingsTransfer.categoryNames(pending, russian: strings.russian)
                        if storage.profileRecoveryUnresolved {
                            rows.append(Row(45, 8, strings.russian
                                ? "Очистка могла прерваться (\(names)). При следующем запуске Jerkgram может завершить ранее подтверждённое удаление истории профилей. До этого перенос профилей может быть недоступен."
                                : "A clear may have been interrupted (\(names)). Jerkgram may finish the confirmed profile history deletion at the next launch. Profile transfers may be unavailable until then.", .hint))
                        } else {
                            rows.append(Row(45, 8, strings.russian
                                ? "Предыдущая очистка могла прерваться (\(names)). При необходимости выберите данные для очистки заново."
                                : "An earlier clear may have been interrupted (\(names)). If needed, select the data to clear again.", .hint))
                        }
                        if !storage.emptyPending.isEmpty {
                            rows.append(Row(46, 8, strings.russian ? "Завершить прерванную очистку" : "Finish Interrupted Clear", .link("")))
                        }
                        if pending != storage.emptyPending && !storage.profileRecoveryUnresolved {
                            rows.append(Row(47, 8, strings.russian ? "Закрыть уведомление об очистке" : "Dismiss Clear Notice", .link("")))
                        }
                    }
                } else {
                    rows.append(Row(45, 8, strings.russian
                        ? "Не удалось проверить статус предыдущей очистки."
                        : "Could not check the status of the previous clear.", .hint))
                }
            }
            return rows
        }
    }
    return pageController(context: context, page: .home, nestedTitle: {
        $0.languageCode.hasPrefix("ru") ? "Хранение и перенос данных" : "Storage and Data Transfer"
    }, rows: rows, perform: { controller, id in
        switch id {
        case 11, 12:
            ruleSheet(context: context, controller: controller, chatId: nil, duration: id == 11)
        case 14:
            let title = context.sharedContext.currentPresentationData.with { $0.strings.jerkgram.perChatRules }
            let picker = context.sharedContext.makePeerSelectionController(PeerSelectionControllerParams(context: context,
                filter: [.removeSearchHeader, .excludeRecent, .doNotSearchMessages], title: title))
            picker.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
            picker.peerSelected = { [weak picker, weak controller] peer, _ in
                guard let controller, let picker, picker.peerSelected != nil,
                      picker.viewIfLoaded?.window != nil, !picker.isBeingDismissed,
                      let navigation = controller.navigationController as? NavigationController,
                      navigation.topViewController === picker,
                      navigation.viewControllers.dropLast().last === controller else { return }
                picker.peerSelected = nil
                let child = chatRulePage(context: context, chatId: peer.id.toInt64())
                configureList?(child)
                navigation.replaceTopController(child, animated: true)
            }
            controller.push(picker)
        case 31, 32: transfer.start(from: controller, importing: id == 32)
        case 41: transfer.confirmRecovery(from: controller)
        case 42: transfer.confirmCleanup(from: controller)
        case 46: transfer.confirmEmptyClear(from: controller)
        case 47: transfer.confirmDismissClear(from: controller)
        default: break
        }
    }, transfer: transfer, update: { _, enabled in
        guard context.account.jerkgramArchiveAccessAllowed else { return }
        store.update { $0.accountPolicy.archiveSecretChats = enabled }
    }, confirmed: { _ in archiveRules(context.account, store.current)?.accountPolicy.archiveSecretChats }, refresh: {
        store.refresh()
        transfer.watchStorage()
    })
}

private func messagesPage(context: AccountContext, configureList: ((ItemListController) -> Void)?) -> JerkgramPageController {
    let preference = (context as? JerkgramSendStyleProviding)?.jerkgramSendStyle ?? JerkgramSendStylePreference(accountPeerId: context.account.jerkgramPreferenceId)
    let visibility = (context as? JerkgramGroupVisibilityProviding)?.jerkgramGroupVisibility
    let choices: Signal<JerkgramGroupVisibility.Selection?, NoError> = visibility.map { preference in
        preference.changes |> map { Optional($0) }
    } ?? .single(nil)
    let options = context.account.jerkgramOptions
    let history = ValuePromise(false, ignoreRepeated: true)
    var showingHistory = false
    // A settings import can disable edit history while the preview is open.
    // Close it on the next authoritative change as well as on a local toggle.
    let observed = options.changes
    |> deliverOnMainQueue
    |> beforeNext { stored in
        if showingHistory && !stored.contains(.showEditHistory) {
            showingHistory = false
            history.set(false)
        }
    }
    let rows = combineLatest(preference.changes, choices, observed, history.get(), options.retention.changes)
    |> map { raw, selected, stored, expanded, policy -> RowBuilder in
        return { data in
            let strings = data.strings.jerkgram
            let ru = strings.languageCode.hasPrefix("ru")
            let detailed = stored.contains(.showEditHistory) && expanded
            var result: [Row] = [
                Row(0, 0, detailed ? strings.messageHistory : (ru ? "Пример сообщений" : "Message Preview"), .header),
                Row(1, 0, "", .preview(deleted: stored.contains(.showDeleted), edited: stored.contains(.showEditHistory), portable: stored.contains(.deletedPortableReplies), showingHistory: detailed))
            ]
            if stored.contains(.showEditHistory) && !detailed {
                result.append(Row(2, 0, ru ? "Удерживайте изменённое сообщение, чтобы открыть историю изменений." : "Touch and hold the edited message to open its edit history.", .hint))
            }
            func option(_ id: Int32, _ section: Int32, _ key: JerkgramOption, _ label: String) -> Row {
                Row(id, section, label, .toggle(.option(key), stored.contains(key)))
            }
            let language = data.strings.baseLanguageCode
            result.append(contentsOf: [
                Row(10, 1, strings.deletedMessages, .header),
                option(11, 1, .saveDeleted, strings.saveDeletedMessages),
                option(12, 1, .showDeleted, ru ? strings.showDeletedMessages : strings.deletedMessages),
                option(13, 1, .preserveDeletedMedia, strings.saveDeletedMedia),
                Row(14, 1, strings.savedDataHint, .hint),
                Row(20, 2, strings.editHistory, .header),
                option(21, 2, .saveEditHistory, strings.saveEditHistory),
                option(22, 2, .showEditHistory, strings.editHistory),
                Row(29, 3, strings.textSending, .header),
                option(30, 3, .formattingToolbar, ru ? "Панель форматирования" : "Formatting Toolbar"),
                Row(31, 3, strings.sendStyle, .link(JerkgramSendStyle.title(raw: raw, language: language), style: JerkgramSendStyle(rawValue: raw) ?? .normal)),
                Row(32, 3, strings.sendStyleHint, .hint),
                option(33, 4, .disableMarkdown, ru ? "Отключить Markdown" : "Disable Markdown"),
                Row(34, 4, ru ? "При вводе и вставке обычного текста все символы разметки останутся как есть. Выделить текст можно через меню или панель форматирования." : "Keep all markup characters as written when typing or pasting plain text. You can still format text using the menu or toolbar.", .hint),
                Row(35, 5, ru ? "Жесты" : "Gestures", .header),
                option(36, 5, .doubleTapEdit, ru ? "Правка двойным касанием" : "Double Tap to Edit"),
                Row(37, 5, ru ? "Дважды коснитесь своего сообщения, чтобы изменить его. Для остальных сообщений сохранится быстрая реакция." : "Double-tap your own message to edit it. Other messages keep the quick reaction.", .hint),
                Row(40, 6, strings.deletedReplies, .header),
                option(41, 6, .deletedPortableReplies, strings.portableReply),
                Row(42, 6, strings.portableReplyHint, .hint),
                Row(50, 7, ru ? "Чаты" : "Chats", .header),
                Row(51, 7, ru ? "Оставлять чаты после исключения" : "Keep Chats After Removal", .toggle(.retainChats, policy?.accountPolicy.retainExcludedChats == true, enabled: policy != nil)),
                Row(52, 7, ru ? "Исключения авторов" : "Author Exceptions", .link("")),
                option(53, 7, .wideChannelPosts, ru ? "Широкие посты в каналах" : "Wide Channel Posts"),
                Row(54, 7, ru ? "Посты занимают место боковой кнопки пересылки. Переслать пост можно через меню сообщения." : "Posts use the space of the side arrow. You can still forward a post from its message menu.", .hint),
                option(55, 8, .hideChatListStories, ru ? "Скрыть истории над чатами" : "Hide Stories Above Chats"),
                Row(56, 8, ru ? "Истории по-прежнему можно смотреть в профилях." : "You can still view stories in profiles.", .hint),
                option(57, 9, .hideRecordingButton, ru ? "Скрыть кнопку записи" : "Hide Recording Button"),
                Row(58, 9, ru ? "Кнопка записи голосовых сообщений и кружков исчезнет из пустого поля ввода." : "Hide the voice and video message button when the message field is empty.", .hint),
                Row(60, 10, strings.blockedUsers, .header),
                Row(61, 10, strings.hideBlockedMessages, .toggle(.blockedMessages, selected?.messages == true, enabled: selected != nil)),
                Row(62, 10, strings.hideBlockedReactions, .toggle(.blockedReactions, selected?.reactions == true, enabled: selected != nil)),
                Row(70, 11, ru ? "Экспериментальная отправка" : "Experimental Sending", .header),
                Row(71, 11, ru ? "Отправлять баги" : "Send Bugs", .toggle(.option(.roundVideoPlaceholder), stored.contains(.roundVideoPlaceholder))),
                Row(72, 11, ru ? "Заменяет любое исходящее сообщение чёрным прямоугольным видео, помеченным как кружок 384×384. На старых или несовместимых клиентах может появиться предложение обновить Telegram." : "Replaces every outgoing message with a black rectangular video marked as a 384×384 video note. Older or incompatible clients may show a prompt to update Telegram.", .hint)
            ])
            return result
        }
    }
    return pageController(context: context, page: .messages, rows: rows, route: { id in
        if id == 1 {
            guard options.current.contains(.showEditHistory) else { return nil }
            showingHistory.toggle()
            history.set(showingHistory)
            return nil
        }
        if id == 52 {
            let target = jerkgramAuthorExceptionsController(context: context)
            if let list = target as? ItemListController { configureList?(list) }
            return target
        }
        guard id == 31 else { return nil }
        let list = jerkgramSendStyleController(context: context, preference: preference)
        configureList?(list)
        return list
    }, update: { key, enabled in
        switch key {
        case .blockedMessages: visibility?.setMessages(enabled)
        case .blockedReactions: visibility?.setReactions(enabled)
        case .retainChats: options.retention.setRetainedChats(enabled)
        case let .option(option): options.set(option, enabled: enabled)
        default: break
        }
    }, confirmed: { key in
        switch key {
        case .blockedMessages: return visibility?.current.messages
        case .blockedReactions: return visibility?.current.reactions
        case .retainChats: return options.retention.current?.accountPolicy.retainExcludedChats
        case let .option(option): return options.current.contains(option)
        default: return nil
        }
    }, refresh: {
        preference.refresh()
        visibility?.refresh()
        options.retention.refresh()
    })
}

private func appearancePage(context: AccountContext) -> JerkgramPageController {
    let glass = context.jerkgramGlass
    let seconds = JerkgramMessageSecondsPreference.forContext(context)
    let memory = JerkgramMemoryPreference.forContext(context)
    let phone = JerkgramOwnPhonePreference.preference(context)
    let rows = combineLatest(glass.editingValues, seconds.changes, memory.changes, phone?.changes ?? .single(false))
    |> map { selection, secondsEnabled, memoryEnabled, hidden -> RowBuilder in
        return { data in
            let strings = data.strings.jerkgram
            let ru = strings.languageCode.hasPrefix("ru")
            return [
                Row(0, 0, strings.profileBackground, .header),
                Row(1, 0, strings.profileBackgroundEffect, .toggle(.glass, selection.enabled)),
                Row(2, 0, strings.preferAvatarAsBackground, .toggle(.child(.avatar), selection[.avatar])),
                Row(3, 0, strings.animatedBackground, .toggle(.child(.animated), selection[.animated])),
                Row(4, 0, strings.colorTint, .toggle(.child(.tint), selection[.tint])),
                Row(5, 0, strings.reducedBlur, .toggle(.child(.reduced), selection[.reduced])),
                Row(6, 1, ru ? "Персонализация" : "Personalization", .header),
                Row(7, 1, ru ? "Окружающие эффекты" : "Ambient Effects", .link("")),
                Row(8, 1, ru ? "Украшения профиля" : "Profile Decorations", .link("")),
                Row(9, 1, ru ? "Нижняя панель" : "Tab Bar", .link("")),
                Row(10, 1, ru ? "Шрифты" : "Fonts", .link("")),
                Row(11, 2, strings.interface, .header),
                Row(12, 2, strings.translucentSettings, .toggle(.child(.settings), selection[.settings])),
                Row(13, 2, strings.messageSeconds, .toggle(.seconds, secondsEnabled)),
                Row(14, 2, strings.hideMyPhone, .toggle(.phone, hidden)),
                Row(15, 2, strings.showRamUnderClock, .toggle(.memory, memoryEnabled)),
                Row(16, 2, strings.hidePhoneHint, .hint)
            ]
        }
    }
    return pageController(context: context, page: .appearance, rows: rows, route: { id in
        switch id {
        case 7: return winterSettingsController(context: context)
        case 8: return winterDecorationsController(context: context)
        case 9: return jerkgramTabBarController(context: context)
        case 10: return jerkgramFontsController(context: context)
        default: return nil
        }
    }, update: { key, value in
        switch key {
        case .glass: glass.setEnabled(value)
        case let .child(option): glass.set(option, enabled: value)
        case .seconds: seconds.setEnabled(value)
        case .phone: phone?.setHidden(value)
        case .memory: memory.setEnabled(value)
        case .player, .automaticCovers, .sharedSettings, .blockedMessages, .blockedReactions, .retainChats, .secretChats, .chatCapture, .option, .ghost, .activity: break
        }
    }, confirmed: { key in
        switch key {
        case .glass: return glass.current
        case let .child(option): return glass.currentSelection[option]
        case .seconds: return seconds.current
        case .phone: return phone?.hidden
        case .memory: return memory.current
        case .player, .automaticCovers, .sharedSettings, .blockedMessages, .blockedReactions, .retainChats, .secretChats, .chatCapture, .option, .ghost, .activity: return nil
        }
    }, refresh: {
        glass.refresh()
        seconds.refresh()
        memory.refresh()
        phone?.refresh()
    })
}


private enum SwitchKey: Equatable {
    case player, automaticCovers, sharedSettings
    case glass, seconds, phone, memory, blockedMessages, blockedReactions
    case child(ProfileBackgroundOption)
    case option(JerkgramOption)
    case ghost, retainChats, secretChats, chatCapture
    case activity(JerkgramGhostFlag)
}

private enum Destination: Equatable {
    case stars, gram, localPremium, transfer

    var icon: UIImage? {
        switch self {
        case .stars: return PresentationResourcesSettings.stars
        case .gram: return PresentationResourcesSettings.ton
        case .localPremium: return PresentationResourcesSettings.premium
        case .transfer: return nil
        }
    }
}

private struct Row: ItemListNodeEntry {
    enum Content: Equatable {
        case header, hint, action, archiveAction
        case storage(JerkgramLocalStorageMeasurement, Bool)
        case rule(String, opensChat: Bool = false)
        case link(String, style: JerkgramSendStyle? = nil)
        case toggle(SwitchKey, Bool, enabled: Bool = true)
        case expand(SwitchKey, value: Bool, expanded: Bool)
        case disclosure(expanded: Bool?, enabled: Bool)
        case destination(Destination, String)
        case animation
        case preview(deleted: Bool, edited: Bool, portable: Bool, showingHistory: Bool)
    }

    let stableId: Int32
    let section: ItemListSectionId
    let title: String
    let content: Content

    init(_ id: Int32, _ section: ItemListSectionId, _ title: String, _ content: Content) {
        self.stableId = id
        self.section = section
        self.title = title
        self.content = content
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.stableId < rhs.stableId }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! PageActions
        switch self.content {
        case .header:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: self.title.uppercased(), multiline: true, sectionId: self.section)
        case .hint:
            return ItemListTextItem(presentationData: presentationData, text: .plain(self.title), sectionId: self.section)
        case let .link(label, style):
            let size = presentationData.fontSize.itemListBaseFontSize
            let colors = presentationData.theme.list
            // The native row uses the plain title and value for VoiceOver even when styled.
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass, title: self.title,
                attributedTitle: NSAttributedString(string: self.title, attributes: [.font: Font.regular(size), .foregroundColor: colors.itemPrimaryTextColor]),
                label: label, attributedLabel: style?.detailLabel(label, color: colors.itemSecondaryTextColor),
                labelStyle: .text,
                sectionId: self.section, style: .blocks, action: { actions.open(self.stableId) }
            )
        case let .rule(value, opensChat):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                label: value, labelStyle: .multilineDetailText, sectionId: self.section, style: .blocks,
                disclosureStyle: opensChat ? .arrow : .none, action: { actions.open(self.stableId) })
        case let .storage(measurement, cleaning):
            let separator = actions.context.sharedContext.currentPresentationData.with { $0.dateTimeFormat.decimalSeparator }
            return JerkgramStorageSettingsHeaderItem(theme: presentationData.theme, strings: presentationData.strings,
                decimalSeparator: separator, measurement: measurement, isCleaning: cleaning, cleanup: actions.cleanup)
        case .archiveAction:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                kind: .generic, alignment: .center, sectionId: self.section, style: .blocks, action: { actions.open(self.stableId) })
        case .action:
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                attributedTitle: NSAttributedString(string: self.title, font: Font.regular(presentationData.fontSize.itemListBaseFontSize), textColor: presentationData.theme.list.itemPrimaryTextColor),
                label: "", labelStyle: .text, sectionId: self.section, style: .blocks, disclosureStyle: .none, action: { actions.open(self.stableId) })
        case let .preview(deleted, edited, portable, showingHistory):
            return JerkgramMessagesPreviewItem(context: actions.context,
                presentationData: actions.context.sharedContext.currentPresentationData.with { $0 }.withUpdated(theme: presentationData.theme),
                showDeleted: deleted, showEditHistory: edited, portableReply: portable, sectionId: self.section,
                presentController: { controller in actions.present { controller } },
                showingHistory: showingHistory, openHistory: { actions.open(self.stableId) })
        case .animation:
            return ChatListFilterSettingsHeaderItem(context: actions.context, theme: presentationData.theme, text: "", animation: .autoRemove, sectionId: self.section)
        case let .destination(destination, detail):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: destination.icon, title: self.title,
                attributedTitle: NSAttributedString(string: self.title, font: Font.regular(presentationData.fontSize.itemListBaseFontSize), textColor: presentationData.theme.list.itemPrimaryTextColor),
                label: detail, labelStyle: destination == .gram || destination == .stars ? .multilineDetailText : .text,
                sectionId: self.section, style: .blocks, disclosureStyle: .arrow, action: { actions.open(self.stableId) })
        case let .disclosure(expanded, enabled):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                attributedTitle: NSAttributedString(string: self.title, font: Font.regular(presentationData.fontSize.itemListBaseFontSize), textColor: enabled ? presentationData.theme.list.itemPrimaryTextColor : presentationData.theme.list.itemDisabledTextColor),
                enabled: enabled, label: "", sectionId: self.section, style: .blocks, action: {
                    if enabled { actions.open(self.stableId) }
                }, inlineDisclosureExpanded: expanded)
        case let .expand(key, value, expanded):
            let ru = presentationData.strings.jerkgram.languageCode == "ru"
            let item = ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: self.title, value: value,
                maximumNumberOfLines: 0, sectionId: self.section, style: .blocks,
                updated: { actions.update?(key, $0) }, action: { actions.update?(key, !value) },
                inlineDisclosureExpanded: expanded, inlineDisclosureAction: { actions.open(self.stableId) },
                inlineDisclosureAccessibilityLabel: expanded ? (ru ? "Свернуть параметры" : "Collapse options") : (ru ? "Раскрыть параметры" : "Expand options"))
            item.confirmedValue = { actions.confirmed?(key) ?? value }
            return item
        case let .toggle(key, value, enabled):
            func submit(_ desired: Bool) {
                guard enabled else { return }
                if key == .sharedSettings {
                    let strings = presentationData.strings
                    let ru = strings.jerkgram.languageCode.hasPrefix("ru")
                    let owner = actions.context.account.jerkgramPreferenceId
                    let expected = JerkgramSettingsProfile.sharedPrefix(accountId: owner)
                    guard (expected == nil) == desired else { return }
                    let title = desired
                        ? (ru ? "Включить общие настройки?" : "Use Shared Settings?")
                        : (ru ? "Вернуть личные настройки?" : "Restore Personal Settings?")
                    let explanation = desired
                        ? (ru ? "Все аккаунты на этом устройстве начнут использовать настройки Jerkgram из текущего аккаунта, включая режим призрака и сроки хранения. У каждого останутся свои исключения, скрытые авторы, правила чатов и разрешения."
                              : "All accounts on this device will use this account’s Jerkgram settings, including Ghost Mode and retention periods. Exceptions, hidden authors, chat rules and permissions stay separate.")
                        : (ru ? "У каждого аккаунта восстановятся прежние личные настройки. Изменения в общем профиле будут потеряны."
                              : "Each account will return to its previous personal settings. Changes made in the shared profile will be discarded.")
                    actions.present {
                        textAlertController(context: actions.context, title: title, text: explanation, actions: [
                            TextAlertAction(type: .genericAction, title: strings.Common_Cancel, action: {}),
                            TextAlertAction(type: .defaultAction, title: desired ? (ru ? "Включить" : "Enable") : (ru ? "Вернуть" : "Restore"), action: {
                                guard expected == JerkgramSettingsProfile.sharedPrefix(accountId: owner) else { return }
                                actions.update?(key, desired)
                            })
                        ])
                    }
                } else if key == .automaticCovers && desired {
                    let strings = presentationData.strings
                    let ru = strings.jerkgram.languageCode.hasPrefix("ru")
                    let message = ru
                        ? "При открытом плеере LRC.RED и MusicBrainz могут получить название трека, исполнителя и доступный ISRC, а Cover Art Archive и Internet Archive — код издания. Сервисам виден ваш IP-адрес. Обложка сохранится на устройстве."
                        : "While the player is open, LRC.RED and MusicBrainz may receive the title, artist and available ISRC. Cover Art Archive and Internet Archive may receive the release ID. These services see your IP address. Artwork is saved on this device."
                    actions.present {
                        textAlertController(context: actions.context, title: ru ? "Подбирать обложки?" : "Find Covers Automatically?", text: message, actions: [
                            TextAlertAction(type: .genericAction, title: strings.Common_Cancel, action: {}),
                            TextAlertAction(type: .defaultAction, title: ru ? "Включить" : "Enable", action: {
                                actions.update?(key, true)
                            })
                        ])
                    }
                } else {
                    actions.update?(key, desired)
                }
            }
            let item = ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                value: value, enableInteractiveChanges: key != .sharedSettings && (key != .automaticCovers || value), enabled: enabled,
                maximumNumberOfLines: 0, sectionId: self.section, style: .blocks, updated: submit, action: { submit(!value) })
            item.confirmedValue = { actions.confirmed?(key) ?? value }
            return item
        }
    }
}

private struct PageActions {
    let context: AccountContext
    let present: (() -> ViewController) -> Void
    let cleanup: (Set<String>) -> Void
    let open: (Int32) -> Void
    let update: ((SwitchKey, Bool) -> Void)?
    let confirmed: ((SwitchKey) -> Bool?)?
}

private typealias RowBuilder = (PresentationData) -> [Row]

private func pageController(context: AccountContext, page: JerkgramSettingsPage, nestedTitle: ((JerkgramStrings) -> String)? = nil, rows: Signal<RowBuilder, NoError>, route: ((Int32) -> ViewController?)? = nil, perform: ((ViewController, Int32) -> Void)? = nil, transfer: PersonalSettingsTransfer? = nil, update: ((SwitchKey, Bool) -> Void)? = nil, confirmed: ((SwitchKey) -> Bool?)? = nil, refresh: (() -> Void)? = nil) -> JerkgramPageController {
    weak var owner: ViewController?
    weak var confirmation: ViewController?
    var awaitingPresentation = false
    let actions = PageActions(context: context, present: { makeAlert in
        guard let owner, owner.viewIfLoaded?.window != nil else { return }
        // A row tap and a switch event can arrive before consent changes
        // the value. Coalesce them through presentation and the entire
        // visible interval, including interactive cancellation.
        if let confirmation, awaitingPresentation || confirmation.viewIfLoaded?.window != nil { return }
        let alert = makeAlert()
        confirmation = alert
        awaitingPresentation = true
        owner.present(alert, in: .window(.root), completion: { [weak alert] in
            if let alert, confirmation === alert { awaitingPresentation = false }
        })
    }, cleanup: { categories in
        if let page = owner { transfer?.confirmHistoryCleanup(from: page, categories: categories) }
    }, open: { id in
        guard let owner, let navigation = owner.navigationController as? NavigationController,
              navigation.topViewController === owner else { return }
        if let perform {
            perform(owner, id)
            return
        }
        if let route {
            if let target = route(id) { navigation.pushViewController(target) }
            return
        }
    }, update: update, confirmed: confirmed)
    let signal = combineLatest(context.sharedContext.presentationData, rows)
    |> deliverOnMainQueue
    |> map { data, build -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let presentation = ItemListPresentationData(data)
        let state = ItemListControllerState(presentationData: presentation, title: .text(nestedTitle?(data.strings.jerkgram) ?? page.navigationTitle(data.strings.jerkgram)), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        let entries = build(data)
        assert(zip(entries, entries.dropFirst()).allSatisfy { $0.stableId < $1.stableId && $0.section <= $1.section })
        let list = ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks, animateChanges: false)
        return (state, (list, actions))
    }
    let controller = JerkgramPageController(context: context, state: signal)
    owner = controller
    controller.didAppear = { _ in refresh?() }
    if let transfer { controller.didDisappear = { _ in transfer.leaveStorage() } }
    return controller
}

private final class SharedSettingsEditor {
    weak var page: JerkgramPageController?
    private var preparing: PersonalSettingsTransfer.ConfirmationAccess?

    func cancel() {
        self.preparing?.cancel()
        self.preparing = nil
    }

    func set(_ enabled: Bool, context: AccountContext) {
        let accountId = context.account.jerkgramPreferenceId
        let record = context.account.id.int64
        let expected = JerkgramSettingsProfile.sharedPrefix(accountId: accountId)
        guard self.preparing == nil, accountId > 0, (expected == nil) == enabled else { return }
        let access = PersonalSettingsTransfer.ConfirmationAccess()
        self.preparing = access
        let shared = context.sharedContext
        let active = combineLatest(shared.activeAccountContexts, shared.appLockContext.isPasscodeLocked, shared.applicationBindings.applicationInForeground)
        |> map { [weak context] accounts, locked, foreground -> Bool in
            guard let context, foreground, !locked, accounts.primary === context else { return false }
            return accounts.accounts.contains(where: { $0.0 == context.account.id && $0.1 === context })
        }
        let finish: (String?) -> Void = { [weak self, weak context] winter in
            guard let self, self.preparing === access else { return }
            defer { self.cancel() }
            guard access.allowed, let page = self.page, let context, page.viewIfLoaded?.window != nil,
                  (page.navigationController as? NavigationController)?.topViewController === page,
                  context.account.id.int64 == record, context.account.jerkgramPreferenceId == accountId,
                  JerkgramSettingsProfile.sharedPrefix(accountId: accountId) == expected else { return }
            let appearance = context.jerkgramLocalAppearance.snapshot
            let seed = winter.flatMap { choice -> [String: Any]? in
                guard appearance.storageReadable else { return nil }
                return PersonalSettingsArchive.sharedSeed(accountId: accountId, record: record, winter: choice,
                    reusing: context.account.jerkgramOptions.retention,
                    appearance: .init(emoji: appearance.settings.emojiEnabled, colors: appearance.settings.colorsEnabled))
            }
            guard access.allowed, (seed != nil) == enabled,
                  JerkgramSettingsProfile.replace(accountId: accountId, expectedPrefix: expected, seed: seed) else {
                let data = context.sharedContext.currentPresentationData.with { $0 }
                let text = data.strings.jerkgram.languageCode.hasPrefix("ru")
                    ? "Не удалось переключить профиль. Ваши личные настройки сохранены."
                    : "Could not switch profiles. Your personal settings were kept."
                page.present(textAlertController(context: context, title: "Jerkgram", text: text,
                    actions: [TextAlertAction(type: .defaultAction, title: data.strings.Common_OK, action: {})]), in: .window(.root))
                return
            }
        }
        let _ = access.observe(active).startStandalone(next: { ready in
            guard ready, enabled else { finish(nil); return }
            // Read the potentially large winter document on its existing
            // persistence queue. Capture current scalar values only at commit.
            DispatchQueue.global(qos: .userInitiated).async {
                let choice = access.allowed ? WinterSettings.sharedOwnerSeed(record: record, defaults: .standard) : nil
                DispatchQueue.main.async { finish(choice) }
            }
        })
    }
}

private func homePage(context: AccountContext, configureList: ((ItemListController) -> Void)?) -> JerkgramPageController {
    let editor = SharedSettingsEditor()
    let details = ValuePromise(false, ignoreRepeated: true)
    let options = context.account.jerkgramOptions
    let accountId = context.account.jerkgramPreferenceId
    let revision = ValuePromise(false)
    let musicAccount = context.account.id.int64
    let music = Signal<Void, NoError> { subscriber in
        let profile = JerkgramSettingsProfile.observe(.balances) { subscriber.putNext(()) }
        let center = NotificationCenter.default
        let player = center.addObserver(forName: JerkgramMusicPlayer.changed, object: nil, queue: .main) { _ in
            subscriber.putNext(())
        }
        let covers = center.addObserver(forName: JerkgramMusicPlayer.automaticCoversChanged, object: nil, queue: .main) { event in
            if (event.userInfo?["accountId"] as? Int64) == musicAccount { subscriber.putNext(()) }
        }
        subscriber.putNext(())
        return ActionDisposable {
            center.removeObserver(player)
            center.removeObserver(covers)
            withExtendedLifetime(profile) {}
        }
    }
    let rows = combineLatest(options.changes, details.get(), revision.get(), music)
    |> map { enabled, expanded, _, _ -> RowBuilder in
        let starsSelection = JerkgramLocalStarsBalance.selection(accountPeerId: accountId)
        let gramSelection = JerkgramLocalGramBalance.selection(accountPeerId: accountId)
        let starsEnabled = starsSelection.enabled, stars = starsSelection.amount
        let gramEnabled = gramSelection.enabled, gram = gramSelection.amount
        return { data in
            let strings = data.strings.jerkgram
            let ru = strings.languageCode.hasPrefix("ru")
            let master = enabled.contains(.profileEnabled)
            func balance(_ active: Bool, _ value: String) -> String {
                JerkgramLocalBalancePresentation.summary(enabled: active, raw: value, dateTimeFormat: data.dateTimeFormat, languageCode: strings.languageCode)
            }
            var result: [Row] = [
                Row(0, 0, strings.profileInformation, .header),
                Row(1, 0, strings.showProfileInformation, .expand(.option(.profileEnabled), value: master, expanded: expanded))
            ]
            if expanded {
                result.append(Row(2, 0, strings.telegramId, .toggle(.option(.showIds), enabled.contains(.showIds), enabled: master)))
                result.append(Row(3, 0, ru ? "Дата-центр" : "Data Center", .toggle(.option(.showDCs), enabled.contains(.showDCs), enabled: master)))
                result.append(Row(4, 0, strings.registrationDate, .toggle(.option(.showRegistration), enabled.contains(.showRegistration), enabled: master)))
            }
            result.append(contentsOf: [
                Row(10, 1, ru ? "Локальные возможности" : "Local Features", .header),
                Row(11, 1, strings.starsBalance, .destination(.stars, balance(starsEnabled, stars))),
                Row(12, 1, strings.gramBalance, .destination(.gram, balance(gramEnabled, gram))),
                Row(13, 1, strings.localPremium, .destination(.localPremium, "")),
                Row(14, 2, ru ? "Музыка" : "Music", .header),
                Row(15, 2, JerkgramMusicPlayer.heading(russian: ru), .toggle(.player, JerkgramMusicPlayer.isEnabled)),
                Row(16, 2, ru ? "Автоподбор обложек" : "Automatic Cover Art", .toggle(.automaticCovers, JerkgramMusicPlayer.automaticCovers(accountId: musicAccount))),
                Row(17, 3, ru ? "Подтверждения" : "Confirmations", .header),
                Row(18, 3, ru ? "Перед звонком" : "Before Making a Call", .toggle(.option(.confirmOutgoingCall), enabled.contains(.confirmOutgoingCall))),
                Row(19, 3, ru ? "Перед просмотром истории" : "Before Viewing a Story", .toggle(.option(.confirmStoryView), enabled.contains(.confirmStoryView))),
                Row(20, 4, ru ? "Данные" : "Data", .header),
                Row(21, 4, ru ? "Хранение и перенос данных" : "Storage and Data Transfer", .destination(.transfer, ""))
            ])
            if accountId > 0 {
                let shared = JerkgramSettingsProfile.sharedPrefix(accountId: accountId) != nil
                result.append(Row(22, 5, ru ? "Общие настройки для всех аккаунтов" : "Share Settings Across Accounts", .toggle(.sharedSettings, shared)))
                result.append(Row(23, 5, ru
                    ? "У каждого аккаунта останутся свои исключения, скрытые авторы и правила чатов. При выключении вернутся прежние настройки."
                    : "Each account keeps its exceptions, hidden authors and chat rules. Turn this off to restore each account’s previous settings.", .hint))
            }
            return result
        }
    }
    var expanded = false
    let page = pageController(context: context, page: .home, rows: rows, route: { id in
        let child: ViewController
        switch id {
        case 1:
            expanded.toggle()
            details.set(expanded)
            return nil
        case 11: child = jerkgramStarsEditorController(context: context)
        case 12: child = jerkgramGramEditorController(context: context)
        case 13: child = jerkgramLocalPremiumController(context: context)
        case 21: child = transferPage(context: context, configureList: configureList)
        default: return nil
        }
        if let list = child as? ItemListController { configureList?(list) }
        return child
    }, update: { key, enabled in
        if key == .player { JerkgramMusicPlayer.isEnabled = enabled; return }
        if key == .sharedSettings { editor.set(enabled, context: context); return }
        if key == .automaticCovers {
            JerkgramMusicPlayer.setAutomaticCovers(enabled, accountId: musicAccount)
            return
        }
        guard case let .option(option) = key else { return }
        switch option {
        case .confirmOutgoingCall, .confirmStoryView, .profileEnabled: break
        case .showIds, .showDCs, .showRegistration:
            guard options.current.contains(.profileEnabled) else { return }
        default: return
        }
        options.set(option, enabled: enabled)
    }, confirmed: { key in
        if key == .player { return JerkgramMusicPlayer.isEnabled }
        if key == .sharedSettings { return JerkgramSettingsProfile.sharedPrefix(accountId: accountId) != nil }
        if key == .automaticCovers { return JerkgramMusicPlayer.automaticCovers(accountId: musicAccount) }
        guard case let .option(option) = key else { return nil }
        return options.current.contains(option)
    }, refresh: { revision.set(true) })
    editor.page = page
    page.didDisappear = { _ in editor.cancel() }
    return page
}

private func ghostPage(context: AccountContext, configureList: ((ItemListController) -> Void)?) -> JerkgramPageController {
    let accountId = context.account.jerkgramPreferenceId
    let policy = JerkgramGhostModePolicy.shared
    let value = ValuePromise(policy.selection(accountPeerId: accountId), ignoreRepeated: true)
    let details = ValuePromise(false, ignoreRepeated: true)
    var expanded = false
    let rows = combineLatest(value.get(), details.get())
    |> map { selection, expanded -> RowBuilder in
        return { data in ghostRows(data.strings.jerkgram, selection: selection, expanded: expanded) }
    }
    return pageController(context: context, page: .ghostMode, rows: rows, route: { id in
        guard policy.masterEnabled(accountPeerId: accountId) else { return nil }
        if id == 16 {
            expanded.toggle()
            details.set(expanded)
            return nil
        }
        guard id == 41 else { return nil }
        let controller = jerkgramGhostExceptionsController(context: context)
        if let list = controller as? ItemListController { configureList?(list) }
        return controller
    }, update: { key, enabled in
        switch key {
        case .ghost: policy.update(accountPeerId: accountId, masterEnabled: enabled)
        case let .activity(flag):
            guard policy.masterEnabled(accountPeerId: accountId) else { return }
            policy.update(accountPeerId: accountId, flags: [flag: enabled])
        default: return
        }
        context.account.refreshJerkgramPresence()
        value.set(policy.selection(accountPeerId: accountId))
    }, confirmed: { key in
        switch key {
        case .ghost: return policy.masterEnabled(accountPeerId: accountId)
        case let .activity(flag): return policy.configuredValue(accountPeerId: accountId, flag: flag)
        default: return nil
        }
    }, refresh: {
        policy.reload(accountPeerId: accountId)
        context.account.refreshJerkgramPresence()
        value.set(policy.selection(accountPeerId: accountId))
    })
}

private func ghostRows(_ strings: JerkgramStrings, selection: JerkgramGhostModePolicy.Selection, expanded: Bool) -> [Row] {
    let ru = strings.languageCode.hasPrefix("ru")
    func flag(_ id: Int32, _ section: Int32, _ key: JerkgramGhostFlag, _ title: String) -> Row {
        Row(id, section, title, .toggle(.activity(key), selection.flags[key] == true, enabled: selection.enabled))
    }
    var result = [
        Row(0, 0, strings.ghostMode, .header),
        Row(1, 0, ru ? "Включить режим призрака" : "Enable Ghost Mode", .toggle(.ghost, selection.enabled))
    ]
    if !selection.ready {
        result.append(Row(2, 0, ru ? "Настройки режима призрака не готовы или повреждены. Действия могут отправляться как обычно в Telegram; проверьте настройки." : "Ghost Mode settings are unavailable or invalid. Actions may be sent as in Telegram; check your settings.", .hint))
    }
    result.append(contentsOf: [
        Row(10, 1, ru ? "Действия" : "Actions", .header),
        flag(11, 1, .readMessages, ru ? "Скрывать прочтение сообщений" : "Hide read receipts"),
        flag(12, 1, .anonymousStories, ru ? "Анонимный просмотр историй" : "View stories anonymously"),
        flag(13, 1, .typingActions, ru ? "Скрывать набор текста" : "Hide typing"),
        flag(14, 1, .recordingActions, ru ? "Скрывать запись голоса и видео" : "Hide voice and video recording"),
        flag(15, 1, .uploadingActions, ru ? "Скрывать загрузку медиа и файлов" : "Hide media and file uploads"),
        Row(16, 1, ru ? "Другие действия" : "Other Actions", .disclosure(expanded: expanded, enabled: selection.enabled))
    ])
    if expanded {
        result.append(flag(17, 1, .stickerActivity, ru ? "Скрывать выбор стикеров" : "Hide sticker activity"))
        result.append(flag(18, 1, .gameActivity, ru ? "Скрывать игровую активность" : "Hide game activity"))
        result.append(flag(19, 1, .emojiActivity, ru ? "Скрывать действия с эмодзи" : "Hide emoji interactions"))
    }
    result.append(contentsOf: [
        Row(20, 2, ru ? "Присутствие" : "Presence", .header),
        flag(21, 2, .presence, strings.hideOnline),
        Row(30, 3, ru ? "Отправка" : "Sending", .header),
        flag(31, 3, .scheduledSend, strings.scheduledSend),
        Row(32, 3, ru ? "Текст отправляется через 13 секунд, а медиа — с небольшой задержкой в зависимости от загрузки. Так отправка меньше раскрывает ваше присутствие." : "Text is sent after 13 seconds; media has a short delay that depends on its upload. This helps keep your presence private while sending.", .hint),
        Row(40, 4, ru ? "Исключения" : "Exceptions", .header),
        Row(41, 4, ru ? "Исключения" : "Exceptions", .disclosure(expanded: nil, enabled: selection.enabled))
    ])
    return result
}

private func contentPage(context: AccountContext, page: JerkgramSettingsPage, configureList: ((ItemListController) -> Void)?) -> JerkgramPageController {
    return contentPreferencesPage(context: context, page: page, build: { strings, enabled in
        contentRows(strings, enabled: enabled, media: page == .mediaStories)
    }, route: { id in
        guard page == .mediaStories, id == 31 else { return nil }
        let list = contentPreferencesPage(context: context, page: .mediaStories, nestedTitle: recordingTitle, build: recordingRows)
        configureList?(list)
        return list
    })
}

private func contentPreferencesPage(
    context: AccountContext,
    page: JerkgramSettingsPage,
    nestedTitle: ((JerkgramStrings) -> String)? = nil,
    build: @escaping (JerkgramStrings, Set<JerkgramOption>) -> [Row],
    route: ((Int32) -> ViewController?)? = nil
) -> JerkgramPageController {
    let options = context.account.jerkgramOptions
    let rows = options.changes |> map { enabled -> RowBuilder in
        return { data in build(data.strings.jerkgram, enabled) }
    }
    return pageController(context: context, page: page, nestedTitle: nestedTitle, rows: rows, route: route, update: { key, enabled in
        guard case let .option(option) = key else { return }
        if page == .protectedContent && option != .protectedEnabled {
            options.refresh()
            guard options.current.contains(.protectedEnabled) else { return }
        }
        options.set(option, enabled: enabled)
        if options.current.contains(option) != enabled {
            // A transfer can replace the stored choice while this row is visible.
            // Acknowledge the persisted value if the compare-and-set refused it.
            options.refresh()
        }
    }, confirmed: { key in
        guard case let .option(option) = key else { return nil }
        return options.current.contains(option)
    }, refresh: { options.refresh() })
}

private func contentRows(_ strings: JerkgramStrings, enabled: Set<JerkgramOption>, media: Bool) -> [Row] {
    let ru = strings.languageCode.hasPrefix("ru")
    let master = enabled.contains(.protectedEnabled)
    func toggle(_ id: Int32, _ section: Int32, _ key: JerkgramOption, _ title: String) -> Row {
        Row(id, section, title, .toggle(.option(key), enabled.contains(key), enabled: media || master || key == .protectedEnabled))
    }
    if media {
        var rows = [
            Row(-1, 0, "", .animation),
            Row(0, 0, ru ? "Одноразовые медиа" : "View-Once Media", .header),
            toggle(2, 0, .oneTimeScreenshots, strings.oneTimeScreenshots),
            toggle(3, 0, .oneTimeScreenRecording, strings.oneTimeScreenRecording),
            toggle(4, 0, .oneTimeSave, strings.oneTimeSave)
        ]
        if !master {
            rows.append(Row(5, 0, ru
                ? "Выбор сохранится. Для одноразовых медиа отключена общая настройка в разделе «\(strings.protectedContent)»."
                : "Your choices are saved. The main switch in \(strings.protectedContent) is off for view-once media.", .hint))
        }
        return rows + [
            Row(20, 2, ru ? "Истории" : "Stories", .header),
            toggle(21, 2, .storySave, strings.storySave),
            Row(31, 3, recordingTitle(strings), .link(""))
        ]
    }
    return [
        Row(-1, 0, strings.protectedContent, .header),
        toggle(1, 0, .protectedEnabled, ru ? "Настройки защищённого контента" : "Protected Content Preferences"),
        Row(10, 1, ru ? "В галерее" : "Gallery", .header),
        toggle(11, 1, .protectedGalleryShare, strings.shareFromGallery),
        toggle(12, 1, .protectedGallerySave, strings.saveFromGallery),
        toggle(13, 1, .protectedGalleryCopy, strings.copyFromGallery),
        Row(20, 2, ru ? "В чате" : "Chat", .header),
        toggle(21, 2, .chatSave, strings.saveFromChat),
        toggle(22, 2, .chatCopy, strings.copyFromChat),
        toggle(23, 2, .chatForward, strings.forwardFromChat),
        Row(30, 3, ru ? "Снимки и запись экрана" : "Screenshots and Recording", .header),
        toggle(31, 3, .allowScreenshots, ru ? "Снимки экрана" : "Screenshots"),
        toggle(32, 3, .allowScreenRecording, ru ? "Запись экрана" : "Screen Recording")
    ]
}

private func recordingTitle(_ strings: JerkgramStrings) -> String {
    strings.languageCode.hasPrefix("ru") ? "Запись и звонки" : "Recording and Calls"
}

private func recordingRows(_ strings: JerkgramStrings, enabled: Set<JerkgramOption>) -> [Row] {
    let ru = strings.languageCode.hasPrefix("ru")
    func option(_ id: Int32, _ section: Int32, _ key: JerkgramOption, _ label: String) -> Row {
        Row(id, section, label, .toggle(.option(key), enabled.contains(key)))
    }
    return [
        Row(0, 0, ru ? "Видеосообщения" : "Video Messages", .header),
        option(1, 0, .roundVideoRearCamera, ru ? "Начинать с задней камеры" : "Start with Back Camera"),
        Row(10, 1, ru ? "Встроенный микрофон" : "Built-in Microphone", .header),
        option(11, 1, .deviceMicCalls, ru ? "Звонки" : "Calls"),
        option(12, 1, .deviceMicVoiceChats, ru ? "Голосовые чаты" : "Voice Chats"),
        option(13, 1, .deviceMicVoiceMessages, ru ? "Голосовые сообщения" : "Voice Messages"),
        option(14, 1, .deviceMicVideo, ru ? "Запись видео" : "Video Recording"),
        option(15, 1, .deviceMicRoundVideo, ru ? "Видеосообщения" : "Video Messages"),
        Row(16, 1, ru ? "По возможности использовать микрофон устройства, даже если подключена гарнитура. Выбор зависит от аудиоустройства и версии iOS." : "Use the device microphone when available, even with a headset connected. Support depends on the audio device and iOS version.", .hint)
    ]
}
