import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext

private enum ProjectDestination: String {
    case channel = "https://t.me/JerkgramApp"
    case community = "https://t.me/JerkgramCommunity"
    case repository = "https://github.com/jerkgram/Jerkgram-iOS"
    case support
}

private final class ProjectActions {
    weak var controller: ViewController?
    private weak var support: ViewController?
    let context: AccountContext

    init(context: AccountContext) {
        self.context = context
    }

    func open(_ destination: ProjectDestination) {
        guard let controller = self.controller, let navigation = controller.navigationController as? NavigationController else {
            return
        }
        if destination == .support {
            guard self.support == nil else { return }
            let support = JerkgramDonationController(context: self.context)
            self.support = support
            controller.present(support, in: .window(.root))
            return
        }
        self.context.sharedContext.openExternalUrl(
            context: self.context, urlContext: .generic, url: destination.rawValue, forceExternal: false,
            presentationData: self.context.sharedContext.currentPresentationData.with { $0 },
            navigationController: navigation, dismissInput: { [weak controller] in
                controller?.view.endEditing(true)
            }
        )
    }
}

private struct ProjectEntry: ItemListNodeEntry {
    let stableId: Int32
    let section: ItemListSectionId
    let title: String
    let detail: String
    enum Content: Equatable {
        case identity
        case destination(ProjectDestination)
        case privacy
        case usage(Bool)
        case note
    }
    let content: Content

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        switch self.content {
        case .identity:
            return JerkgramAboutSettingsHeaderItem(theme: presentationData.theme, details: self.detail, sectionId: self.section)
        case let .destination(destination):
            let actions = arguments as! ProjectActions
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass, title: self.title,
                attributedTitle: NSAttributedString(string: self.title, font: Font.regular(presentationData.fontSize.itemListBaseFontSize), textColor: presentationData.theme.list.itemPrimaryTextColor),
                label: "", labelStyle: .text,
                sectionId: self.section, style: .blocks, disclosureStyle: destination == .support ? .none : .arrow, action: { actions.open(destination) }
            )
        case .privacy:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: self.title, sectionId: self.section)
        case let .usage(enabled):
            let item = ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: self.title, value: enabled, maximumNumberOfLines: 0, sectionId: self.section, style: .blocks, updated: { desired in
                JerkgramUsagePreference.shared.set(desired)
            }, action: {
                JerkgramUsagePreference.shared.set(!JerkgramUsagePreference.shared.current)
            })
            item.confirmedValue = { JerkgramUsagePreference.shared.current }
            return item
        case .note:
            return ItemListTextItem(presentationData: presentationData, text: .plain(self.title), sectionId: self.section)
        }
    }
}

func jerkgramAboutController(context: AccountContext) -> JerkgramPageController {
    let actions = ProjectActions(context: context)
    let signal = combineLatest(context.sharedContext.presentationData, JerkgramUsagePreference.shared.changes)
    |> deliverOnMainQueue
    |> map { data, usage -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let strings = JerkgramSettingsStrings(language: data.strings.baseLanguageCode)
        let copy = data.strings.jerkgram
        let presentation = ItemListPresentationData(data)
        var entries: [ProjectEntry] = []
        entries.append(ProjectEntry(stableId: 0, section: 0, title: "Jerkgram", detail: strings.releaseDetails(.current), content: .identity))
        entries.append(ProjectEntry(stableId: 1, section: 0, title: copy.languageCode.hasPrefix("ru") ? "Канал Jerkgram" : "Jerkgram Channel", detail: "", content: .destination(.channel)))
        entries.append(ProjectEntry(stableId: 2, section: 0, title: copy.languageCode.hasPrefix("ru") ? "Сообщество" : "Community", detail: "", content: .destination(.community)))
        entries.append(ProjectEntry(stableId: 3, section: 0, title: "GitHub", detail: "", content: .destination(.repository)))
        entries.append(ProjectEntry(stableId: 4, section: 0, title: copy.languageCode.hasPrefix("ru") ? "Поддержать проект" : "Support the Project", detail: "", content: .destination(.support)))
        entries.append(ProjectEntry(stableId: 5, section: 2, title: copy.privacy.uppercased(), detail: "", content: .privacy))
        entries.append(ProjectEntry(stableId: 6, section: 2, title: copy.anonymousAnalytics, detail: "", content: .usage(usage)))
        entries.append(ProjectEntry(stableId: 7, section: 2, title: strings.usageNote, detail: "", content: .note))
        let state = ItemListControllerState(presentationData: presentation, title: .text(strings.about), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        let list = ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks, animateChanges: false)
        return (state, (list, actions))
    }
    let controller = JerkgramPageController(context: context, state: signal)
    actions.controller = controller
    controller.didAppear = { _ in JerkgramUsagePreference.shared.refresh() }
    return controller
}
