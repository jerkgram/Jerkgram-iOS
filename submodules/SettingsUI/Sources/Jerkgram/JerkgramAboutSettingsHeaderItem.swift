import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils

class JerkgramAboutSettingsHeaderItem: ListViewItem, ItemListItem {
    let strings: PresentationStrings
    let theme: PresentationTheme
    var isAlwaysPlain: Bool { true }
    let sectionId: ItemListSectionId
    
    init(theme: PresentationTheme, strings: PresentationStrings, sectionId: ItemListSectionId) {
        self.strings = strings
        self.theme = theme
        self.sectionId = sectionId
    }
    
    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        async {
            let node = JerkgramAboutSettingsHeaderItemNode()
            let (layout, apply) = node.asyncLayout()(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
            
            node.contentSize = layout.contentSize
            node.insets = layout.insets
            
            Queue.mainQueue().async {
                completion(node, {
                    return (nil, { _ in apply() })
                })
            }
        }
    }
    
    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        Queue.mainQueue().async {
            guard let nodeValue = node() as? JerkgramAboutSettingsHeaderItemNode else {
                assertionFailure()
                return
            }
            
            let makeLayout = nodeValue.asyncLayout()
            
            async {
                let (layout, apply) = makeLayout(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
                Queue.mainQueue().async {
                    completion(layout, { _ in
                        apply()
                    })
                }
            }
        }
    }
}

// Native RecentSessionsHeaderItem / GlobalAutoremoveHeaderItem list lifecycle.
// This row belongs to ListView; it cannot draw over the navigation title.
private final class JerkgramAboutSettingsHeaderItemNode: ListViewItemNode {
    private let iconNode = ASImageNode()
    private let titleNode = TextNode()
    private let detailsNode = TextNode()

    init() {
        super.init(layerBacked: false)
        self.isUserInteractionEnabled = false
        self.iconNode.contentMode = .scaleAspectFit
        self.iconNode.isAccessibilityElement = false
        self.titleNode.isAccessibilityElement = true
        self.titleNode.accessibilityTraits = .header
        self.detailsNode.isAccessibilityElement = true
        self.addSubnode(self.iconNode)
        self.addSubnode(self.titleNode)
        self.addSubnode(self.detailsNode)
    }

    func asyncLayout() -> (JerkgramAboutSettingsHeaderItem, ListViewItemLayoutParams, ItemListNeighbors) -> (ListViewItemNodeLayout, () -> Void) {
        let makeTitle = TextNode.asyncLayout(self.titleNode)
        let makeDetails = TextNode.asyncLayout(self.detailsNode)
        return { [weak self] item, params, neighbors in
            let labels = item.strings.jerkgram
            let details = "\(labels.jerkgramVersion): \(JerkgramReleaseIdentity.displayVersion)\n\(labels.build): \(JerkgramReleaseIdentity.build)\n\(labels.telegramBase): \(JerkgramReleaseIdentity.telegramBase)"
            let width = max(1.0, params.width - params.leftInset - params.rightInset - 64.0)
            let (title, applyTitle) = makeTitle(TextNodeLayoutArguments(attributedString: NSAttributedString(string: "Jerkgram", font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: Font.semibold(20.0)), textColor: item.theme.list.itemPrimaryTextColor), backgroundColor: nil, maximumNumberOfLines: 0, truncationType: .end, constrainedSize: CGSize(width: width, height: .greatestFiniteMagnitude), alignment: .center, cutout: nil, insets: .zero))
            let (text, applyText) = makeDetails(TextNodeLayoutArguments(attributedString: NSAttributedString(string: details, font: UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: Font.regular(15.0)), textColor: item.theme.list.freeTextColor), backgroundColor: nil, maximumNumberOfLines: 0, truncationType: .end, constrainedSize: CGSize(width: width, height: .greatestFiniteMagnitude), alignment: .center, cutout: nil, insets: .zero))
            // RecentSessions uses a 128pt illustration with text beginning at 132pt.
            let titleY: CGFloat = 132.0
            let textY = titleY + title.size.height + 8.0
            let layout = ListViewItemNodeLayout(contentSize: CGSize(width: params.width, height: textY + text.size.height + 16.0), insets: itemListNeighborsGroupedInsets(neighbors, params))
            return (layout, {
                guard let self else { return }
                let center = params.leftInset + (params.width - params.leftInset - params.rightInset) / 2.0
                self.iconNode.image = generateTintedImage(image: UIImage(bundleImageName: "Jerkgram/Settings/AboutPlane"), color: item.theme.list.itemAccentColor)
                self.iconNode.frame = CGRect(x: floor(center - 64.0), y: -10.0, width: 128.0, height: 128.0)
                let _ = applyTitle()
                let _ = applyText()
                self.titleNode.frame = CGRect(x: floor(center - title.size.width / 2.0), y: titleY, width: title.size.width, height: title.size.height)
                self.detailsNode.frame = CGRect(x: floor(center - text.size.width / 2.0), y: textY, width: text.size.width, height: text.size.height)
                self.titleNode.accessibilityLabel = "Jerkgram"
                self.detailsNode.accessibilityLabel = details
            })
        }
    }

    override func animateInsertion(_ currentTimestamp: Double, duration: Double, options: ListViewItemAnimationOptions) {
        self.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.4)
    }

    override func animateRemoved(_ currentTimestamp: Double, duration: Double) {
        self.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.15, removeOnCompletion: false)
    }
}
