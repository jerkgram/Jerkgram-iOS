import Foundation
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import TelegramCore

private final class JerkgramStarsEditorArguments {
    let context: AccountContext
    let setEnabled: (Bool) -> Void
    let setAmount: (String) -> Void
    let applyPreset: (Int64) -> Void

    init(context: AccountContext, setEnabled: @escaping (Bool) -> Void, setAmount: @escaping (String) -> Void, applyPreset: @escaping (Int64) -> Void) {
        self.context = context
        self.setEnabled = setEnabled
        self.setAmount = setAmount
        self.applyPreset = applyPreset
    }
}

private enum JerkgramStarsEditorEntry: ItemListNodeEntry {
    case balance(String, String)
    case toggle(Int32, String, Bool)
    case input(Int32, String, String)
    case preset(Int32, String, Int64)
    case info(Int32, String)

    var section: ItemListSectionId {
        switch self {
        case .balance: return 0
        case .toggle, .input: return 1
        case .preset: return 2
        case .info: return 3
        }
    }

    var stableId: Int32 {
        switch self {
        case .balance: return -1
        case let .toggle(id, _, _), let .input(id, _, _), let .preset(id, _, _), let .info(id, _): return id
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId == rhs.stableId && String(describing: lhs) == String(describing: rhs)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.stableId < rhs.stableId }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! JerkgramStarsEditorArguments
        switch self {
        case let .balance(amount, status):
            return JerkgramLocalBalanceHeaderItem(presentationData: arguments.context.sharedContext.currentPresentationData.with { $0 }, currency: .stars, amount: amount, status: status)
        case let .toggle(_, title, value):
            return ItemListSwitchItem(
                presentationData: presentationData, systemStyle: .glass, title: title, value: value,
                maximumNumberOfLines: 0, sectionId: self.section, style: .blocks,
                updated: { arguments.setEnabled($0) }, action: { arguments.setEnabled(!value) }
            )
        case let .input(_, title, value):
            return ItemListSingleLineInputItem(
                presentationData: presentationData, systemStyle: .glass,
                title: NSAttributedString(string: title, textColor: presentationData.theme.list.itemPrimaryTextColor),
                text: value, placeholder: "0", type: .regular(capitalization: false, autocorrection: false),
                returnKeyType: .done, alignment: .right, spacing: 16.0,
                clearType: .onFocus, maxLength: 20, selectAllOnFocus: true,
                sectionId: self.section,
                textUpdated: { arguments.setAmount(jerkgramSanitizeStarsDraft($0)) },
                shouldUpdateText: { jerkgramIsValidStarsDraft($0) }, action: {}
            )
        case let .preset(_, title, value):
            return ItemListActionItem(
                presentationData: presentationData, systemStyle: .glass, title: title, kind: .generic,
                alignment: .center, sectionId: self.section, style: .blocks,
                action: { arguments.applyPreset(value) }
            )
        case let .info(_, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private func jerkgramIsValidStarsDraft(_ text: String) -> Bool {
    return JerkgramEditorAmount.accepts(text, gram: false)
}

private func jerkgramSanitizeStarsDraft(_ text: String) -> String {
    return JerkgramLocalGramBalance.sanitize(text)
}

private func jerkgramStarsPreset(_ current: String, delta: Int64) -> String {
    return JerkgramEditorAmount.adding(delta, to: current, gram: false)
}

public func jerkgramStarsEditorController(context: AccountContext) -> ViewController {
    let accountPeerId = context.account.jerkgramPreferenceId
    let initial = JerkgramLocalStarsBalance.selection(accountPeerId: accountPeerId)
    let autosave = JerkgramBalanceAutosave(initial: initial, normalize: JerkgramLocalStarsBalance.savedAmount, commit: { previous, next in
        JerkgramLocalStarsBalance.commit(accountPeerId: accountPeerId, enabled: next.enabled, amount: next.amount, replacing: previous)
    })
    let stateValue = Atomic(value: initial)
    let statePromise = ValuePromise(initial, ignoreRepeated: true)

    func update(_ transform: (inout JerkgramLocalBalanceSelection) -> Void) {
        let value = stateValue.modify { current in
            var current = current
            transform(&current)
            return current
        }
        statePromise.set(value)
        autosave.update(value)
    }

    let arguments = JerkgramStarsEditorArguments(
        context: context,
        setEnabled: { value in update { $0.enabled = value } },
        setAmount: { value in update { $0.amount = value } },
        applyPreset: { value in update { $0.amount = jerkgramStarsPreset($0.amount, delta: value) } }
    )

    let signal = combineLatest(context.sharedContext.presentationData, statePromise.get())
    |> deliverOnMainQueue
    |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let strings = presentationData.strings.jerkgram
        let amount = JerkgramLocalBalancePresentation.formattedAmount(raw: state.amount, dateTimeFormat: presentationData.dateTimeFormat)
        let status = JerkgramLocalBalancePresentation.status(enabled: state.enabled, languageCode: strings.languageCode)
        let entries: [JerkgramStarsEditorEntry] = [
            .balance(amount, status),
            .toggle(2, strings.localStarsBalance, state.enabled),
            .input(3, strings.starsBalance, state.amount),
            .preset(4, "+ 100 Stars", 100),
            .preset(5, "+ 1 000 Stars", 1000),
            .preset(6, "+ 10 000 Stars", 10000),
            .info(7, strings.starsEditorHint)
        ]
        return (
            ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData), title: .text(strings.starsBalance),
                leftNavigationButton: nil, rightNavigationButton: nil,
                backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
            ),
            (ItemListNodeState(
                presentationData: ItemListPresentationData(presentationData), entries: entries,
                style: .blocks,
                animateChanges: false
            ), arguments as Any)
        )
    }
    let controller = ItemListController(context: context, state: signal)
    controller.preparesInitialSettingsTheme = true
    jerkgramReportBalanceFailures(autosave, controller: controller, context: context)
    controller.willDisappear = { _ in autosave.flush() }
    return controller
}
