import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext

extension JerkgramSendStyle {
    func styledTitle(_ text: String, size: CGFloat, color: UIColor) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]
        switch self {
        case .normal, .spoiler:
            attributes[.font] = Font.jerkgram(ofSize: size)
        case .bold:
            attributes[.font] = Font.jerkgramEmphasis(size, weight: .bold) ?? UIFont.boldSystemFont(ofSize: size)
        case .italic:
            attributes[.font] = Font.italic(size)
        case .monospace:
            attributes[.font] = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        case .underline, .strikethrough:
            attributes[.font] = Font.jerkgram(ofSize: size)
            attributes[self == .underline ? .underlineStyle : .strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    func detailLabel(_ text: String, color: UIColor) -> NSAttributedString {
        self.styledTitle(text, size: 15.0, color: color)
    }

    static func title(raw: String, language: String) -> String {
        let strings = JerkgramStrings(baseLanguageCode: language)
        switch Self(rawValue: raw) ?? .normal {
        case .normal: return strings.sendStyleNormal
        case .bold: return strings.sendStyleBold
        case .italic: return strings.sendStyleItalic
        case .monospace: return strings.sendStyleMonospace
        case .strikethrough: return strings.sendStyleStrikethrough
        case .underline: return strings.sendStyleUnderline
        case .spoiler: return strings.sendStyleSpoiler
        }
    }
}

private struct SendStyleActions {
    let context: AccountContext
    let preference: JerkgramSendStylePreference
}

private enum SendStyleEntry: ItemListNodeEntry {
    case preview(PresentationData, String)
    case option(Int32, JerkgramSendStyle, String, Bool, ObjectIdentifier, CGFloat)

    var section: ItemListSectionId {
        if case .preview = self { return 0 }
        return 1
    }

    var stableId: Int32 {
        switch self {
        case .preview: return -1
        case let .option(index, _, _, _, _, _): return index
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! SendStyleActions
        switch self {
        case let .preview(data, raw):
            return JerkgramSendStylePreviewItem(context: actions.context,
                presentationData: data.withUpdated(theme: presentationData.theme), style: raw, sectionId: self.section)
        case let .option(_, style, title, checked, _, _):
            return ItemListCheckboxItem(
                presentationData: presentationData, systemStyle: .glass, title: title,
                attributedTitle: style.styledTitle(title, size: presentationData.fontSize.itemListBaseFontSize, color: presentationData.theme.list.itemPrimaryTextColor),
                style: .right, checked: checked, zeroSeparatorInsets: false,
                sectionId: self.section, action: { actions.preference.select(style) }
            )
        }
    }
}

func jerkgramSendStyleController(context: AccountContext, preference: JerkgramSendStylePreference) -> ItemListController {
    let actions = SendStyleActions(context: context, preference: preference)
    let signal = combineLatest(context.sharedContext.presentationData, preference.changes)
    |> deliverOnMainQueue
    |> map { data, raw -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let language = data.strings.baseLanguageCode
        let style = JerkgramSendStyle(rawValue: raw)
        var entries: [SendStyleEntry] = [.preview(data, raw)]
        for (index, option) in JerkgramSendStyle.allCases.enumerated() {
            let title = JerkgramSendStyle.title(raw: option.rawValue, language: language)
            entries.append(.option(Int32(index), option, title, style == option, ObjectIdentifier(data.theme), data.listsFontSize.itemListBaseFontSize))
        }
        let presentation = ItemListPresentationData(data)
        let state = ItemListControllerState(presentationData: presentation, title: .text(data.strings.jerkgram.sendStyle), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back), animateChanges: false)
        let list = ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks, animateChanges: false)
        return (state, (list, actions))
    }
    let controller = ItemListController(context: context, state: signal)
    controller.didAppear = { _ in preference.refresh() }
    return controller
}
