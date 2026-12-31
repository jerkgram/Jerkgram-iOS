import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import ItemListUI
import TelegramPresentationData
import StorageUsageScreen

/// Native storage overview is a list item, not an oversized 56pt ItemList header.
/// Its interactive selectors live inside ListView's scroll/gesture hierarchy.
final class JerkgramStorageSettingsHeaderItem: ListViewItem, ItemListItem {
    let theme: PresentationTheme
    let strings: PresentationStrings
    let decimalSeparator: String
    let measurement: JerkgramLocalStorageMeasurement
    let isCleaning: Bool
    let cleanup: (Set<String>) -> Void
    let sectionId: ItemListSectionId = 0
    let isAlwaysPlain = true

    init(theme: PresentationTheme, strings: PresentationStrings, decimalSeparator: String, measurement: JerkgramLocalStorageMeasurement, isCleaning: Bool, cleanup: @escaping (Set<String>) -> Void) {
        self.theme = theme
        self.strings = strings
        self.decimalSeparator = decimalSeparator
        self.measurement = measurement
        self.isCleaning = isCleaning
        self.cleanup = cleanup
    }

    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        // UIKit/ComponentFlow are main-thread confined. File enumeration has
        // already completed on the storage worker before this item is created.
        Queue.mainQueue().async {
            let node = JerkgramStorageSettingsHeaderNode()
            let layout = node.update(item: self, params: params)
            node.contentSize = layout.contentSize
            node.insets = layout.insets
            completion(node, { (nil, { _ in }) })
        }
    }

    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        Queue.mainQueue().async {
            guard let node = node() as? JerkgramStorageSettingsHeaderNode else { return }
            let layout = node.update(item: self, params: params)
            completion(layout, { _ in })
        }
    }
}

private final class JerkgramStorageSettingsHeaderNode: ListViewItemNode {
    private let overview = JerkgramStorageOverviewView(frame: .zero)

    init() {
        super.init(layerBacked: false)
        self.view.addSubview(self.overview)
    }

    override var visibility: ListViewItemNodeVisibility {
        didSet {
            switch self.visibility {
            case .none: self.overview.setChartAnimationVisible(false)
            case let .visible(_, rect):
                self.overview.setChartAnimationVisible(rect.intersects(CGRect(x: 0.0, y: 19.0, width: self.bounds.width, height: 200.0)))
            }
        }
    }

    func update(item: JerkgramStorageSettingsHeaderItem, params: ListViewItemLayoutParams) -> ListViewItemNodeLayout {
        let ru = item.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        let measurement = item.measurement
        // Original StorageUsageScreen palette, not theme text colors that
        // collapse the categories into blue/gray segments in either theme.
        let categories = [
            JerkgramStorageChartCategory(id: "media", title: ru ? "Восстановленные медиа" : "Recovered Media", bytes: measurement.recoveredMediaBytes, standaloneBytes: measurement.standaloneMediaBytes, color: UIColor(rgb: 0x5AC8FA)),
            JerkgramStorageChartCategory(id: "messages", title: ru ? "История сообщений" : "Message History", bytes: measurement.messageHistoryBytes, standaloneBytes: measurement.standaloneMessageBytes, color: UIColor(rgb: 0x34C759)),
            JerkgramStorageChartCategory(id: "profiles", title: ru ? "История профилей" : "Profile History", bytes: measurement.profileHistoryBytes, color: UIColor(rgb: 0xAF52DE)),
            JerkgramStorageChartCategory(id: "other", title: ru ? "Другие данные" : "Other Data", bytes: measurement.otherBytes, color: UIColor(rgb: 0xFF9500))
        ]
        let size = self.overview.update(theme: item.theme, strings: item.strings, categories: categories, width: params.width, safeInsets: UIEdgeInsets(top: 0.0, left: params.leftInset, bottom: 0.0, right: params.rightInset), isCleaning: item.isCleaning, decimalSeparator: item.decimalSeparator, cleanup: item.cleanup)
        self.overview.frame = CGRect(origin: .zero, size: size)
        return ListViewItemNodeLayout(contentSize: size, insets: .zero)
    }
}
