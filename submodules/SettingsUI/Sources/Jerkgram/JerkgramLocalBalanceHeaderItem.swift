import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import ItemListUI
import ComponentFlow
import TelegramPresentationData
import StarsTransactionsScreen

final class JerkgramLocalBalanceHeaderItem: ListViewItem, ItemListItem {
    let presentationData: PresentationData
    let currency: JerkgramLocalBalancePresentation.Currency
    let amount: String
    let status: String
    let sectionId: ItemListSectionId = 0
    let isAlwaysPlain = true
    init(presentationData: PresentationData, currency: JerkgramLocalBalancePresentation.Currency, amount: String, status: String) {
        self.presentationData = presentationData; self.currency = currency; self.amount = amount; self.status = status
    }
    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        Queue.mainQueue().async {
            let node = LocalBalanceHeaderNode()
            let layout = node.update(item: self, params: params)
            node.contentSize = layout.contentSize; node.insets = layout.insets
            completion(node, { (nil, { _ in }) })
        }
    }
    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        Queue.mainQueue().async {
            guard let node = node() as? LocalBalanceHeaderNode else { return }
            let layout = node.update(item: self, params: params)
            completion(layout, { _ in })
        }
    }
}
private final class LocalBalanceHeaderNode: ListViewItemNode {
    private let balance = ComponentView<Empty>()
    init() { super.init(layerBacked: false) }
    func update(item: JerkgramLocalBalanceHeaderItem, params: ListViewItemLayoutParams) -> ListViewItemNodeLayout {
        let data = item.presentationData
        let size = self.balance.update(transition: .immediate,
            component: jerkgramNativeLocalBalanceComponent(theme: data.theme, strings: data.strings,
                dateTimeFormat: data.dateTimeFormat, formattedAmount: item.amount, title: item.status, isGram: item.currency == .gram),
            environment: {}, containerSize: CGSize(width: params.width - params.leftInset - params.rightInset, height: .greatestFiniteMagnitude))
        if let view = self.balance.view {
            if view.superview == nil { self.view.addSubview(view) }
            view.frame = CGRect(origin: CGPoint(x: params.leftInset, y: 0), size: size)
        }
        return ListViewItemNodeLayout(contentSize: CGSize(width: params.width, height: size.height), insets: .zero)
    }
}
