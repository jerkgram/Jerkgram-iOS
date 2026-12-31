import Foundation
import UIKit
import Display
import AsyncDisplayKit
import ComponentFlow
import SwiftSignalKit
import ViewControllerComponent
import ComponentDisplayAdapters
import TelegramPresentationData
import AccountContext
import TelegramCore
import MultilineTextComponent
import EmojiStatusComponent
import AnimatedTextComponent


/// Account-local storage categories rendered by Telegram's original chart.
public struct JerkgramStorageChartCategory {
    public let id: String
    public let title: String
    public let bytes: Int64
    let standaloneBytes: Int64
    public let color: UIColor

    public init(id: String, title: String, bytes: Int64, standaloneBytes: Int64? = nil, color: UIColor) {
        self.id = id
        self.title = title
        self.bytes = bytes
        self.standaloneBytes = standaloneBytes ?? bytes
        self.color = color
    }

    func size(for selected: Set<String>) -> Int64 {
        guard selected.contains(self.id) else { return self.bytes }
        if self.id == "media" && !selected.contains("messages") { return self.standaloneBytes }
        if self.id == "messages" && !selected.contains("media") { return self.standaloneBytes }
        return self.bytes
    }
}

/// The storage screen's chart, animated center total, native selectable category legend
/// and action block. Selection uses StorageCategoriesComponent; explicit local deletion never
/// calls Telegram's clearStorage cache API.
private final class JerkgramStorageOverviewComponent: Component {
    typealias EnvironmentType = Empty
    let theme: PresentationTheme
    let strings: PresentationStrings
    let categories: [JerkgramStorageChartCategory]
    let safeInsets: UIEdgeInsets
    let decimalSeparator: String
    let isCleaning: Bool
    let cleanup: (Set<String>) -> Void

    init(theme: PresentationTheme, strings: PresentationStrings, categories: [JerkgramStorageChartCategory], safeInsets: UIEdgeInsets, decimalSeparator: String, isCleaning: Bool, cleanup: @escaping (Set<String>) -> Void) {
        self.theme = theme
        self.strings = strings
        self.categories = categories
        self.safeInsets = safeInsets
        self.decimalSeparator = decimalSeparator
        self.isCleaning = isCleaning
        self.cleanup = cleanup
    }

    static func == (lhs: JerkgramStorageOverviewComponent, rhs: JerkgramStorageOverviewComponent) -> Bool {
        return lhs.theme === rhs.theme && lhs.strings === rhs.strings && lhs.safeInsets == rhs.safeInsets && lhs.decimalSeparator == rhs.decimalSeparator && lhs.isCleaning == rhs.isCleaning && lhs.categories.count == rhs.categories.count && zip(lhs.categories, rhs.categories).allSatisfy { a, b in
            a.id == b.id && a.title == b.title && a.bytes == b.bytes && a.standaloneBytes == b.standaloneBytes && a.color == b.color
        }
    }

    final class View: UIView {
        private let chart = ComponentView<Empty>()
        private let total = ComponentView<Empty>()
        private let title = ComponentView<Empty>()
        private let explanation = ComponentView<Empty>()
        private let categories = ComponentView<Empty>()
        private var chartAnimationVisible = false
        private var selectedCategories: Set<StorageUsageScreenComponent.Category> = [.avatars, .photos, .files]

        func setChartAnimationVisible(_ visible: Bool) {
            self.chartAnimationVisible = visible
            (self.chart.view as? PieChartComponent.View)?.setChartVisible(visible)
        }

        func update(component: JerkgramStorageOverviewComponent, availableSize: CGSize, state: EmptyComponentState, transition: ComponentTransition) -> CGSize {
            let ru = component.strings.baseLanguageCode.lowercased().hasPrefix("ru")
            // Keys identify display categories only, never Telegram cache kinds.
            func key(_ id: String) -> StorageUsageScreenComponent.Category {
                switch id {
                case "media": return .photos
                case "messages": return .files
                case "profiles": return .avatars
                default: return .misc
                }
            }
            let nonempty = component.categories.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
            let checked = self.selectedCategories
            let selected = Set(nonempty.filter { checked.contains(key($0.id)) }.map { $0.id })
            let displayBytes = nonempty.reduce(Int64(0)) { sum, category in
                sum + (selected.contains(category.id) ? category.size(for: selected) : 0)
            }
            let decimalSeparator = component.decimalSeparator
            let listCategories = nonempty.map { category -> StorageCategoriesComponent.CategoryData in
                let bytes = category.size(for: selected)
                let fraction = selected.contains(category.id) && displayBytes > 0 ? Double(bytes) / Double(displayBytes) : 0.0
                return .init(key: key(category.id), color: category.color, title: category.title, size: bytes, sizeFraction: fraction, isSelected: selected.contains(category.id), subcategories: [])
            }
            let chartItems = listCategories.map { category -> PieChartComponent.ChartData.Item in
                return PieChartComponent.ChartData.Item(id: category.key, displayValue: category.sizeFraction, displaySize: category.size, value: category.sizeFraction, color: category.color, particle: category.key.particle, title: category.title, mergeable: false, mergeFactor: 1.0, decimalSeparator: decimalSeparator)
            }
            let sideInset = 16.0 + component.safeInsets.left
            let rightSideInset = 16.0 + component.safeInsets.right
            let bandWidth = max(0.0, availableSize.width - component.safeInsets.left - component.safeInsets.right)
            let centerX = component.safeInsets.left + bandWidth * 0.5
            var y: CGFloat = 19.0
            self.chart.parentState = state
            let chartSize = self.chart.update(transition: transition, component: AnyComponent(PieChartComponent(theme: component.theme, strings: component.strings, emptyColor: component.theme.list.itemSecondaryTextColor, chartData: .init(items: chartItems))), environment: {}, containerSize: CGSize(width: bandWidth, height: 200.0))
            (self.chart.view as? PieChartComponent.View)?.setChartVisible(self.chartAnimationVisible)
            let chartFrame = CGRect(origin: CGPoint(x: component.safeInsets.left, y: y), size: chartSize)
            if let view = self.chart.view {
                if view.superview == nil { self.addSubview(view) }
                transition.setFrame(view: view, frame: chartFrame)
            }
            // Same AnimatedTextComponent and size/typeface as StorageUsageScreen.
            let sizeText = dataSizeString(displayBytes, forceDecimal: true, formatting: DataSizeStringFormatting(strings: component.strings, decimalSeparator: decimalSeparator))
            var items: [AnimatedTextComponent.Item] = []
            var remaining = sizeText
            if let range = remaining.range(of: decimalSeparator) {
                items.append(.init(id: "n-full", content: .text(String(remaining[..<range.lowerBound]))))
                items.append(.init(id: "dot", content: .text(decimalSeparator)))
                remaining = String(remaining[range.upperBound...])
            }
            if let index = remaining.firstIndex(of: " ") {
                items.append(.init(id: "n-fract", content: .text(String(remaining[..<index]))))
                remaining = String(remaining[index...])
            }
            if !remaining.isEmpty { items.append(.init(id: "rest", isUnbreakable: true, content: .text(remaining))) }
            let totalSize = self.total.update(transition: transition, component: AnyComponent(AnimatedTextComponent(font: Font.with(size: 20.0, design: .round, weight: .bold), color: component.theme.list.itemPrimaryTextColor, items: items)), environment: {}, containerSize: CGSize(width: 100.0, height: 100.0))
            if let view = self.total.view {
                if view.superview == nil { self.addSubview(view) }
                // Original empty chart uses a 92 pt center, populated chart 200.
                let chartHeight: CGFloat = nonempty.isEmpty ? 92.0 : chartSize.height
                view.bounds = CGRect(origin: .zero, size: totalSize)
                transition.setPosition(view: view, position: CGPoint(x: centerX, y: chartFrame.minY + chartHeight * 0.5))
                view.isUserInteractionEnabled = false
                view.isAccessibilityElement = true
                view.accessibilityLabel = ru ? "Локальные данные Jerkgram" : "Jerkgram Local Data"
                view.accessibilityValue = sizeText
            }
            y += (nonempty.isEmpty ? 100.0 : chartSize.height) + 23.0
            let titleSize = self.title.update(transition: transition, component: AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: ru ? "Локальные данные Jerkgram" : "Jerkgram Local Data", font: Font.semibold(20.0), textColor: component.theme.list.itemPrimaryTextColor)), horizontalAlignment: .center, maximumNumberOfLines: 0)), environment: {}, containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset, height: 1000.0))
            if let view = self.title.view {
                if view.superview == nil { self.addSubview(view) }
                view.accessibilityTraits = .header
                transition.setFrame(view: view, frame: CGRect(origin: CGPoint(x: centerX - titleSize.width * 0.5, y: y), size: titleSize))
            }
            y += titleSize.height + 24.0
            self.categories.parentState = state
            let categoriesSize = self.categories.update(transition: transition, component: AnyComponent(StorageCategoriesComponent(
                theme: component.theme, strings: component.strings, decimalSeparator: decimalSeparator,
                isBusy: component.isCleaning, categories: listCategories.filter { $0.key != .misc },
                isOtherExpanded: false, selectedBytes: displayBytes,
                actionTitle: component.isCleaning ? (ru ? "Очистка…" : "Cleaning…") : (ru ? "Удалить выбранное" : "Delete Selected"),
                displayAction: true, toggleCategorySelection: { [weak self, weak state] category in
                guard let self, !component.isCleaning,
                      let id = nonempty.first(where: { key($0.id) == category })?.id, id != "other" else { return }
                if self.selectedCategories.contains(category) { self.selectedCategories.remove(category) } else { self.selectedCategories.insert(category) }
                state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.3, curve: .spring)))
            }, toggleOtherExpanded: {}, clearAction: { [weak self] in
                guard let self, !component.isCleaning, displayBytes > 0, self.selectedCategories == checked else { return }
                component.cleanup(selected)
            })), environment: {}, containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset, height: 10000.0))
            if let view = self.categories.view {
                if view.superview == nil { self.addSubview(view) }
                transition.setFrame(view: view, frame: CGRect(origin: CGPoint(x: sideInset, y: y), size: categoriesSize))
            }
            y += categoriesSize.height + 8.0
            var explanationText = ru
                ? "Показан размер выбранных записей. Служебные данные останутся, поэтому на диске может освободиться меньше места. Настройки и правила хранения сохранятся."
                : "This is the size of the selected records. Service data stays on disk, so clearing may free less space. Settings and retention rules will be kept."
            if nonempty.contains(where: { $0.standaloneBytes < $0.bytes }) {
                explanationText = (ru
                    ? "Чтобы удалить копии переписок вместе с вложениями, отметьте и историю сообщений, и восстановленные медиа.\n\n"
                    : "To remove saved conversations with their attachments, select both Message History and Recovered Media.\n\n") + explanationText
            }
            let explanationSize = self.explanation.update(transition: transition, component: AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: explanationText, font: Font.regular(13.0), textColor: component.theme.list.freeTextColor)), maximumNumberOfLines: 0)), environment: {}, containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset - 30.0, height: 10000.0))
            if let view = self.explanation.view {
                if view.superview == nil { self.addSubview(view) }
                transition.setFrame(view: view, frame: CGRect(origin: CGPoint(x: sideInset + 15.0, y: y), size: explanationSize))
            }
            return CGSize(width: availableSize.width, height: y + explanationSize.height + 24.0)
        }
    }
    func makeView() -> View { return View(frame: .zero) }
    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<Empty>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, state: state, transition: transition)
    }
}

/// Hosted inside a native ListViewItem; ItemList owns navigation insets,
/// scrolling and policy rows, so no nested scroll view fights gesture handling.
public final class JerkgramStorageOverviewView: UIView {
    private let overview = ComponentView<Empty>()
    private var animationVisible = false
    public override init(frame: CGRect) { super.init(frame: frame) }
    public required init?(coder: NSCoder) { preconditionFailure() }

    public func setChartAnimationVisible(_ visible: Bool) {
        self.animationVisible = visible
        (self.overview.view as? JerkgramStorageOverviewComponent.View)?.setChartAnimationVisible(visible)
    }

    @discardableResult
    public func update(theme: PresentationTheme, strings: PresentationStrings, categories: [JerkgramStorageChartCategory], width: CGFloat, safeInsets: UIEdgeInsets, isCleaning: Bool, decimalSeparator: String? = nil, cleanup: @escaping (Set<String>) -> Void) -> CGSize {
        let size = self.overview.update(transition: .immediate, component: AnyComponent(JerkgramStorageOverviewComponent(theme: theme, strings: strings, categories: categories, safeInsets: safeInsets, decimalSeparator: decimalSeparator ?? Locale(identifier: strings.baseLanguageCode).decimalSeparator ?? ".", isCleaning: isCleaning, cleanup: cleanup)), environment: {}, containerSize: CGSize(width: width, height: 10000.0))
        self.setChartAnimationVisible(self.animationVisible)
        if let view = self.overview.view {
            if view.superview == nil { self.addSubview(view) }
            view.frame = CGRect(origin: .zero, size: size)
        }
        return size
    }
}
