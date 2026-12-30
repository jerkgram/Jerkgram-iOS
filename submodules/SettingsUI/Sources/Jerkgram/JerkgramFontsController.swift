import AccountContext
import AlertUI
import Display
import Foundation
import ItemListUI
import LegacyMediaPickerUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramPresentationData
import UIKit

private typealias Choice = JerkgramFontChoice
private typealias Catalog = JerkgramFonts.Catalog

private struct FontEntry: ItemListNodeEntry {
    enum Kind: Equatable {
        case option(Choice, selected: Bool, editing: Bool)
        case add, header, note, retry
    }
    let order: Int
    let stableId: String
    let section: ItemListSectionId
    let kind: Kind
    let title: String
    let generation: UUID?
    let busy: Bool
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }

    func item(presentationData p: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! FontActions
        switch kind {
        case .header:
            return ItemListSectionHeaderItem(presentationData: p, text: title, sectionId: section)
        case .note:
            return ItemListTextItem(presentationData: p, text: .plain(title), sectionId: section)
        case .retry, .add:
            return ItemListActionItem(presentationData: p, systemStyle: .glass, title: title,
                kind: busy ? .disabled : .generic, alignment: .natural, sectionId: section, style: .blocks, action: {
                    if self.kind == .retry { actions.request(.list) } else { actions.pick(self.generation) }
                })
        case let .option(choice, selected, editing):
            var remove: (() -> Void)?
            if case let .imported(family) = choice, !busy {
                remove = { actions.confirmRemoval(family, generation: self.generation) }
            }
            if editing, case .imported = choice {
                return ItemListActionItem(presentationData: p, systemStyle: .glass, title: title, kind: busy ? .disabled : .destructive,
                    alignment: .natural, sectionId: section, style: .blocks, action: { remove?() })
            }
            let size = p.fontSize.itemListBaseFontSize
            // The name and the reset option must remain legible even for a sparse display face.
            let label = NSAttributedString(string: title, attributes: [.font: UIFont.systemFont(ofSize: size),
                .foregroundColor: p.theme.list.itemPrimaryTextColor])
            let sample = actions.catalog?.sample(choice, size: size + 2)
            let ru = p.strings.jerkgram.languageCode.hasPrefix("ru")
            let example = sample == nil ? (ru ? "Недоступен" : "Unavailable") : (ru ? "Привет, мир!  Aa  123" : "Hello, world!  Яя  123")
            let preview = NSAttributedString(string: example, font: sample ?? UIFont.systemFont(ofSize: size),
                textColor: p.theme.list.itemSecondaryTextColor)
            return ItemListCheckboxItem(presentationData: p, systemStyle: .glass, title: title, attributedTitle: label, style: .right,
                checked: selected, enabled: !busy && sample != nil, zeroSeparatorInsets: false, sectionId: section,
                action: { actions.request(.select(choice), generation: self.generation) }, deleteAction: remove,
                maximumTitleLines: 0, titleSample: preview)
        }
    }
}

private final class FontActions {
    let context: AccountContext
    weak var controller: ItemListController?
    let updates = ValuePromise<Int>(0)
    private var sequence = 0
    private var observer: NSObjectProtocol?
    private var pickerID: UUID?
    private var lastPicker: UUID?
    private(set) var catalog: Catalog?
    private(set) var busy = false
    private(set) var editing = false

    init(context: AccountContext) {
        self.context = context
        observer = NotificationCenter.default.addObserver(forName: JerkgramFonts.catalogChanged, object: nil, queue: .main) { [weak self] note in
            guard let self, !self.busy, (note.object as? UUID) != self.catalog?.generation else { return }
            self.request(.list)
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func refresh() {
        sequence += 1
        updates.set(sequence)
    }

    func edit() {
        guard !busy else { return }
        editing.toggle()
        refresh()
    }

    func request(_ command: JerkgramFonts.Request, generation: UUID? = nil) {
        guard !busy else { return }
        busy = true
        refresh()
        JerkgramFonts.perform(command, generation: generation) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case let .success(catalog):
                self.catalog = catalog
                if catalog.families.isEmpty { self.editing = false }
            case let .failure(issue):
                if case .stale = issue { self.request(.list); return }
                self.showError(issue)
            }
            self.refresh()
        }
    }

    func pick(_ generation: UUID?) {
        guard !busy, pickerID == nil, let controller, controller.viewIfLoaded?.window != nil else { return }
        let id = UUID()
        pickerID = id
        lastPicker = id
        let theme = context.sharedContext.currentPresentationData.with { $0.theme }
        let picker = legacyICloudFilePicker(theme: theme, mode: .import, hasMultiselection: true,
            documentTypes: ["public.font", "public.truetype-font", "public.opentype-font", "public.truetype-collection-font"],
            completionAfterDismissal: true, dismissed: { [weak self] in
                if self?.pickerID == id { self?.pickerID = nil }
            }, completion: { [weak self] urls in
                guard let self, self.controller?.viewIfLoaded?.window != nil,
                      self.lastPicker == id, !urls.isEmpty else { return }
                self.request(.add(urls), generation: generation)
            })
        controller.present(picker, in: .window(.root), with: nil)
    }

    func confirmRemoval(_ family: String, generation: UUID?) {
        guard !busy, let controller else { return }
        let strings = context.sharedContext.currentPresentationData.with { $0.strings }
        let ru = strings.jerkgram.languageCode.hasPrefix("ru")
        let current = catalog?.selection == .imported(family)
        let text = current ? (ru ? "Будет выбран системный шрифт." : "The system font will be selected.")
            : (ru ? "Все начертания этого семейства будут удалены из приложения." : "All styles of this family will be removed from the app.")
        let alert = textAlertController(context: context, title: ru ? "Удалить \(family)?" : "Delete \(family)?", text: text,
            actions: [
                TextAlertAction(type: .genericAction, title: strings.Common_Cancel, action: {}),
                TextAlertAction(type: .destructiveAction, title: strings.Common_Delete, action: { [weak self] in
                    self?.request(.remove(family), generation: generation)
                })
            ])
        controller.present(alert, in: .window(.root))
    }

    private func showError(_ issue: JerkgramFontError) {
        guard let controller, controller.viewIfLoaded?.window != nil else { return }
        let strings = context.sharedContext.currentPresentationData.with { $0.strings }
        let ru = strings.jerkgram.languageCode.hasPrefix("ru")
        let message: String
        switch issue {
        case .duplicate:
            message = ru ? "Одно из выбранных начертаний уже добавлено. Выберите только новые файлы." : "A selected style is already in your library. Select only new files."
        case .limit:
            message = ru ? "До 32 МБ на файл, 64 МБ и 96 начертаний в библиотеке." : "Up to 32 MB per file, 64 MB and 96 styles in the library."
        case .invalid:
            message = ru ? "Проверьте файлы. Поддерживаются текстовые шрифты TTF, OTF, TTC и OTC." : "Check the files. Supported text fonts are TTF, OTF, TTC and OTC."
        default:
            message = ru ? "Проверьте доступ к файлам и свободное место. Изменения не сохранены." : "Check file access and available storage. Changes were not saved."
        }
        let alert = textAlertController(context: context, title: ru ? "Шрифты" : "Fonts", text: message,
            actions: [TextAlertAction(type: .defaultAction, title: strings.Common_OK, action: {})])
        controller.present(alert, in: .window(.root))
    }
}

func jerkgramFontsController(context: AccountContext) -> ViewController {
    let actions = FontActions(context: context)
    actions.request(.list)
    let signal = combineLatest(context.sharedContext.presentationData, actions.updates.get())
    |> deliverOnMainQueue
    |> map { [actions] data, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let p = ItemListPresentationData(data)
        let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
        let catalog = actions.catalog
        var rows: [FontEntry] = []
        func row(_ section: Int32, _ id: String, _ kind: FontEntry.Kind, _ title: String) {
            rows.append(FontEntry(order: rows.count, stableId: id, section: section, kind: kind, title: title,
                                  generation: catalog?.generation, busy: actions.busy))
        }
        var edit: ItemListNavigationButton?
        if let catalog {
            func option(_ title: String, _ id: String, _ choice: Choice, imported: Bool = false) {
                row(imported ? 1 : 0, id, .option(choice, selected: catalog.selection == choice, editing: actions.editing), title)
            }
            option(ru ? "Системный" : "System", "system", .system)
            option(ru ? "Округлый" : "Rounded", "rounded", .rounded)
            option(ru ? "С засечками" : "Serif", "serif", .serif)
            row(0, "scope", .note, ru ? "Для всех аккаунтов на этом устройстве. Размер текста и отдельный выбор шрифта сообщений остаются в настройках Telegram." : "For all accounts on this device. Text size and the separate message font setting stay in Telegram settings.")
            row(1, "library", .header, ru ? "Мои шрифты" : "My Fonts")
            if !catalog.families.isEmpty {
                edit = ItemListNavigationButton(content: .text(actions.editing ? data.strings.Common_Done : data.strings.Common_Edit),
                    style: actions.editing ? .bold : .regular, enabled: !actions.busy, action: { actions.edit() })
            }
            for family in catalog.families {
                let name = actions.editing ? (ru ? "Удалить \(family)" : "Delete \(family)") : family
                option(name, (actions.editing ? "delete:" : "family:") + family, .imported(family), imported: true)
            }
            if !actions.editing {
                row(1, "import", .add, actions.busy ? (ru ? "Подождите…" : "Please wait…") : (ru ? "Добавить из Файлов" : "Add from Files"))
                row(1, "formats", .note, ru ? "TTF, OTF, TTC и OTC. Можно выбрать сразу несколько начертаний одного семейства." : "TTF, OTF, TTC and OTC. You can select multiple styles of a family at once.")
            }
        } else if actions.busy {
            row(0, "loading", .note, ru ? "Загрузка…" : "Loading…")
        } else {
            row(0, "retry", .retry, ru ? "Повторить" : "Retry")
        }
        let state = ItemListControllerState(presentationData: p, title: .text(ru ? "Шрифты" : "Fonts"),
            leftNavigationButton: nil, rightNavigationButton: edit, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        let list = ItemListNodeState(presentationData: p, entries: rows, style: .blocks, animateChanges: false)
        return (state, (list, actions))
    }
    let controller = ItemListController(context: context, state: signal)
    controller.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
    actions.controller = controller
    return controller
}
