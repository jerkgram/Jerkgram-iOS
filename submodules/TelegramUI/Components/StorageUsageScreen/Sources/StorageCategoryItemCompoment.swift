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
import TelegramStringFormatting
import CheckNode

final class StorageCategoryItemComponent: Component {
    enum ActionType {
        case toggle
        case generic
    }
    
    let theme: PresentationTheme
    let strings: PresentationStrings
    let decimalSeparator: String
    let isBusy: Bool
    let category: StorageCategoriesComponent.CategoryData
    let isExpandedLevel: Bool
    let isExpanded: Bool
    let hasNext: Bool
    let action: (StorageUsageScreenComponent.Category, ActionType) -> Void
    
    init(
        theme: PresentationTheme,
        strings: PresentationStrings,
        decimalSeparator: String,
        isBusy: Bool,
        category: StorageCategoriesComponent.CategoryData,
        isExpandedLevel: Bool,
        isExpanded: Bool,
        hasNext: Bool,
        action: @escaping (StorageUsageScreenComponent.Category, ActionType) -> Void
    ) {
        self.theme = theme
        self.strings = strings
        self.decimalSeparator = decimalSeparator
        self.isBusy = isBusy
        self.category = category
        self.isExpandedLevel = isExpandedLevel
        self.isExpanded = isExpanded
        self.hasNext = hasNext
        self.action = action
    }
    
    static func ==(lhs: StorageCategoryItemComponent, rhs: StorageCategoryItemComponent) -> Bool {
        if lhs.theme !== rhs.theme {
            return false
        }
        if lhs.strings !== rhs.strings || lhs.decimalSeparator != rhs.decimalSeparator || lhs.isBusy != rhs.isBusy {
            return false
        }
        if lhs.category != rhs.category {
            return false
        }
        if lhs.isExpandedLevel != rhs.isExpandedLevel {
            return false
        }
        if lhs.isExpanded != rhs.isExpanded {
            return false
        }
        if lhs.hasNext != rhs.hasNext {
            return false
        }
        return true
    }
    
    class View: HighlightTrackingButton {
        private let checkLayer: CheckLayer
        private let title = ComponentView<Empty>()
        private let titleValue = ComponentView<Empty>()
        private let label = ComponentView<Empty>()
        private var iconView: UIImageView?
        private let separatorLayer: SimpleLayer
        
        private let checkButtonArea: HighlightTrackingButton
        
        private let subcategoryClippingContainer: UIView
        private var itemViews: [StorageUsageScreenComponent.Category: ComponentView<Empty>] = [:]
        
        private var component: StorageCategoryItemComponent?
        
        private var highlightBackgroundFrame: CGRect?
        private var highlightBackgroundLayer: SimpleLayer?
        
        override init(frame: CGRect) {
            self.checkLayer = CheckLayer()
            self.separatorLayer = SimpleLayer()
            
            self.checkButtonArea = HighlightTrackingButton()
            
            self.subcategoryClippingContainer = UIView()
            self.subcategoryClippingContainer.clipsToBounds = true
            
            super.init(frame: frame)
            
            self.addSubview(self.subcategoryClippingContainer)
            
            self.layer.addSublayer(self.separatorLayer)
            self.layer.addSublayer(self.checkLayer)
            
            self.addSubview(self.checkButtonArea)
            
            self.highligthedChanged = { [weak self] isHighlighted in
                guard let self, let component = self.component, let highlightBackgroundFrame = self.highlightBackgroundFrame else {
                    return
                }
                
                if isHighlighted {
                    self.superview?.bringSubviewToFront(self)
                    
                    let highlightBackgroundLayer: SimpleLayer
                    if let current = self.highlightBackgroundLayer {
                        highlightBackgroundLayer = current
                    } else {
                        highlightBackgroundLayer = SimpleLayer()
                        self.highlightBackgroundLayer = highlightBackgroundLayer
                        self.layer.insertSublayer(highlightBackgroundLayer, above: self.separatorLayer)
                        highlightBackgroundLayer.backgroundColor = component.theme.list.itemHighlightedBackgroundColor.cgColor
                    }
                    highlightBackgroundLayer.frame = highlightBackgroundFrame
                    highlightBackgroundLayer.opacity = 1.0
                } else {
                    if let highlightBackgroundLayer = self.highlightBackgroundLayer {
                        self.highlightBackgroundLayer = nil
                        highlightBackgroundLayer.animateAlpha(from: 1.0, to: 0.0, duration: 0.25, removeOnCompletion: false, completion: { [weak highlightBackgroundLayer] _ in
                            highlightBackgroundLayer?.removeFromSuperlayer()
                        })
                    }
                }
            }
            self.addTarget(self, action: #selector(self.pressed), for: .touchUpInside)
            
            self.checkButtonArea.addTarget(self, action: #selector(self.checkPressed), for: .touchUpInside)
        }
        
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
        
        @objc private func pressed() {
            guard let component = self.component, !component.isBusy else {
                return
            }
            component.action(component.category.key, .generic)
        }
        
        // VoiceOver: the row is one button ("Misc, 82.8%" = "529.6 MB", selected while its check is on; activation is
        // the row tap), followed by the subcategory rows while expanded. A row with subcategories expands on
        // activation and toggles its check through a Select/Deselect action, as the check area does.
        private var accessibilityRowTexts: (label: String, value: String) = ("", "")
        private var accessibilityRowHeight: CGFloat = 52.0
        private var rowAccessibilityElement: RowAccessibilityElement?
        
        private final class RowAccessibilityElement: UIAccessibilityElement {
            var activate: (() -> Bool)?
            
            override func accessibilityActivate() -> Bool {
                return self.activate?() ?? false
            }
        }
        
        override var isAccessibilityElement: Bool {
            get {
                return false
            } set(value) {
            }
        }
        
        // A plain container for VoiceOver (it is a UIButton for the touch handling only).
        override var accessibilityTraits: UIAccessibilityTraits {
            get {
                return []
            } set(value) {
            }
        }
        
        override var accessibilityElements: [Any]? {
            get {
                guard let component = self.component else {
                    return nil
                }
                let element: RowAccessibilityElement
                if let current = self.rowAccessibilityElement {
                    element = current
                } else {
                    element = RowAccessibilityElement(accessibilityContainer: self)
                    element.activate = { [weak self] in
                        guard let self, self.component?.isBusy == false else { return false }
                        self.pressed()
                        return true
                    }
                    self.rowAccessibilityElement = element
                }
                element.accessibilityLabel = self.accessibilityRowTexts.label
                element.accessibilityValue = self.accessibilityRowTexts.value
                element.accessibilityTraits = component.category.isSelected ? [.button, .selected] : [.button]
                if component.isBusy {
                    element.accessibilityTraits.insert(.notEnabled)
                }
                element.accessibilityFrameInContainerSpace = CGRect(origin: CGPoint(), size: CGSize(width: self.bounds.width, height: self.accessibilityRowHeight))
                if component.isBusy || component.category.subcategories.isEmpty {
                    element.accessibilityCustomActions = nil
                } else {
                    let actionTitle = component.category.isSelected ? component.strings.StorageManagement_ContextDeselect : component.strings.StorageManagement_ContextSelect
                    element.accessibilityCustomActions = [UIAccessibilityCustomAction(name: actionTitle, actionHandler: { [weak self] _ in
                        guard let self, self.component?.isBusy == false else { return false }
                        self.checkPressed()
                        return true
                    })]
                }
                
                var elements: [Any] = [element]
                let subcategoryViews = self.itemViews.values.compactMap { $0.view }.filter { $0.superview != nil && $0.alpha > 0.01 }.sorted { $0.frame.minY < $1.frame.minY }
                elements.append(contentsOf: subcategoryViews)
                return elements
            } set(value) {
            }
        }
        
        @objc private func checkPressed() {
            guard let component = self.component, !component.isBusy else {
                return
            }
            component.action(component.category.key, .toggle)
        }
        
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard let result = super.hitTest(point, with: event) else {
                return nil
            }
            if result === self.subcategoryClippingContainer {
                return self
            }
            return result
        }
        
        func update(component: StorageCategoryItemComponent, availableSize: CGSize, state: EmptyComponentState, environment: Environment<Empty>, transition: ComponentTransition) -> CGSize {
            let themeUpdated = self.component?.theme !== component.theme || self.component?.category.color != component.category.color
            
            self.component = component
            self.isUserInteractionEnabled = !component.isBusy
            
            var leftInset: CGFloat = 62.0
            var additionalLeftInset: CGFloat = 0.0
            
            if component.isExpandedLevel {
                additionalLeftInset += 45.0
            }
            leftInset += additionalLeftInset
            
            let rightInset: CGFloat = 16.0
            
            var availableWidth: CGFloat = availableSize.width - leftInset - rightInset
            
            if !component.category.subcategories.isEmpty {
                let iconView: UIImageView
                if let current = self.iconView {
                    iconView = current
                    if themeUpdated {
                        iconView.image = PresentationResourcesItemList.disclosureArrowImage(component.theme)
                    }
                } else {
                    iconView = UIImageView()
                    iconView.image = PresentationResourcesItemList.disclosureArrowImage(component.theme)
                    self.iconView = iconView
                    self.addSubview(iconView)
                }
                
                if let image = iconView.image {
                    availableWidth -= image.size.width + 6.0
                    transition.setBounds(view: iconView, bounds: CGRect(origin: CGPoint(), size: image.size))
                }
            } else if let iconView = self.iconView {
                self.iconView = nil
                iconView.removeFromSuperview()
            }
            
            let rowWidth = max(1.0, availableWidth)
            availableWidth = rowWidth
            let fractionString = StorageUsagePresentation.percentage(component.category.sizeFraction, decimalSeparator: component.decimalSeparator)
            let sizeString = dataSizeString(Int(component.category.size), formatting: DataSizeStringFormatting(strings: component.strings, decimalSeparator: component.decimalSeparator))
            let labelSize = self.label.update(
                transition: transition,
                component: AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: sizeString, font: Font.regular(17.0), textColor: component.theme.list.itemSecondaryTextColor)))),
                environment: {},
                containerSize: CGSize(width: availableWidth, height: 100.0)
            )
            
            let titleValueSize = self.titleValue.update(
                transition: .immediate,
                component: AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: fractionString, font: Font.regular(17.0), textColor: component.theme.list.itemSecondaryTextColor)))),
                environment: {},
                containerSize: CGSize(width: availableWidth, height: 100.0)
            )
            let layout = StorageUsagePresentation.legendLayout(width: rowWidth, fraction: titleValueSize.width, size: labelSize.width)
            let stacked = layout != .inline
            let titleWidth = stacked ? rowWidth : rowWidth - titleValueSize.width - labelSize.width - (titleValueSize.width > 0 ? 8.0 : 4.0)
            
            self.accessibilityRowTexts = (fractionString.isEmpty ? component.category.title : "\(component.category.title), \(fractionString)", sizeString)
            
            let titleSize = self.title.update(
                transition: transition,
                component: AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: component.category.title, font: Font.regular(17.0), textColor: component.theme.list.itemPrimaryTextColor)), maximumNumberOfLines: 0)),
                environment: {},
                containerSize: CGSize(width: titleWidth, height: availableSize.height)
            )
            
            let detailHeight: CGFloat
            switch layout {
            case .inline:
                detailHeight = 0.0
            case .detailsBelow:
                detailHeight = max(labelSize.height, titleValueSize.height) + 4.0
            case .separateLines:
                detailHeight = labelSize.height + titleValueSize.height + 8.0
            }
            var height = max(52.0, titleSize.height + 32.0 + detailHeight)
            self.accessibilityRowHeight = height
            let titleFrame = CGRect(origin: CGPoint(x: leftInset, y: floor((height - titleSize.height - detailHeight) / 2.0)), size: titleSize)
            let titleValueFrame = CGRect(origin: CGPoint(x: stacked ? leftInset : titleFrame.maxX + 4.0, y: stacked ? titleFrame.maxY + 4.0 : floor((height - titleValueSize.height) / 2.0)), size: titleValueSize)
            let labelY = layout == .separateLines ? titleValueFrame.maxY + 4.0 : (stacked ? titleFrame.maxY + 4.0 : floor((height - labelSize.height) / 2.0))
            let labelFrame = CGRect(origin: CGPoint(x: leftInset + rowWidth - labelSize.width, y: labelY), size: labelSize)

            if let iconView = self.iconView, let image = iconView.image {
                
                transition.setPosition(view: iconView, position: CGPoint(x: availableSize.width - rightInset + 6.0 - floor(image.size.width * 0.5), y: floor(height * 0.5)))
                let angle: CGFloat = component.isExpanded ? CGFloat.pi : 0.0
                transition.setTransform(view: iconView, transform: CATransform3DMakeRotation(CGFloat.pi * 0.5 - angle, 0.0, 0.0, 1.0))
            }
            
            if let titleView = self.title.view {
                if titleView.superview == nil {
                    titleView.isUserInteractionEnabled = false
                    self.addSubview(titleView)
                }
                transition.setFrame(view: titleView, frame: titleFrame)
            }
            if let titleValueView = self.titleValue.view {
                if titleValueView.superview == nil {
                    titleValueView.isUserInteractionEnabled = false
                    self.addSubview(titleValueView)
                }
                
                if titleValueView.bounds.size != titleValueFrame.size {
                    titleValueView.frame = titleValueFrame
                } else {
                    transition.setFrame(view: titleValueView, frame: titleValueFrame)
                }
            }
            if let labelView = self.label.view {
                if labelView.superview == nil {
                    labelView.isUserInteractionEnabled = false
                    self.addSubview(labelView)
                }
                transition.setFrame(view: labelView, frame: labelFrame)
            }
            
            var copyCheckLayer: CheckLayer?
            if themeUpdated {
                if !transition.animation.isImmediate {
                    let copyLayer = CheckLayer(theme: self.checkLayer.theme)
                    copyLayer.frame = self.checkLayer.frame
                    copyLayer.setSelected(self.checkLayer.selected, animated: false)
                    self.layer.addSublayer(copyLayer)
                    copyCheckLayer = copyLayer
                    transition.setAlpha(layer: copyLayer, alpha: 0.0, completion: { [weak copyLayer] _ in
                        copyLayer?.removeFromSuperlayer()
                    })
                    self.checkLayer.opacity = 0.0
                    transition.setAlpha(layer: self.checkLayer, alpha: 1.0)
                }
                
                self.checkLayer.theme = CheckNodeTheme(
                    backgroundColor: component.category.color,
                    strokeColor: component.theme.list.itemCheckColors.foregroundColor,
                    borderColor: component.theme.list.itemCheckColors.strokeColor,
                    overlayBorder: false,
                    hasInset: false,
                    hasShadow: false
                )
            }
            
            let checkDiameter: CGFloat = 22.0
            let checkFrame = CGRect(origin: CGPoint(x: titleFrame.minX - 20.0 - checkDiameter, y: floor((height - checkDiameter) / 2.0)), size: CGSize(width: checkDiameter, height: checkDiameter))
            transition.setFrame(layer: self.checkLayer, frame: checkFrame)
            
            if let copyCheckLayer {
                transition.setFrame(layer: copyCheckLayer, frame: checkFrame)
            }
            
            transition.setFrame(view: self.checkButtonArea, frame: CGRect(origin: CGPoint(x: additionalLeftInset, y: 0.0), size: CGSize(width: leftInset - additionalLeftInset, height: height)))
            
            if self.checkLayer.selected != component.category.isSelected {
                self.checkLayer.setSelected(component.category.isSelected, animated: !transition.animation.isImmediate)
            }
            
            if themeUpdated {
                self.separatorLayer.backgroundColor = component.theme.list.itemBlocksSeparatorColor.cgColor
            }
            transition.setFrame(layer: self.separatorLayer, frame: CGRect(origin: CGPoint(x: leftInset, y: height), size: CGSize(width: availableSize.width - leftInset, height: UIScreenPixel)))
            
            transition.setAlpha(layer: self.separatorLayer, alpha: (component.isExpanded || component.hasNext) ? 1.0 : 0.0)
            
            self.highlightBackgroundFrame = CGRect(origin: CGPoint(), size: CGSize(width: availableSize.width, height: height + ((component.isExpanded || component.hasNext) ? UIScreenPixel : 0.0)))
            
            var validKeys = Set<StorageUsageScreenComponent.Category>()
            if component.isExpanded {
                for i in 0 ..< component.category.subcategories.count {
                    let category = component.category.subcategories[i]
                    validKeys.insert(category.key)
                    
                    var itemTransition = transition
                    let itemView: ComponentView<Empty>
                    if let current = self.itemViews[category.key] {
                        itemView = current
                    } else {
                        itemTransition = .immediate
                        itemView = ComponentView()
                        self.itemViews[category.key] = itemView
                    }
                    
                    itemView.parentState = state
                    let itemSize = itemView.update(
                        transition: itemTransition,
                        component: AnyComponent(StorageCategoryItemComponent(
                            theme: component.theme,
                            strings: component.strings,
                            decimalSeparator: component.decimalSeparator,
                            isBusy: component.isBusy,
                            category: category,
                            isExpandedLevel: true,
                            isExpanded: false,
                            hasNext: i != component.category.subcategories.count - 1,
                            action: { [weak self] key, _ in
                                guard let self else {
                                    return
                                }
                                self.component?.action(key, .toggle)
                            }
                        )),
                        environment: {},
                        containerSize: CGSize(width: availableSize.width, height: 1000.0)
                    )
                    let itemFrame = CGRect(origin: CGPoint(x: 0.0, y: height), size: itemSize)
                    if let itemComponentView = itemView.view {
                        if itemComponentView.superview == nil {
                            self.subcategoryClippingContainer.addSubview(itemComponentView)
                            if !transition.animation.isImmediate {
                                itemComponentView.alpha = 0.0
                                transition.setAlpha(view: itemComponentView, alpha: 1.0)
                            }
                        }
                        itemTransition.setFrame(view: itemComponentView, frame: itemFrame)
                    }
                    
                    height += itemSize.height
                }
            }
            
            var removeKeys: [StorageUsageScreenComponent.Category] = []
            for (key, itemView) in self.itemViews {
                if !validKeys.contains(key) {
                    if let itemComponentView = itemView.view {
                        transition.setAlpha(view: itemComponentView, alpha: 0.0, completion: { [weak itemComponentView] _ in
                            itemComponentView?.removeFromSuperview()
                        })
                    }
                    removeKeys.append(key)
                }
            }
            for key in removeKeys {
                self.itemViews.removeValue(forKey: key)
            }
            
            transition.setFrame(view: self.subcategoryClippingContainer, frame: CGRect(origin: CGPoint(), size: CGSize(width: availableSize.width, height: height)))
            
            return CGSize(width: availableSize.width, height: height)
        }
    }
    
    func makeView() -> View {
        return View(frame: CGRect())
    }
    
    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<Empty>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, state: state, environment: environment, transition: transition)
    }
}
