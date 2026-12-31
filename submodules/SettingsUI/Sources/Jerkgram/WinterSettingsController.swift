import Foundation
import UIKit
import AlertUI
import AppBundle
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext
import TelegramCore
import WallpaperBackgroundNode

import ItemListPeerActionItem
import ItemListPeerItem
import PeerNameColorScreen

extension WinterSettings {
    func exceptionIds(_ account: Int64, own: Int64) -> [Int64] {
        return overrides.keys.compactMap { exceptionPeer($0, account: account, own: own) }.sorted()
    }

    var example: WinterSettings {
        var result = WinterSettings()
        result.apply(.mode(mode))
        if snow { result.apply(.intensity(intensity)) }
        if flight { result.apply(.flightIntensity(flightIntensity)) }
        return result
    }
}

public protocol WinterPreviewProvider {
    func winterRenderer(context: AccountContext) -> WinterPreviewRendering
}

public protocol WinterPreviewRendering: AnyObject {
    func focus(_ value: Bool)
    func updateEffects(_ settings: WinterSettings)
    func chat(_ parent: UIView, below bubbles: UIView, visible: Bool)
    func posterFrame(avatar: CGRect, choice: WinterSettings.Decoration) -> CGRect
    func profile(_ parent: UIView, avatar: CGRect, subject: Int64?, viewport: CGRect, choice: WinterSettings.Decoration?)
}

// Settings route even when opened directly from a peer profile.
public final class WinterPreviewController: ItemListController {
    fileprivate var appeared = false
    fileprivate var accountVisible = true {
        didSet {
            if isViewLoaded { view.isHidden = !accountVisible }
        }
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        NotificationCenter.default.removeObserver(self, name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(winterTransparencyChanged), name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
        JerkgramAmbientPlane.invalidate()
        view.isHidden = !accountVisible
    }

    @objc private func winterTransparencyChanged() {
        JerkgramAmbientPlane.invalidate()
    }

    fileprivate let account = MetaDisposable()
    deinit { account.dispose() }
    fileprivate var layoutWidth: ((Bool) -> Void)?
    fileprivate var focus: ((Bool) -> Void)?
    public override func inFocusUpdated(isInFocus: Bool) {
        super.inFocusUpdated(isInFocus: isInFocus)
        focus?(isInFocus)
    }
    public override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        layoutWidth?(layout.size.width <= 320 || layout.size.height < 480)
    }
}

private func modeTitle(_ mode: WinterSettings.Mode, _ ru: Bool) -> String {
    switch mode {
    case .off: return ru ? "Выключено" : "Off"
    case .snow: return ru ? "Снегопад" : "Snow"
    case .flight: return ru ? "Полёт" : "Flight"
    case .combined: return ru ? "Снег и полёт" : "Snow and Flight"
    }
}

private func levelTitle(_ level: WinterSettings.Intensity, _ ru: Bool) -> String {
    switch level {
    case .low: return ru ? "Низкая" : "Low"
    case .normal: return ru ? "Средняя" : "Medium"
    case .high: return ru ? "Высокая" : "High"
    }
}

private func artTitle(_ choice: WinterSettings.Decoration?, _ ru: Bool) -> String {
    switch choice {
    case nil: return ru ? "Без украшения" : "No Decoration"
    case .cross: return "Cross III"
    case .wired: return "Wired"
    case .kasumi: return "Kasumi"
    case .argent2: return "Argent II · Liquid Silver"
    case .pair: return "Cross III / Wired 50/50"
    case .chime: return ru ? "Колокольчик" : "Chime"
    case .frost: return ru ? "Иней" : "Frost"
    case .pole: return ru ? "Полюс" : "Pole"
    }
}

private enum Page: Equatable {
    case effects, areas, profiles, exceptions, personal(Int64)
}

private extension Page {
    func projection(_ source: WinterSettings, account: Int64, own: Int64) -> WinterSettings {
        switch self {
        case .effects:
            return source.ambient
        case .areas:
            var result = WinterSettings()
            result.areas = source.areas
            return result
        case .profiles, .exceptions:
            var result = source.profileState(account: account, own: own)
            if self == .exceptions {
                result.apply(.decoration(nil))
                result.apply(.others(.mine))
            }
            return result
        case let .personal(peer):
            return source.profileState(account: account, own: own, peer: peer)
        }
    }
}

private struct Navigation: Equatable {
    var others = false
    var editing = false
    var revealed: Int64?
}

private final class Actions {
    let context: AccountContext
    let renderer: WinterPreviewRendering?
    let navigation = ValuePromise(Navigation(), ignoreRepeated: true)
    var state = Navigation() { didSet { navigation.set(state) } }
    var navigationHeight: () -> CGFloat = { 0 }
    var push: (Page) -> Void = { _ in }
    var choosePeer: () -> Void = {}
    var intensity: (Bool) -> Void = { _ in }
    var confirmReset: (Int64, WinterSettings.Assignment, String, @escaping () -> Void) -> Void = { _, _, _, _ in }
    init(_ context: AccountContext, preview: Bool) {
        self.context = context
        self.renderer = preview ? (context.sharedContext as? WinterPreviewProvider)?.winterRenderer(context: context) : nil
    }
}

private enum Row: Equatable {
    case addException
    case decorationsEnabled(Bool)
    case chat(Bool)
    case portrait(EnginePeer?, WinterSettings.Decoration?)
    case header, note, intensity, flightIntensity
    case link(Page)
    case mode(WinterSettings.Mode)
    case region(WinterSettings.Area)
    case clearOwn
    case randomOthers
    case disableOthers(Int64?)
    case removeException(Int64, WinterSettings.Assignment)
    case catalog(EnginePeer?, [WinterSettings.Decoration], WinterSettings.Decoration?, Bool, Int64?, Posters)
    case exception(Int64, EnginePeer?, WinterSettings.Assignment, Bool, Bool)
}

private struct Entry: ItemListNodeEntry {
    let order: Int64
    var stableId: String {
        if case let .exception(_, peer, _, _, _) = row { return "exception-\(order)-\(peer != nil)" }
        return "row-\(order)"
    }
    let section: ItemListSectionId
    let row: Row
    let title: String
    let label: String
    let selected: Bool
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }

    func item(presentationData p: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! Actions
        let context = actions.context
        let account = context.account.id.int64
        let store = WinterPreferences.shared
        let ru = p.strings.jerkgram.languageCode.hasPrefix("ru")
        let data = context.sharedContext.currentPresentationData.with { $0 }.withUpdated(theme: p.theme)
        func check(_ callback: @escaping () -> Void) -> ListViewItem {
            return ItemListCheckboxItem(presentationData: p, systemStyle: .glass,
                title: title, style: .right, checked: selected,
                zeroSeparatorInsets: false, sectionId: section, action: callback, maximumTitleLines: 0)
        }
        switch row {
        case .addException:
            return ItemListPeerActionItem(presentationData: p, systemStyle: .glass,
                icon: PresentationResourcesItemList.plusIconImage(p.theme), title: title,
                sectionId: section, height: .compactPeerList, editing: false, action: actions.choosePeer)
        case .header: return ItemListSectionHeaderItem(presentationData: p, text: title, sectionId: section)
        case .note: return ItemListTextItem(presentationData: p, text: .plain(title), sectionId: section)
        case let .chat(compact):
            let item = JerkgramMessagesPreviewItem(context: context, presentationData: data, showDeleted: false,
                showEditHistory: false, portableReply: false, sectionId: section,
                presentController: { _ in }, showingHistory: false, openHistory: {})
            item.compactExample = compact
            item.wallpaperOverlay = { host, messages, visible in
                actions.renderer?.chat(host, below: messages, visible: visible)
            }
            return item
        case let .portrait(peer, choice):
            return winterProfilePreviewItem(context: context, data: data, section: section, peer: peer, subtitle: title) { host, avatar, viewport in
                actions.renderer?.profile(host, avatar: avatar, subject: peer?.id.toInt64(), viewport: viewport, choice: choice)
            }
        case .intensity, .flightIntensity:
            let flight = row == .flightIntensity
            return ItemListDisclosureItem(presentationData: p, systemStyle: .glass, title: title,
                attributedTitle: NSAttributedString(string: title, font: Font.regular(p.fontSize.itemListBaseFontSize), textColor: p.theme.list.itemPrimaryTextColor),
                label: label, labelStyle: .multilineDetailText,
                sectionId: section, style: .blocks, disclosureStyle: .none, action: { actions.intensity(flight) })
        case let .link(page):
            return ItemListDisclosureItem(presentationData: p, systemStyle: .glass, title: title,
                attributedTitle: NSAttributedString(string: title, font: Font.regular(p.fontSize.itemListBaseFontSize), textColor: p.theme.list.itemPrimaryTextColor),
                label: label,
                sectionId: section, style: .blocks, action: { actions.push(page) })
        case let .mode(mode): return check { store.update(.mode(mode)) }
        case let .decorationsEnabled(enabled):
            return ItemListSwitchItem(presentationData: p, systemStyle: .glass, title: title, value: enabled,
                maximumNumberOfLines: 0, sectionId: section, style: .blocks, updated: { store.update(.decorationsEnabled($0)) },
                action: { store.update(.decorationsEnabled(!enabled)) })
        case let .region(area):
            return ItemListSwitchItem(presentationData: p, systemStyle: .glass, title: title, value: selected,
                maximumNumberOfLines: 0, sectionId: section, style: .blocks, updated: { store.update(.area(area, $0)) },
                action: { store.update(.area(area, !selected)) })
        case .clearOwn:
            return check { store.update(.ownerChoice(account, context.account.peerId.toInt64(), nil), profileId: context.account.jerkgramPreferenceId) }
        case .randomOthers:
            return check { store.update(.others(.random)) }
        case let .disableOthers(id):
            return check {
                if let id {
                    store.update(.override(account, id, WinterSettings.Assignment.none, own: context.account.peerId.toInt64()))
                } else {
                    store.update(.others(.none))
                }
            }
        case let .removeException(id, expected):
            return ItemListActionItem(presentationData: p, systemStyle: .glass, title: title, kind: .destructive,
                alignment: .natural, sectionId: section, style: .blocks, action: {
                    guard store.snapshot.assignment(account: account, peer: id) == expected else { return }
                    store.update(.override(account, id, nil))
                })
        case let .catalog(peer, options, current, mine, target, images):
            let previews = options.map { option -> ThemeSettingsIconPreview in
                let selected = option == current
                let choices: [WinterSettings.Decoration] = option == .pair ? [.cross, .wired] : [option]
                return ThemeSettingsIconPreview(title: artTitle(option, ru), selected: selected, content: { previous, size in
                    let node = previous as? WinterAvatarTile ?? WinterAvatarTile()
                    node.update(size: size, context: context, theme: p.theme, peer: peer, selected: selected,
                        choices: choices, images: images, renderer: actions.renderer)
                    return node
                }, action: {
                    let own = context.account.peerId.toInt64()
                    if mine {
                        store.update(.ownerChoice(account, own, option), profileId: context.account.jerkgramPreferenceId)
                    } else if let rule = WinterSettings.Assignment(rawValue: option.rawValue) {
                        if let target { store.update(.override(account, target, rule, own: own)) }
                        else { store.update(.others(rule)) }
                    }
                })
            }
            return ThemeSettingsAppIconItem(presentationData: p, sectionId: section, previews: previews,
                followsProfile: peer != nil || (!mine && target == nil))
        case let .exception(id, peer, assignment, editing, revealed):
            let reset = {
                guard store.snapshot.assignment(account: account, peer: id) == assignment else { return }
                actions.state.revealed = nil
                store.update(.override(account, id, nil))
                if store.snapshot.exceptionIds(account, own: context.account.peerId.toInt64()).isEmpty { actions.state.editing = false }
            }
            guard let peer else {
                return ItemListDisclosureItem(presentationData: p, systemStyle: .glass, title: title,
                    attributedTitle: NSAttributedString(string: title, font: Font.regular(p.fontSize.itemListBaseFontSize),
                                                        textColor: p.theme.list.itemPrimaryTextColor),
                    label: label, labelStyle: .multilineDetailText, sectionId: section, style: .blocks, disclosureStyle: .none,
                    action: { actions.confirmReset(id, assignment, title, reset) })
            }
            let option = ItemListPeerItemRevealOption(type: .destructive, title: ru ? "Сбросить" : "Reset", action: reset)
            return ItemListPeerItem(presentationData: p, systemStyle: .glass, dateTimeFormat: data.dateTimeFormat,
                nameDisplayOrder: data.nameDisplayOrder, context: context, peer: peer, presence: nil,
                text: .none, label: .disclosure(label),
                editing: ItemListPeerItemEditing(editable: true, editing: editing, revealed: revealed),
                revealOptions: ItemListPeerItemRevealOptions(options: [option]), enabled: true, selectable: true,
                sectionId: section, action: { actions.push(.personal(id)) },
                setPeerIdWithRevealedOptions: { id, from in
                    if id != nil || from?.toInt64() == actions.state.revealed { actions.state.revealed = id?.toInt64() }
                }, removePeer: { _ in reset() })
        }
    }
}

private typealias Posters = [WinterSettings.Decoration: UIImage]

private func previewPosters(user: Int64) -> Signal<Posters, NoError> {
    return Signal { subscriber in
        let work = DispatchWorkItem {
            var images: Posters = [:]
            for choice in WinterSettings.Decoration.catalog(user) where choice != .pair {
                if let url = getAppBundle().url(forResource: choice.resourcePrefix + "Poster", withExtension: "png"),
                   let image = UIImage(contentsOfFile: url.path) {
                    images[choice] = image.preparingForDisplay() ?? image
                }
            }
            subscriber.putNext(images)
            subscriber.putCompletion()
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
        return ActionDisposable { work.cancel() }
    }
}

// Ask only for explicit local ids. Never enumerate contacts or resolve by network.
private func snapshots(_ context: AccountContext, _ page: Page) -> Signal<[Int64: EnginePeer], NoError> {
    let ids: Signal<[Int64], NoError>
    switch page {
    case .profiles:
        ids = .single([context.account.peerId.toInt64()])
    case let .personal(id):
        ids = .single([id])
    case .exceptions:
        ids = WinterPreferences.shared.changes(profileId: context.account.jerkgramPreferenceId) |> map { settings in
            settings.exceptionIds(context.account.id.int64, own: context.account.peerId.toInt64())
        } |> distinctUntilChanged
    default:
        return .single([:])
    }
    return ids |> mapToSignal { keys -> Signal<[Int64: EnginePeer], NoError> in
        if keys.isEmpty { return .single([:]) }
        return context.engine.data.subscribe(EngineDataMap(keys.map { TelegramEngine.EngineData.Item.Peer.Peer(id: EnginePeer.Id($0)) }))
        |> map { result -> [Int64: EnginePeer] in
            var peers: [Int64: EnginePeer] = [:]
            for (key, peer) in result {
                guard case let .user(user)? = peer else { continue }
                let cached = user.photo.filter { context.engine.resources.completedResourcePath(id: EngineMediaResource.Id($0.resource.id)) != nil }
                peers[key.toInt64()] = .user(user.withUpdatedPhoto(cached).withUpdatedEmojiStatus(nil).withUpdatedProfileBackgroundEmojiId(nil))
            }
            return peers
        }
    }
}

private func content(_ page: Page, context: AccountContext, data: PresentationData, settings: WinterSettings,
                     nav: Navigation, peers: [Int64: EnginePeer], images: Posters, compact: Bool)
-> (ItemListControllerTitle, [Entry]) {
    let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
    let account = context.account.id.int64
    let own = context.account.peerId.toInt64()
    let showOn = ru ? "Где показывать" : "Show On"
    let exceptions = ru ? "Исключения" : "Exceptions"
    let local = ru ? "Украшение видите только вы. Выбор для своего профиля сохраняется в этом аккаунте." : "Only you see your decoration. Your profile choice is saved for this account."
    var title: ItemListControllerTitle
    var entries: [Entry] = []
    func add(_ id: Int64, _ section: Int32, _ row: Row, _ text: String, _ label: String = "", checked: Bool = false) {
        entries.append(Entry(order: id, section: section, row: row, title: text, label: label, selected: checked))
    }

    switch page {
    case .effects:
        title = .text(ru ? "Окружающие эффекты" : "Ambient Effects")
        add(0, 0, .chat(compact), "")
        for (i, value) in WinterSettings.Mode.allCases.enumerated() {
            add(2 + Int64(i), 0, .mode(value), modeTitle(value, ru), checked: value == settings.mode)
        }
        add(8, 2, .header, ru ? "Показ" : "Display")
        if settings.snow {
            add(10, 2, .intensity, ru ? "Интенсивность снега" : "Snow Intensity", levelTitle(settings.intensity, ru))
        }
        if settings.flight {
            add(11, 2, .flightIntensity, ru ? "Интенсивность полёта" : "Flight Intensity", levelTitle(settings.flightIntensity, ru))
        }
        add(12, 2, .link(.areas), showOn)
        if settings.mode == .off {
            add(13, 2, .note, ru ? "Эффекты выключены. Выбранные экраны и интенсивность сохранятся." : "Effects are off. Your screens and intensity settings are saved.")
        } else if settings.areas.isEmpty {
            add(13, 2, .note, ru ? "Эффект виден только в примере. Выберите экраны для показа." : "Only the preview shows the effect. Choose screens to use it on.")
        } else {
            add(13, 2, .note, ru ? "Для всех аккаунтов на этом устройстве." : "Applies to all accounts on this device.")
        }
        if settings.mode != .off && ProcessInfo.processInfo.thermalState == .critical {
            add(14, 2, .note, ru ? "Эффекты временно приостановлены." : "Effects are temporarily paused.")
        } else if settings.flight && UIAccessibility.isReduceMotionEnabled {
            add(14, 2, .note, ru ? "Полёт приостановлен из-за уменьшения движения." : "Reduce Motion pauses Flight.")
        }
    case .areas:
        title = .text(showOn)
        let names = ru ? ["Список чатов", "Переписки", "Мой профиль", "Другие профили", "Группы и каналы", "Настройки", "Другие основные экраны"] : ["Chat List", "Chats", "My Profile", "Other Profiles", "Groups and Channels", "Settings", "Other Main Screens"]
        for (i, area) in WinterSettings.Area.allCases.enumerated() {
            add(Int64(i + 1), 0, .region(area), names[i], checked: settings.areas.contains(area))
        }
        add(9, 0, .note, ru ? "Другие основные экраны — контакты, звонки и новости." : "Other main screens include Contacts, Calls and News.")
    case .profiles, .personal:
        let target: Int64?
        if case let .personal(id) = page { target = id } else { target = nil }
        let mine = target == nil && !nav.others
        let group = target == nil && nav.others
        if target != nil {
            title = .text(ru ? "Украшение профиля" : "Profile Decoration")
        } else {
            // Use the same native title control as Telegram’s profile appearance editor.
            let short = compact || data.listsFontSize.itemListBaseFontSize > 21
            let mineTitle = ru ? (short ? "Мой" : "Мой профиль") : (short ? "Mine" : "My Profile")
            title = .sectionControl([mineTitle, ru ? "Другие" : "Others"], mine ? 0 : 1)
        }
        let sample: EnginePeer?
        let choice: WinterSettings.Decoration?
        let rule: WinterSettings.Assignment?
        if let id = target {
            sample = peers[id]
            choice = settings.resolve(account: account, own: own, peer: id)
            rule = settings.assignment(account: account, peer: id)
        } else if mine {
            sample = peers[own]
            choice = settings.decoration
            rule = nil
        } else {
            sample = nil
            choice = settings.defaultChoice(account: account, own: own, peer: nil)
            rule = settings.others
        }
        if group || sample != nil {
            let subtitle = group ? "" : (mine ? data.strings.Presence_online : (ru ? "Пример" : "Preview"))
            add(2, 1, .portrait(sample, settings.decorationsEnabled ? choice : nil), subtitle)
        } else {
            add(3, 1, .note, ru ? "Профиль недоступен" : "Profile unavailable")
        }
        let items: [WinterSettings.Decoration]
        if mine {
            items = WinterSettings.Decoration.catalog(WinterSettings.rawUser(own))
        } else if let id = target {
            items = WinterSettings.Decoration.exceptionCatalog(own: own, peer: id)
        } else {
            items = WinterSettings.Decoration.allCases
        }
        let selected = mine ? choice : rule.flatMap { WinterSettings.Decoration(rawValue: $0.rawValue) }
        if !items.isEmpty {
            add(4, 1, .catalog(sample, items, selected, mine, target, images), "", checked: selected.map(items.contains) ?? false)
        }
        if mine {
            add(5, 1, .clearOwn, artTitle(nil, ru), checked: choice == nil)
        } else {
            if group {
                add(5, 1, .randomOthers, ru ? "Случайно" : "Random", checked: rule == .random)
            }
            let noArt = group ? (ru ? "Без украшений" : "No Decorations") : artTitle(nil, ru)
            add(6, 1, .disableOthers(target), noArt,
                checked: rule == WinterSettings.Assignment.none)
            if let target, let rule {
                add(7, 1, .removeException(target, rule), ru ? "Убрать исключение" : "Remove Exception")
            }
        }
        if group {
            add(10, 2, .link(.exceptions), exceptions)
        }
        if mine {
            add(12, 3, .decorationsEnabled(settings.decorationsEnabled), ru ? "Показывать украшения профилей" : "Show Profile Decorations")
        }
        let last: Int32 = group ? 2 : (mine ? 3 : 1)
        if !settings.decorationsEnabled {
            let hidden = group ? (ru ? "Показ выключен в разделе «Мой профиль»." : "Decorations are disabled in My Profile.") :
                (ru ? "Показ выключен для всех аккаунтов. Вы можете заранее настроить украшения." : "Decorations are hidden for all accounts. You can still change your choices.")
            add(13, last, .note, hidden)
        }
        if settings.decorationsEnabled && choice != nil && sample != nil {
            if UIAccessibility.isReduceMotionEnabled || ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical {
                add(120, last, .note, ru ? "Анимация временно приостановлена." : "Animation is temporarily paused.")
            } else {
                add(120, last, .note, ru ? "Нажмите на украшение, чтобы увидеть реакцию. Двойное нажатие скроет его на 5 секунд." : "Tap the decoration to see it react. Double-tap to hide it for 5 seconds.")
            }
        }
        if target != nil {
            add(121, last, .note, ru ? "Только для этого пользователя в текущем аккаунте." : "Only for this user in this account.")
        } else if mine {
            add(121, last, .note, local)
        }
    case .exceptions:
        title = .text(exceptions)
        let ids = settings.exceptionIds(account, own: own)
        let canSwipe = ids.contains(where: { peers[$0] != nil })
        let editing = nav.editing && canSwipe
        if !editing {
            add(-3, 0, .addException, ru ? "Добавить исключение" : "Add Exception")
        }
        if !ids.isEmpty { add(-1, 1, .header, ru ? "Текущий аккаунт" : "Current Account") }
        for id in ids {
            guard let value = settings.assignment(account: account, peer: id) else { continue }
            let art = WinterSettings.Decoration(rawValue: value.rawValue)
            // Show Telegram's numeric user id rather than the namespace-packed storage key.
            let userId = (id & 0xffff_ffff) | ((id >> 35) << 32)
            let unavailable = ru ? "Профиль недоступен" : "Unavailable Profile"
            let name = artTitle(art, ru)
            let label = peers[id] == nil ? name + (ru ? " · Сбросить…" : " · Reset…") : name
            add(id, 1, .exception(id, peers[id], value, editing, nav.revealed == id), "\(unavailable) · ID \(userId)", label)
        }
        if !editing && canSwipe {
            add(Int64.max, 2, .note, ru ? "Чтобы убрать исключение, смахните строку влево." : "Swipe left on a profile to remove its exception.")
        }
    }
    return (title, entries)
}

private func motionChanges() -> Signal<Int, NoError> {
    return Signal { subscriber in
        subscriber.putNext(0)
        let center = NotificationCenter.default
        let tokens = [UIAccessibility.reduceMotionStatusDidChangeNotification, ProcessInfo.thermalStateDidChangeNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in subscriber.putNext(1) }
        }
        return ActionDisposable { for token in tokens { center.removeObserver(token) } }
    }
}

private func winterPage(_ page: Page, context: AccountContext) -> ViewController {
    let portrait: Bool
    switch page {
    case .profiles, .personal: portrait = true
    default: portrait = false
    }
    let actions = Actions(context, preview: portrait || page == .effects)
    let compact = ValuePromise(false, ignoreRepeated: true)
    let images: Signal<Posters, NoError> = portrait ? previewPosters(user: WinterSettings.rawUser(context.account.peerId.toInt64())) : .single([:])
    let motion: Signal<Int, NoError> = portrait || page == .effects ? motionChanges() : .single(0)
    let environment = combineLatest(compact.get(), images, motion)
    let account = context.account.id.int64
    let own = context.account.peerId.toInt64()
    let pageSettings = WinterPreferences.shared.changes(profileId: context.account.jerkgramPreferenceId)
    |> map { page.projection($0, account: account, own: own) }
    |> distinctUntilChanged
    let signal = combineLatest(context.sharedContext.presentationData, pageSettings,
                               actions.navigation.get(), snapshots(context, page), environment)
    |> deliverOnMainQueue
    |> map { [actions] data, settings, nav, peers, extra -> (ItemListControllerState, (ItemListNodeState, Any)) in
        // Change only the particle layer. The native conversation depends on layout and presentation.
        if page == .effects { actions.renderer?.updateEffects(settings.example) }
        let (title, entries) = content(page, context: context, data: data, settings: settings, nav: nav,
                                      peers: peers, images: extra.1, compact: extra.0)
        let presentation = ItemListPresentationData(data)
        var edit: ItemListNavigationButton?
        if page == .exceptions && settings.exceptionIds(account, own: own).contains(where: { peers[$0] != nil }) {
            edit = ItemListNavigationButton(content: .text(nav.editing ? data.strings.Common_Done : data.strings.Common_Edit),
                style: nav.editing ? .bold : .regular, enabled: true, action: {
                    var state = actions.state
                    state.editing.toggle()
                    state.revealed = nil
                    actions.state = state
                })
        }
        if page == .exceptions && edit == nil && (nav.editing || nav.revealed != nil) {
            DispatchQueue.main.async { [weak actions] in
                guard let actions, actions.state == nav else { return }
                actions.state = Navigation()
            }
        }
        let state = ItemListControllerState(presentationData: presentation, title: title, leftNavigationButton: nil,
            rightNavigationButton: edit, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        let animate = !UIAccessibility.isReduceMotionEnabled && (page == .effects || page == .areas || page == .exceptions)
        var rows = entries
        var header: WinterAppearanceHeader?
        if portrait, !extra.0, let first = entries.first, case let .portrait(peer, choice) = first.row {
            rows.removeFirst()
            header = WinterAppearanceHeader(context: context, data: data, peer: peer, subtitle: first.title,
                selection: choice?.rawValue, navigationHeight: actions.navigationHeight) { host, avatar, viewport in
                actions.renderer?.profile(host, avatar: avatar, subject: peer?.id.toInt64(), viewport: viewport, choice: choice)
            }
        }
        let list = ItemListNodeState(presentationData: presentation, entries: rows, style: .blocks, headerItem: header, animateChanges: animate)
        return (state, (list, actions))
    }
    let controller = WinterPreviewController(context: context, state: signal)
    // Leave scope unset. NavigationController inherits the source's real backdrop provider.
    controller.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
    controller.layoutWidth = { compact.set($0) }
    actions.navigationHeight = { [weak controller] in controller?.cleanNavigationHeight ?? 0 }
    controller.titleControlValueChanged = { [weak controller] index in
        let others = index == 1
        guard others != actions.state.others, let controller,
              let node = controller.displayNode as? ItemListControllerNode else { return }
        let list = node.listNode
        let snapshot = UIAccessibility.isReduceMotionEnabled ? nil : list.view.snapshotView(afterScreenUpdates: false)
        controller.afterTransactionCompleted = { [weak controller, weak list] in
            guard let controller, let list else { return }
            controller.afterTransactionCompleted = nil
            let top = ListViewScrollToItem(index: 0, position: .top(0), animated: false,
                curve: .Default(duration: nil), directionHint: .Up)
            list.transaction(deleteIndices: [], insertIndicesAndItems: [], updateIndicesAndItems: [],
                options: [.Synchronous, .LowLatency], scrollToItem: top, updateSizeAndInsets: nil,
                stationaryItemRange: nil, updateOpaqueState: nil, completion: { [weak list] _ in
                    guard let list, let snapshot else { return }
                    animateAppearanceSectionChange(container: list.view, snapshot: snapshot, height: list.bounds.height)
                })
        }
        actions.state.others = others
    }
    controller.focus = { [weak controller] focused in actions.renderer?.focus(focused && controller?.appeared == true) }
    controller.didAppear = { [weak controller] _ in
        controller?.appeared = true
        actions.renderer?.focus(controller?.isInFocus == true)
    }
    controller.willDisappear = { [weak controller] _ in
        controller?.appeared = false
        actions.renderer?.focus(false)
    }
    controller.account.set((context.sharedContext.activeAccountContexts
    |> deliverOnMainQueue).start(next: { [weak controller] accounts in
        guard let controller else { return }
        controller.accountVisible = accounts.primary === context
        guard let primary = accounts.primary, primary !== context else { return }
        (controller.navigationController as? NavigationController)?.filterController(controller, animated: false)
    }))
    actions.push = { [weak controller] next in
        (controller?.navigationController as? NavigationController)?.pushViewController(winterPage(next, context: context))
    }
    actions.choosePeer = { [weak controller] in
        guard let controller, controller.accountVisible, controller.appeared else { return }
        let ru = context.sharedContext.currentPresentationData.with { $0.strings.jerkgram.languageCode == "ru" }
        let picker = context.sharedContext.makePeerSelectionController(PeerSelectionControllerParams(
            context: context, filter: [.onlyPrivateChats, .excludeSavedMessages, .excludeSecretChats, .removeSearchHeader, .excludeRecent, .doNotSearchMessages],
            title: ru ? "Добавить исключение" : "Add Exception"))
        picker.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
        picker.peerSelected = { [weak picker, weak controller] peer, _ in
            guard let controller, controller.accountVisible, let picker,
                  let navigation = controller.navigationController as? NavigationController,
                  let index = navigation.viewControllers.firstIndex(where: { $0 === picker }),
                  case .user = peer, peer.id != context.account.peerId, WinterSettings.validUser(peer.id.toInt64()) else { return }
            // No write on selection. Replace the picker in one navigation transition.
            let page = winterPage(.personal(peer.id.toInt64()), context: context)
            page.jerkgramInheritSettingsSurface(from: controller)
            navigation.setViewControllers(Array(navigation.viewControllers.prefix(index)) + [page], animated: true)
        }
        controller.push(picker)
    }
    actions.confirmReset = { [weak controller] id, expected, title, reset in
        guard let controller, controller.accountVisible, controller.appeared,
              WinterPreferences.shared.snapshot.assignment(account: account, peer: id) == expected else { return }
        let strings = context.sharedContext.currentPresentationData.with { $0.strings }
        let ru = strings.jerkgram.languageCode.hasPrefix("ru")
        let label = artTitle(WinterSettings.Decoration(rawValue: expected.rawValue), ru)
        let question = ru ? "Вернуть общую настройку для этого профиля?" : "Use the default setting for this profile?"
        let alert = textAlertController(context: context, title: title, text: label + "\n\n" + question, actions: [
            TextAlertAction(type: .genericAction, title: strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: ru ? "Сбросить" : "Reset", action: { [weak controller] in
                guard let controller, controller.accountVisible,
                      WinterPreferences.shared.snapshot.assignment(account: account, peer: id) == expected else { return }
                reset()
            })
        ])
        controller.present(alert, in: .window(.root))
    }
    actions.intensity = { [weak controller] flight in
        guard let controller else { return }
        let data = context.sharedContext.currentPresentationData.with { $0 }
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        let sheet = ActionSheetController(presentationData: data)
        let title = flight ? (ru ? "Интенсивность полёта" : "Flight Intensity") : (ru ? "Интенсивность снега" : "Snow Intensity")
        let current = WinterPreferences.shared.snapshot
        var items: [ActionSheetItem] = [ActionSheetTextItem(title: title)]
        for level in WinterSettings.Intensity.allCases {
            items.append(ActionSheetCheckboxItem(title: levelTitle(level, ru), label: "",
                value: (flight ? current.flightIntensity : current.intensity) == level, action: { [weak sheet] _ in
                    WinterPreferences.shared.update(flight ? .flightIntensity(level) : .intensity(level))
                    sheet?.dismissAnimated()
                }))
        }
        let cancel = ActionSheetButtonItem(title: data.strings.Common_Cancel, action: { [weak sheet] in sheet?.dismissAnimated() })
        sheet.setItemGroups([ActionSheetItemGroup(items: items), ActionSheetItemGroup(items: [cancel])])
        controller.present(sheet, in: .window(.root))
    }
    return controller
}

func winterSettingsController(context: AccountContext) -> ViewController {
    return winterPage(.effects, context: context)
}

public func winterDecorationsController(context: AccountContext, peer: Int64? = nil) -> ViewController {
    return winterPage(peer.map(Page.personal) ?? .profiles, context: context)
}
