import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramPresentationData
import SwitchNode
import AppBundle
import ComponentFlow

public enum ItemListSwitchItemNodeType {
    case regular
    case icon
}

public class ItemListSwitchItem: ListViewItem, ItemListItem {
    public enum TextColor {
        case primary
        case accent
    }
    
    let presentationData: ItemListPresentationData
    let systemStyle: ItemListSystemStyle
    let icon: UIImage?
    let title: String
    let text: String?
    let textColor: TextColor
    let titleBadgeComponent: AnyComponent<Empty>?
    let value: Bool
    let type: ItemListSwitchItemNodeType
    let enableInteractiveChanges: Bool
    let enabled: Bool
    let displayLocked: Bool
    let disableLeadingInset: Bool
    let maximumNumberOfLines: Int
    let noCorners: Bool
    public let sectionId: ItemListSectionId
    let style: ItemListStyle
    let updated: (Bool) -> Void
    /// Optional synchronous readback for switches whose writes can be refused.
    /// Async and ordinary native rows continue to be driven by their normal model updates.
    public var confirmedValue: (() -> Bool)?
    let activatedWhileDisabled: () -> Void
    let action: (() -> Void)?
    let inlineDisclosureExpanded: Bool
    let inlineDisclosureAction: (() -> Void)?
    let inlineDisclosureAccessibilityLabel: String?
    let detailTextItem: ItemListTextItem?
    public let tag: ItemListItemTag?
    
    public init(presentationData: ItemListPresentationData, systemStyle: ItemListSystemStyle = .legacy, icon: UIImage? = nil, title: String, text: String? = nil, textColor: TextColor = .primary, titleBadgeComponent: AnyComponent<Empty>? = nil, value: Bool, type: ItemListSwitchItemNodeType = .regular, enableInteractiveChanges: Bool = true, enabled: Bool = true, displayLocked: Bool = false, disableLeadingInset: Bool = false, maximumNumberOfLines: Int = 1, noCorners: Bool = false, sectionId: ItemListSectionId, style: ItemListStyle, updated: @escaping (Bool) -> Void, activatedWhileDisabled: @escaping () -> Void = {}, action: (() -> Void)? = nil, inlineDisclosureExpanded: Bool = false, inlineDisclosureAction: (() -> Void)? = nil, inlineDisclosureAccessibilityLabel: String? = nil, tag: ItemListItemTag? = nil, detailTextItem: ItemListTextItem? = nil) {
        self.detailTextItem = detailTextItem
        self.presentationData = presentationData
        self.systemStyle = systemStyle
        self.icon = icon
        self.title = title
        self.text = text
        self.textColor = textColor
        self.titleBadgeComponent = titleBadgeComponent
        self.value = value
        self.type = type
        self.enableInteractiveChanges = enableInteractiveChanges
        self.enabled = enabled
        self.displayLocked = displayLocked
        self.disableLeadingInset = disableLeadingInset
        self.maximumNumberOfLines = maximumNumberOfLines
        self.noCorners = noCorners
        self.sectionId = sectionId
        self.style = style
        self.updated = updated
        self.activatedWhileDisabled = activatedWhileDisabled
        self.action = action
        self.inlineDisclosureExpanded = inlineDisclosureExpanded
        self.inlineDisclosureAction = inlineDisclosureAction
        self.inlineDisclosureAccessibilityLabel = inlineDisclosureAccessibilityLabel
        self.tag = tag
    }
    
    public func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        async {
            let node = ItemListSwitchItemNode(type: self.type)
            let (layout, apply) = node.asyncLayout()(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
            
            node.contentSize = layout.contentSize
            node.insets = layout.insets
            
            Queue.mainQueue().async {
                completion(node, {
                    return (nil, { _ in apply(false) })
                })
            }
        }
    }
    
    public func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        Queue.mainQueue().async {
            if let nodeValue = node() as? ItemListSwitchItemNode {
                let makeLayout = nodeValue.asyncLayout()
                
                async {
                    let (layout, apply) = makeLayout(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
                    Queue.mainQueue().async {
                        completion(layout, { _ in
                            var animated = true
                            if case .None = animation {
                                animated = false
                            }
                            apply(animated)
                        })
                    }
                }
            }
        }
    }
    
    public var selectable: Bool {
        return self.action != nil && self.enabled
    }
    
    public func selected(listView: ListView){
        listView.clearHighlightAnimated(true)
        if self.enabled {
            // A second event from the same layout can arrive after the write
            // and before the list has installed its replacement item.
            if let confirmedValue = self.confirmedValue, confirmedValue() != self.value { return }
            self.action?()
        }
    }
}

protocol ItemListSwitchNodeImpl {
    var frameColor: UIColor { get set }
    var contentColor: UIColor { get set }
    var handleColor: UIColor { get set }
    var positiveContentColor: UIColor { get set }
    var negativeContentColor: UIColor { get set }
    
    var isOn: Bool { get }
    func setOn(_ value: Bool, animated: Bool)
}

extension SwitchNode: ItemListSwitchNodeImpl {
    var positiveContentColor: UIColor {
        get {
            return .white
        } set(value) {
            
        }
    }
    var negativeContentColor: UIColor {
        get {
            return .white
        } set(value) {
            
        }
    }
}

extension IconSwitchNode: ItemListSwitchNodeImpl {
}

public class ItemListSwitchItemNode: ListViewItemNode, ItemListItemNode {
    private let backgroundNode: ASDisplayNode
    private let highlightNode: ASDisplayNode
    private let topStripeNode: ASDisplayNode
    private let bottomStripeNode: ASDisplayNode
    private let highlightedBackgroundNode: ASDisplayNode
    private let maskNode: ASImageNode
    
    private let iconNode: ASImageNode
    private let titleNode: TextNode
    private var textNode: TextNode?
    private var detailTextNode: ItemListTextItemNode?
    private var switchNode: ASDisplayNode & ItemListSwitchNodeImpl
    private let switchGestureNode: ASDisplayNode
    // Jerkgram native inline disclosure v1 — ItemListSwitchItem
    private var inlineDisclosureButton: UIButton?
    private var disabledOverlayNode: ASDisplayNode?
    
    private var titleBadgeComponentView: ComponentView<Empty>?
    
    private var lockedIconNode: ASImageNode?
    
    private let activateArea: AccessibilityAreaNode
    
    private var item: ItemListSwitchItem?
    
    public var tag: ItemListItemTag? {
        return self.item?.tag
    }

    var switchIsOn: Bool { self.switchNode.isOn }

    // VoiceOver reads the node. Apply through it so the node and UISwitch agree.
    func applySwitchValue(_ value: Bool, animated: Bool) {
        if self.switchIsOn != value || (self.switchNode.view as? UISwitch)?.isOn != value {
            self.switchNode.setOn(value, animated: animated)
        }
    }

    public var contextSourceView: UIView {
        return self.textNode?.view ?? self.switchNode.view
    }
    
    public init(type: ItemListSwitchItemNodeType) {
        self.backgroundNode = ASDisplayNode()
        self.backgroundNode.isLayerBacked = true
        self.backgroundNode.backgroundColor = .white

        self.highlightNode = ASDisplayNode()
        self.highlightNode.isLayerBacked = true
        
        self.maskNode = ASImageNode()
        self.maskNode.isUserInteractionEnabled = false
        
        self.topStripeNode = ASDisplayNode()
        self.topStripeNode.isLayerBacked = true
        
        self.bottomStripeNode = ASDisplayNode()
        self.bottomStripeNode.isLayerBacked = true
        
        self.iconNode = ASImageNode()
        self.iconNode.isLayerBacked = true
        self.iconNode.displaysAsynchronously = false
        
        self.titleNode = TextNode()
        self.titleNode.anchorPoint = CGPoint()
        self.titleNode.isUserInteractionEnabled = false
        
        switch type {
            case .regular:
                self.switchNode = SwitchNode()
            case .icon:
                self.switchNode = IconSwitchNode()
        }
        
        self.highlightedBackgroundNode = ASDisplayNode()
        self.highlightedBackgroundNode.isLayerBacked = true
        
        self.switchGestureNode = ASDisplayNode()
        
        self.activateArea = AccessibilityAreaNode()
        
        super.init(layerBacked: false)
        
        self.addSubnode(self.titleNode)
        self.addSubnode(self.switchNode)
        self.addSubnode(self.switchGestureNode)
        self.addSubnode(self.activateArea)
        
        self.activateArea.activate = { [weak self] in
            guard let strongSelf = self, let item = strongSelf.item else {
                return false
            }
            // As the tap does (`tapGesture`): a locked or disabled switch explains why instead of toggling.
            if !item.enabled || item.displayLocked {
                item.activatedWhileDisabled()
                return true
            }
            let value = !strongSelf.switchIsOn
            if item.enableInteractiveChanges {
                strongSelf.switchNode.setOn(value, animated: true)
            }
            strongSelf.submit(value, for: item)
            return true
        }
    }
    
    override public func didLoad() {
        super.didLoad()
        
        (self.switchNode.view as? UISwitch)?.addTarget(self, action: #selector(self.switchValueChanged(_:)), for: .valueChanged)
        // The row's element (`activateArea`) carries the title, the on/off value and the toggle; the switch itself
        // would be a second, unlabelled element.
        self.switchNode.view.accessibilityElementsHidden = true
        self.switchGestureNode.view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tapGesture(_:))))
    }
    
    public func displayHighlight() {
        if self.backgroundNode.supernode != nil {
            self.insertSubnode(self.highlightNode, aboveSubnode: self.backgroundNode)
        } else {
            self.insertSubnode(self.highlightNode, at: 0)
        }
        
        Queue.mainQueue().after(1.2, {
            self.highlightNode.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.3, removeOnCompletion: false, completion: { _ in
                self.highlightNode.removeFromSupernode()
            })
        })
    }

    public func updateHasContextMenu(hasContextMenu: Bool) {
        let transition: ContainedViewLayoutTransition
        if hasContextMenu {
            transition = .immediate
        } else {
            transition = .animated(duration: 0.3, curve: .easeInOut)
        }
        if let textNode = self.textNode {
            transition.updateAlpha(node: textNode, alpha: hasContextMenu ? 0.5 : 1.0)
        } else {
            transition.updateAlpha(node: self.switchNode, alpha: hasContextMenu ? 0.5 : 1.0)
        }
    }
    
    func asyncLayout() -> (_ item: ItemListSwitchItem, _ params: ListViewItemLayoutParams, _ insets: ItemListNeighbors) -> (ListViewItemNodeLayout, (Bool) -> Void) {
        let makeTitleLayout = TextNode.asyncLayout(self.titleNode)
        let makeTextLayout = TextNode.asyncLayout(self.textNode)
        
        let currentItem = self.item
        let currentDetailTextNode = self.detailTextNode
        let nativeSwitchSize = self.switchNode.calculateSizeThatFits(.zero)
        var currentDisabledOverlayNode = self.disabledOverlayNode
        
        return { [weak self] item, params, neighbors in
            var contentSize: CGSize
            var insets: UIEdgeInsets
            let separatorHeight = UIScreenPixel
            let separatorRightInset: CGFloat = item.systemStyle == .glass ? 16.0 : 0.0
            
            let itemBackgroundColor: UIColor
            let itemSeparatorColor: UIColor
            
            let titleFont = Font.regular(item.presentationData.fontSize.itemListBaseFontSize)
            let textFont = Font.regular(item.presentationData.fontSize.itemListBaseFontSize * 14.0 / 17.0)
            
            var updatedTheme: PresentationTheme?
            if currentItem?.presentationData.theme !== item.presentationData.theme {
                updatedTheme = item.presentationData.theme
            }
            
            var updatedValue = false
            if currentItem?.value != item.value {
                updatedValue = true
            }
            
            var updateIcon = false
            if currentItem?.icon != item.icon {
                updateIcon = true
            }
            
            switch item.style {
            case .plain:
                itemBackgroundColor = item.presentationData.theme.list.plainBackgroundColor
                itemSeparatorColor = item.presentationData.theme.list.itemPlainSeparatorColor
                contentSize = CGSize(width: params.width, height: 44.0)
                insets = itemListNeighborsPlainInsets(neighbors)
            case .blocks:
                itemBackgroundColor = item.presentationData.theme.list.itemBlocksBackgroundColor
                itemSeparatorColor = item.presentationData.theme.list.itemBlocksSeparatorColor
                contentSize = CGSize(width: params.width, height: 44.0)
                insets = itemListNeighborsGroupedInsets(neighbors, params)
            }
            
            
            
            var topInset: CGFloat
            if item.text != nil || item.detailTextItem != nil {
                topInset = 9.0
            } else {
                topInset = 11.0
            }
            if case .glass = item.systemStyle {
                contentSize.height = 52.0
                topInset += 4.0
            }
            
            var leftInset = 16.0 + params.leftInset
            if let _ = item.icon {
                leftInset += 43.0
            }
            
            if item.disableLeadingInset {
                insets.top = 0.0
                insets.bottom = 0.0
            }
            
            // Reserve the actual native SwitchNode width (different on iOS26),
            // original trailing margin, and the independent disclosure target.
            let trailingControlWidth = nativeSwitchSize.width + 15.0 + 8.0 + (item.inlineDisclosureAction == nil ? 0.0 : 44.0)
            let (titleLayout, titleApply) = makeTitleLayout(TextNodeLayoutArguments(attributedString: NSAttributedString(string: item.title, font: titleFont, textColor: item.presentationData.theme.list.itemPrimaryTextColor), backgroundColor: nil, maximumNumberOfLines: item.maximumNumberOfLines, truncationType: .end, constrainedSize: CGSize(width: params.width - leftInset - params.rightInset - trailingControlWidth, height: CGFloat.greatestFiniteMagnitude), alignment: .natural, cutout: nil, insets: UIEdgeInsets()))
            
            contentSize.height = max(contentSize.height, titleLayout.size.height + topInset * 2.0)
            
            var textLayoutAndApply: (TextNodeLayout, () -> TextNode)?
            
            if let text = item.text {
                let textColor: UIColor
                switch item.textColor {
                case .primary:
                    textColor = item.presentationData.theme.list.itemSecondaryTextColor
                case .accent:
                    textColor = item.presentationData.theme.list.itemAccentColor
                }
                let (textLayout, textApply) = makeTextLayout(TextNodeLayoutArguments(attributedString: NSAttributedString(string: text, font: textFont, textColor: textColor), backgroundColor: nil, maximumNumberOfLines: 0, truncationType: .end, constrainedSize: CGSize(width: params.width - leftInset - params.rightInset - trailingControlWidth, height: CGFloat.greatestFiniteMagnitude), alignment: .natural, cutout: nil, insets: UIEdgeInsets()))
                contentSize.height += -1.0 + textLayout.size.height
                textLayoutAndApply = (textLayout, textApply)
            }
            
            // A complete original ItemListTextItem node owns the subtitle link:
            // text, measuring, gestures, highlighting and accessibility. No overlay.
            var detailTextLayout: (ItemListTextItemNode, ListViewItemNodeLayout, () -> Void)?
            var detailTextOrigin: CGFloat = 0.0
            if let detail = item.detailTextItem {
                let detailNode = currentDetailTextNode ?? ItemListTextItemNode()
                let detailParams = ListViewItemLayoutParams(width: max(0.0, params.width - trailingControlWidth), leftInset: params.leftInset + (item.icon == nil ? 0.0 : 43.0), rightInset: params.rightInset, availableHeight: params.availableHeight, isStandalone: params.isStandalone)
                let (detailLayout, detailApply) = detailNode.asyncLayout()(detail, detailParams, ItemListNeighbors(top: .sameSection(alwaysPlain: false), bottom: .sameSection(alwaysPlain: false)))
                // Replace this switch row's bottom title inset with the complete
                // original footer's own top/bottom insets and measured text.
                detailTextOrigin = topInset + 1.0 + titleLayout.size.height
                contentSize.height = max(contentSize.height, detailTextOrigin + detailLayout.contentSize.height)
                detailTextLayout = (detailNode, detailLayout, detailApply)
            }

            if !item.enabled {
                if currentDisabledOverlayNode == nil {
                    currentDisabledOverlayNode = ASDisplayNode()
                }
            } else {
                currentDisabledOverlayNode = nil
            }
            
            let layout = ListViewItemNodeLayout(contentSize: contentSize, insets: insets)
            let layoutSize = layout.size
            
            return (ListViewItemNodeLayout(contentSize: contentSize, insets: insets), { [weak self] animated in
                if let strongSelf = self {
                    let transition: ContainedViewLayoutTransition
                    if animated {
                        transition = ContainedViewLayoutTransition.animated(duration: 0.4, curve: .spring)
                    } else {
                        transition = .immediate
                    }
                    
                    strongSelf.item = item
                    
                    strongSelf.activateArea.frame = CGRect(origin: CGPoint(x: params.leftInset, y: 0.0), size: CGSize(width: params.width - params.leftInset - params.rightInset, height: layout.contentSize.height))
                    
                    if detailTextLayout != nil {
                        strongSelf.activateArea.frame.size.height = detailTextOrigin
                    }
                    if let text = item.text, !text.isEmpty {
                        strongSelf.activateArea.accessibilityLabel = "\(item.title), \(text)"
                    } else {
                        strongSelf.activateArea.accessibilityLabel = item.title
                    }
                    strongSelf.activateArea.accessibilityValue = item.value ? item.presentationData.strings.VoiceOver_Common_On : item.presentationData.strings.VoiceOver_Common_Off
                    strongSelf.activateArea.accessibilityHint = item.presentationData.strings.VoiceOver_Common_SwitchHint
                    var accessibilityTraits: UIAccessibilityTraits = .button
                    if item.enabled {
                    } else {
                        accessibilityTraits.insert(.notEnabled)
                    }
                    strongSelf.activateArea.accessibilityTraits = accessibilityTraits
                    
                    if let icon = item.icon {
                        var iconTransition = transition
                        if strongSelf.iconNode.supernode == nil {
                            iconTransition = .immediate
                            strongSelf.addSubnode(strongSelf.iconNode)
                        }
                        if updateIcon {
                            strongSelf.iconNode.image = icon
                        }
                        let iconY: CGFloat
                        if item.text == nil {
                            iconY = floor((layout.contentSize.height - icon.size.height) / 2.0)
                        } else {
                            iconY = max(0.0, floor(topInset + titleLayout.size.height + 1.0 - icon.size.height * 0.5))
                        }
                        iconTransition.updateFrame(node: strongSelf.iconNode, frame: CGRect(origin: CGPoint(x: params.leftInset + floor((leftInset - params.leftInset - icon.size.width) / 2.0), y: iconY), size: icon.size))
                    } else if strongSelf.iconNode.supernode != nil {
                        strongSelf.iconNode.image = nil
                        strongSelf.iconNode.removeFromSupernode()
                    }
                    
                    if let currentDisabledOverlayNode = currentDisabledOverlayNode {
                        if currentDisabledOverlayNode != strongSelf.disabledOverlayNode {
                            strongSelf.disabledOverlayNode = currentDisabledOverlayNode
                            strongSelf.insertSubnode(currentDisabledOverlayNode, belowSubnode: strongSelf.switchGestureNode)
                            currentDisabledOverlayNode.alpha = 0.0
                            transition.updateAlpha(node: currentDisabledOverlayNode, alpha: 1.0)
                            currentDisabledOverlayNode.frame = CGRect(origin: CGPoint(), size: CGSize(width: layout.contentSize.width, height: layout.contentSize.height - separatorHeight))
                        } else {
                            transition.updateFrame(node: currentDisabledOverlayNode, frame: CGRect(origin: CGPoint(), size: CGSize(width: layout.contentSize.width, height: layout.contentSize.height - separatorHeight)))
                        }
                        currentDisabledOverlayNode.backgroundColor = itemBackgroundColor.withMultipliedAlpha(0.6)
                    } else if let disabledOverlayNode = strongSelf.disabledOverlayNode {
                        transition.updateAlpha(node: disabledOverlayNode, alpha: 0.0, completion: { [weak disabledOverlayNode] _ in
                            disabledOverlayNode?.removeFromSupernode()
                        })
                        strongSelf.disabledOverlayNode = nil
                    }
                    
                    if let _ = updatedTheme {
                        strongSelf.topStripeNode.backgroundColor = itemSeparatorColor
                        strongSelf.bottomStripeNode.backgroundColor = itemSeparatorColor
                        strongSelf.backgroundNode.backgroundColor = itemBackgroundColor
                        strongSelf.switchNode.frameColor = item.presentationData.theme.list.itemSwitchColors.frameColor
                        strongSelf.switchNode.contentColor = item.presentationData.theme.list.itemSwitchColors.contentColor
                        strongSelf.switchNode.handleColor = item.presentationData.theme.list.itemSwitchColors.handleColor
                        strongSelf.switchNode.positiveContentColor = item.presentationData.theme.list.itemSwitchColors.positiveColor
                        strongSelf.switchNode.negativeContentColor = item.presentationData.theme.list.itemSwitchColors.negativeColor
                        strongSelf.highlightedBackgroundNode.backgroundColor = item.presentationData.theme.list.itemHighlightedBackgroundColor
                        strongSelf.highlightNode.backgroundColor = item.presentationData.theme.list.itemSearchHighlightColor
                    }
                    
                    let _ = titleApply()
                    
                    switch item.style {
                        case .plain:
                            if strongSelf.backgroundNode.supernode != nil {
                                strongSelf.backgroundNode.removeFromSupernode()
                            }
                            if strongSelf.topStripeNode.supernode != nil {
                                strongSelf.topStripeNode.removeFromSupernode()
                            }
                            if strongSelf.bottomStripeNode.supernode == nil {
                                strongSelf.insertSubnode(strongSelf.bottomStripeNode, at: 0)
                            }
                            if strongSelf.maskNode.supernode != nil {
                                strongSelf.maskNode.removeFromSupernode()
                            }
                            transition.updateFrame(node: strongSelf.bottomStripeNode, frame: CGRect(origin: CGPoint(x: leftInset, y: contentSize.height - separatorHeight), size: CGSize(width: params.width - leftInset, height: separatorHeight)))
                        case .blocks:
                            if strongSelf.backgroundNode.supernode == nil {
                                strongSelf.insertSubnode(strongSelf.backgroundNode, at: 0)
                            }
                            if strongSelf.topStripeNode.supernode == nil {
                                strongSelf.insertSubnode(strongSelf.topStripeNode, at: 1)
                            }
                            if strongSelf.bottomStripeNode.supernode == nil {
                                strongSelf.insertSubnode(strongSelf.bottomStripeNode, at: 2)
                            }
                            if strongSelf.maskNode.supernode == nil {
                                strongSelf.insertSubnode(strongSelf.maskNode, aboveSubnode: strongSelf.switchGestureNode)
                            }
                            
                            let hasCorners = itemListHasRoundedBlockLayout(params) && !item.noCorners
                            var hasTopCorners = false
                            var hasBottomCorners = false
                            switch neighbors.top {
                                case .sameSection(false):
                                    strongSelf.topStripeNode.isHidden = true
                                default:
                                    hasTopCorners = true
                                    strongSelf.topStripeNode.isHidden = hasCorners
                            }
                            let bottomStripeInset: CGFloat
                            switch neighbors.bottom {
                                case .sameSection(false):
                                    bottomStripeInset = leftInset
                                    strongSelf.bottomStripeNode.isHidden = false
                                default:
                                    bottomStripeInset = 0.0
                                    hasBottomCorners = true
                                    strongSelf.bottomStripeNode.isHidden = hasCorners
                            }
                            
                            strongSelf.maskNode.image = hasCorners ? PresentationResourcesItemList.cornersImage(item.presentationData.theme, top: hasTopCorners, bottom: hasBottomCorners, glass: item.systemStyle == .glass) : nil
                            
                            transition.updateFrame(node: strongSelf.backgroundNode, frame: CGRect(origin: CGPoint(x: 0.0, y: -min(insets.top, separatorHeight)), size: CGSize(width: params.width, height: contentSize.height + min(insets.top, separatorHeight) + min(insets.bottom, separatorHeight))))
                            transition.updateFrame(node: strongSelf.highlightNode, frame: CGRect(origin: CGPoint(x: 0.0, y: -min(insets.top, separatorHeight)), size: CGSize(width: params.width, height: contentSize.height + min(insets.top, separatorHeight) + min(insets.bottom, separatorHeight))))
                            // Per side: the margins differ beside iPhone Duo's strip; equal margins give the symmetric frame.
                            let backgroundFrame = strongSelf.backgroundNode.frame
                            transition.updateFrame(node: strongSelf.maskNode, frame: CGRect(x: backgroundFrame.minX + params.leftInset, y: backgroundFrame.minY, width: backgroundFrame.width - params.leftInset - params.rightInset, height: backgroundFrame.height))
                            transition.updateFrame(node: strongSelf.topStripeNode, frame: CGRect(origin: CGPoint(x: 0.0, y: -min(insets.top, separatorHeight)), size: CGSize(width: layoutSize.width, height: separatorHeight)))
                            transition.updateFrame(node: strongSelf.bottomStripeNode, frame: CGRect(origin: CGPoint(x: bottomStripeInset, y: contentSize.height - separatorHeight), size: CGSize(width: layoutSize.width - params.rightInset - bottomStripeInset - separatorRightInset, height: separatorHeight)))
                    }
                    
                    var titleOriginY = floorToScreenPixels((contentSize.height - titleLayout.size.height) / 2.0) + 1.0
                    if textLayoutAndApply != nil || detailTextLayout != nil {
                        titleOriginY = topInset + 1.0
                    }
                    let titleFrame = CGRect(origin: CGPoint(x: leftInset, y: titleOriginY), size: titleLayout.size)
                    transition.updatePosition(node: strongSelf.titleNode, position: titleFrame.origin)
                    strongSelf.titleNode.bounds = CGRect(origin: CGPoint(), size: titleFrame.size)
                    
                    if let (textLayout, textApply) = textLayoutAndApply {
                        let textNode = textApply()
                        if strongSelf.textNode !== textNode {
                            strongSelf.textNode?.removeFromSupernode()
                            strongSelf.textNode = textNode
                            textNode.isUserInteractionEnabled = false
                            strongSelf.addSubnode(textNode)
                            
                            if transition.isAnimated {
                                textNode.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.2)
                            }
                        }
                        textNode.frame = CGRect(origin: CGPoint(x: leftInset, y: strongSelf.titleNode.frame.maxY + 2.0), size: textLayout.size)
                    } else if let textNode = strongSelf.textNode {
                        strongSelf.textNode = nil
                        if transition.isAnimated {
                            textNode.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.2, removeOnCompletion: false, completion: { [weak textNode] _ in
                                textNode?.removeFromSupernode()
                            })
                        } else {
                            textNode.removeFromSupernode()
                        }
                    }
                    
                    if let (detailNode, detailLayout, detailApply) = detailTextLayout {
                        if strongSelf.detailTextNode !== detailNode {
                            strongSelf.detailTextNode?.removeFromSupernode()
                            strongSelf.detailTextNode = detailNode
                            strongSelf.addSubnode(detailNode)
                        }
                        detailNode.contentSize = detailLayout.contentSize
                        detailNode.insets = .zero
                        detailNode.frame = CGRect(x: 0.0, y: detailTextOrigin, width: detailLayout.contentSize.width, height: detailLayout.contentSize.height)
                        detailNode.isUserInteractionEnabled = item.enabled && !item.displayLocked
                        detailApply()
                    } else if let detailNode = strongSelf.detailTextNode {
                        detailNode.removeFromSupernode()
                        strongSelf.detailTextNode = nil
                    }

                    if let switchView = strongSelf.switchNode.view as? UISwitch {
                        if strongSelf.switchNode.bounds.size.width.isZero {
                            switchView.sizeToFit()
                        }
                        let switchSize = switchView.bounds.size
                        
                        transition.updateFrame(node: strongSelf.switchNode, frame: CGRect(origin: CGPoint(x: params.width - params.rightInset - switchSize.width - (15.0 + (item.inlineDisclosureAction == nil ? 0.0 : 44.0)), y: floor((contentSize.height - switchSize.height) / 2.0)), size: switchSize))
                        strongSelf.switchGestureNode.frame = strongSelf.switchNode.frame
                        strongSelf.applySwitchValue(item.value, animated: animated)
                        switchView.isUserInteractionEnabled = item.enableInteractiveChanges
                    }
                    strongSelf.switchGestureNode.isHidden = item.enableInteractiveChanges && item.enabled
                    if item.inlineDisclosureAction != nil && strongSelf.inlineDisclosureButton == nil {
                        let button = UIButton(type: .system)
                        button.addTarget(strongSelf, action: #selector(ItemListSwitchItemNode.jerkgramInlineDisclosurePressed), for: .touchUpInside)
                        button.isAccessibilityElement = true
                        strongSelf.view.addSubview(button)
                        strongSelf.inlineDisclosureButton = button
                    }
                    if let button = strongSelf.inlineDisclosureButton {
                        button.isHidden = item.inlineDisclosureAction == nil
                        if item.inlineDisclosureAction != nil {
                            button.frame = CGRect(
                                x: params.width - params.rightInset - 44.0,
                                y: floor((contentSize.height - 44.0) / 2.0),
                                width: 44.0, height: 44.0
                            )
                            button.setImage(PresentationResourcesItemList.disclosureArrowImage(item.presentationData.theme), for: .normal)
                            button.tintColor = item.presentationData.theme.list.itemSecondaryTextColor
                            button.accessibilityLabel = item.inlineDisclosureAccessibilityLabel
                            // Telegram's native right arrow: down when closed, up when open.
                            let rotation = CGAffineTransform(rotationAngle: item.inlineDisclosureExpanded ? -CGFloat.pi / 2.0 : CGFloat.pi / 2.0)
                            if animated && currentItem?.inlineDisclosureExpanded != item.inlineDisclosureExpanded {
                                UIView.animate(withDuration: 0.28, delay: 0.0, options: [.curveEaseInOut]) {
                                    button.transform = rotation
                                }
                            } else {
                                button.transform = rotation
                            }
                        }
                    }
                    
                    if item.displayLocked {
                        var lockedIconTransition = transition
                        var updateLockedIconImage = false
                        if let _ = updatedTheme {
                            updateLockedIconImage = true
                        }
                        if updatedValue {
                            updateLockedIconImage = true
                        }
                        
                        let lockedIconNode: ASImageNode
                        if let current = strongSelf.lockedIconNode {
                            lockedIconNode = current
                        } else {
                            lockedIconTransition = .immediate
                            updateLockedIconImage = true
                            lockedIconNode = ASImageNode()
                            strongSelf.lockedIconNode = lockedIconNode
                            strongSelf.insertSubnode(lockedIconNode, aboveSubnode: strongSelf.switchNode)
                        }
                        
                        if updateLockedIconImage, let image = generateTintedImage(image: UIImage(bundleImageName: "Chat/Input/Accessory Panels/TextLockIcon"), color: item.value ? item.presentationData.theme.list.itemSwitchColors.positiveColor : item.presentationData.theme.list.itemSecondaryTextColor) {
                            lockedIconNode.image = image
                        }
                        
                        let switchFrame = strongSelf.switchNode.frame
                        
                        if let icon = lockedIconNode.image {
                            let iconOrigin: CGPoint
                            switch item.systemStyle {
                            case .glass:
                                let offset: CGPoint
                                if #available(iOS 26.0, *) {
                                    offset = .zero
                                } else {
                                    offset = CGPoint(x: 5.0, y: 1.0)
                                }
                                
                                iconOrigin = CGPoint(x: item.value ? switchFrame.maxX - icon.size.width - 16.0 + UIScreenPixel + offset.x : switchFrame.minX + 16.0 - UIScreenPixel - offset.x, y: switchFrame.minY + 8.0 + offset.y)
                            case .legacy:
                                iconOrigin = CGPoint(x: item.value ? switchFrame.maxX - icon.size.width - 11.0 : switchFrame.minX + 11.0, y: switchFrame.minY + 9.0)
                            }
                            lockedIconTransition.updateFrame(node: lockedIconNode, frame: CGRect(origin: iconOrigin, size: icon.size))
                        }
                    } else if let lockedIconNode = strongSelf.lockedIconNode {
                        strongSelf.lockedIconNode = nil
                        lockedIconNode.removeFromSupernode()
                    }
                    
                    if let component = item.titleBadgeComponent {
                        let componentView: ComponentView<Empty>
                        if let current = strongSelf.titleBadgeComponentView {
                            componentView = current
                        } else {
                            componentView = ComponentView<Empty>()
                            strongSelf.titleBadgeComponentView = componentView
                        }
                        
                        let badgeSize = componentView.update(
                            transition: .immediate,
                            component: component,
                            environment: {},
                            containerSize: contentSize
                        )
                        if let view = componentView.view {
                            var titleBadgeTransition = transition
                            if view.superview == nil {
                                titleBadgeTransition = .immediate
                                strongSelf.view.addSubview(view)
                            }
                            titleBadgeTransition.updateFrame(view: view, frame: CGRect(origin: CGPoint(x: strongSelf.titleNode.frame.maxX + 7.0, y: floor((contentSize.height - badgeSize.height) / 2.0)), size: badgeSize))
                        }
                    } else if let componentView = strongSelf.titleBadgeComponentView {
                        strongSelf.titleBadgeComponentView = nil
                        componentView.view?.removeFromSuperview()
                    }
                    
                    transition.updateFrame(node: strongSelf.highlightedBackgroundNode, frame: CGRect(origin: CGPoint(x: 0.0, y: -UIScreenPixel), size: CGSize(width: params.width, height: layoutSize.height + UIScreenPixel + UIScreenPixel)))
                }
            })
        }
    }
    
    override public func accessibilityActivate() -> Bool {
        return self.activateArea.accessibilityActivate()
    }
    
    override public func setHighlighted(_ highlighted: Bool, at point: CGPoint, animated: Bool) {
        var highlighted = highlighted
        if let detail = self.detailTextNode, detail.frame.contains(point) { highlighted = false }
        super.setHighlighted(highlighted, at: point, animated: animated)
        
        if highlighted {
            self.highlightedBackgroundNode.alpha = 1.0
            if self.highlightedBackgroundNode.supernode == nil {
                var anchorNode: ASDisplayNode?
                if self.bottomStripeNode.supernode != nil {
                    anchorNode = self.bottomStripeNode
                } else if self.topStripeNode.supernode != nil {
                    anchorNode = self.topStripeNode
                } else if self.backgroundNode.supernode != nil {
                    anchorNode = self.backgroundNode
                }
                if let anchorNode = anchorNode {
                    self.insertSubnode(self.highlightedBackgroundNode, aboveSubnode: anchorNode)
                } else {
                    self.addSubnode(self.highlightedBackgroundNode)
                }
            }
        } else {
            if self.highlightedBackgroundNode.supernode != nil {
                if animated {
                    self.highlightedBackgroundNode.layer.animateAlpha(from: self.highlightedBackgroundNode.alpha, to: 0.0, duration: 0.4, completion: { [weak self] completed in
                        if let strongSelf = self {
                            if completed {
                                strongSelf.highlightedBackgroundNode.removeFromSupernode()
                            }
                        }
                    })
                    self.highlightedBackgroundNode.alpha = 0.0
                } else {
                    self.highlightedBackgroundNode.removeFromSupernode()
                }
            }
        }
    }
    
    override public func visibleForSelection(at point: CGPoint) -> Bool {
        if let detail = self.detailTextNode, detail.frame.contains(point) { return false }
        return super.visibleForSelection(at: point)
    }

    override public func animateInsertion(_ currentTimestamp: Double, duration: Double, options: ListViewItemAnimationOptions) {
        self.layer.allowsGroupOpacity = true
        self.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.4, completion: { [weak self] _ in
            self?.layer.allowsGroupOpacity = false
        })
    }
    
    override public func animateRemoved(_ currentTimestamp: Double, duration: Double) {
        self.layer.allowsGroupOpacity = true
        self.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.15, removeOnCompletion: false)
    }
    
    @objc private func jerkgramInlineDisclosurePressed() {
        self.item?.inlineDisclosureAction?()
    }

    private func submit(_ value: Bool, for item: ItemListSwitchItem) {
        guard let confirmedValue = item.confirmedValue else {
            item.updated(value)
            return
        }
        self.submitConfirmed(value, read: confirmedValue, update: item.updated, isCurrent: { self.item === item })
    }

    func submitConfirmed(_ desired: Bool, read: () -> Bool, update: (Bool) -> Void, isCurrent: () -> Bool) {
        // A row activation, gesture and a control event can describe the same
        // change. Only submit it once and never roll back a replacement item.
        if read() != desired {
            update(desired)
        }
        guard isCurrent() else { return }
        self.applySwitchValue(read(), animated: true)
    }

    @objc private func switchValueChanged(_ switchView: UISwitch) {
        if let item = self.item {
            self.submit(switchView.isOn, for: item)
        }
    }
    
    @objc private func tapGesture(_ recognizer: UITapGestureRecognizer) {
        if let item = self.item, let switchView = self.switchNode.view as? UISwitch, case .ended = recognizer.state {
            if item.enabled && !item.displayLocked {
                let value = switchView.isOn
                self.submit(!value, for: item)
            } else {
                item.activatedWhileDisabled()
            }
        }
    }
}
