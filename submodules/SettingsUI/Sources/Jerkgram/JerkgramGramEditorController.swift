import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import TelegramCore
import TelegramStringFormatting
import AlertUI
import PresentationDataUtils

private final class JerkgramGramEditorArguments {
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

private enum JerkgramGramEditorEntry: ItemListNodeEntry {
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
        let arguments = arguments as! JerkgramGramEditorArguments
        switch self {
        case let .balance(amount, status):
            return JerkgramLocalBalanceHeaderItem(presentationData: arguments.context.sharedContext.currentPresentationData.with { $0 }, currency: .gram, amount: amount, status: status)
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
                textUpdated: { arguments.setAmount(jerkgramSanitizeGramDraft($0)) },
                shouldUpdateText: { jerkgramIsValidGramDraft($0) }, action: {}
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

private func jerkgramIsValidGramDraft(_ text: String) -> Bool {
    return JerkgramEditorAmount.accepts(text, gram: true)
}

private func jerkgramSanitizeGramDraft(_ text: String) -> String {
    return JerkgramLocalGramBalance.sanitize(text)
}

private func jerkgramSavedGramAmount(_ text: String) -> String? {
    return JerkgramEditorAmount.saved(text, gram: true)
}

private func jerkgramGramPreset(_ current: String, delta: Int64) -> String {
    return JerkgramEditorAmount.adding(delta, to: current, gram: true)
}

func jerkgramReportBalanceFailures(_ autosave: JerkgramBalanceAutosave, controller: ItemListController, context: AccountContext) {
    autosave.didFail = { [weak controller] in
        guard let controller, controller.viewIfLoaded?.window != nil else { return }
        let data = context.sharedContext.currentPresentationData.with { $0 }
        let text = data.strings.jerkgram.languageCode.hasPrefix("ru")
            ? "Не удалось сохранить локальный баланс. Откройте настройки заново и повторите попытку."
            : "Could not save the local balance. Reopen settings and try again."
        controller.present(textAlertController(context: context, title: "Jerkgram", text: text,
            actions: [TextAlertAction(type: .defaultAction, title: data.strings.Common_OK, action: {})]), in: .window(.root))
    }
}

public func jerkgramGramEditorController(context: AccountContext) -> ViewController {
    let accountPeerId = context.account.jerkgramPreferenceId
    let initial = JerkgramLocalGramBalance.selection(accountPeerId: accountPeerId)
    let autosave = JerkgramBalanceAutosave(initial: initial, normalize: jerkgramSavedGramAmount, commit: { previous, next in
        JerkgramLocalGramBalance.commit(accountPeerId: accountPeerId, enabled: next.enabled, amount: next.amount, replacing: previous)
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

    let arguments = JerkgramGramEditorArguments(
        context: context,
        setEnabled: { value in
            update { $0.enabled = value }
            autosave.flush() // Toggle affects already-open balance surfaces immediately.
        },
        setAmount: { value in update { $0.amount = value } },
        applyPreset: { value in update { $0.amount = jerkgramGramPreset($0.amount, delta: value) } }
    )

    let nativeBalance: Signal<Int64?, NoError>
    if let tonContext = context.tonContext {
        nativeBalance = tonContext.state |> map { $0?.balance.value }
    } else {
        nativeBalance = .single(nil)
    }
    let signal = combineLatest(context.sharedContext.presentationData, statePromise.get(), nativeBalance)
    |> deliverOnMainQueue
    |> map { presentationData, state, nativeBalance -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let strings = presentationData.strings.jerkgram
        let amount: String
        if state.enabled {
            amount = JerkgramLocalBalancePresentation.formattedAmount(raw: state.amount, dateTimeFormat: presentationData.dateTimeFormat)
        } else if let nativeBalance {
            amount = formatTonAmountText(nativeBalance, dateTimeFormat: presentationData.dateTimeFormat)
        } else {
            amount = "…" // Native balance not available yet; never substitute the saved zero.
        }
        let status = JerkgramLocalBalancePresentation.status(enabled: state.enabled, languageCode: strings.languageCode)
        let entries: [JerkgramGramEditorEntry] = [
            .balance(amount, status),
            .toggle(2, strings.localGramBalance, state.enabled),
            .input(3, strings.gramBalance, state.amount),
            .preset(4, "+ 100 GRAM", 100),
            .preset(5, "+ 1 000 GRAM", 1000),
            .preset(6, "+ 10 000 GRAM", 10000),
            .info(7, strings.gramEditorHint)
        ]
        return (
            ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData), title: .text(strings.gramBalance),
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
