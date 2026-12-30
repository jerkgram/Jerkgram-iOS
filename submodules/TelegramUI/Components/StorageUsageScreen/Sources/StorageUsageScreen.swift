import Foundation
import UIKit
import Display
import AsyncDisplayKit
import ComponentFlow
import SwiftSignalKit
import ViewControllerComponent
import ComponentDisplayAdapters
import TelegramPresentationData
import PresentationDataUtils
import AccountContext
import TelegramCore
import MultilineTextComponent
import BalancedTextComponent
import EmojiStatusComponent
import Markdown
import ContextUI
import AnimatedAvatarSetNode
import AvatarNode
import RadialStatusNode
import UndoUI
import AnimatedStickerNode
import TelegramAnimatedStickerNode
import TelegramStringFormatting
import GalleryData
import AnimatedTextComponent
import BottomButtonPanelComponent
import GlassBackgroundComponent
import EdgeEffect
import MessageWidgetStorage
import ChatMediaSend

#if DEBUG
import os.signpost

private class SignpostContext {
    enum EventType {
        case begin
        case end
    }
    
    class OpaqueData {
    }
    
    static var shared: SignpostContext? = {
        if #available(iOS 15.0, *) {
            return SignpostContextImpl()
        } else {
            return nil
        }
    }()
    
    func begin(name: StaticString) -> OpaqueData {
        preconditionFailure()
    }
    
    func end(name: StaticString, data: OpaqueData) {
    }
}

@available(iOS 15.0, *)
private final class SignpostContextImpl: SignpostContext {
    final class OpaqueDataImpl: OpaqueData {
        let state: OSSignpostIntervalState
        let timestamp: Double
        
        init(state: OSSignpostIntervalState, timestamp: Double) {
            self.state = state
            self.timestamp = timestamp
        }
    }
    
    private let signpost = OSSignposter(subsystem: "org.telegram.Telegram-iOS", category: "StorageUsageScreen")
    private let id: OSSignpostID
    
    override init() {
        self.id = self.signpost.makeSignpostID()
        
        super.init()
    }
    
    override func begin(name: StaticString) -> OpaqueData {
        let result = self.signpost.beginInterval(name, id: self.id)
        return OpaqueDataImpl(state: result, timestamp: CACurrentMediaTime())
    }
    
    override func end(name: StaticString, data: OpaqueData) {
        if let data = data as? OpaqueDataImpl {
            self.signpost.endInterval(name, data.state)
            print("Signpost \(name): \((CACurrentMediaTime() - data.timestamp) * 1000.0) ms")
        }
    }
}

#endif

public enum StorageUsageEntryTag {
    case edit
    case autoRemove
    case clearCache
    case maxCache
}

private extension StorageUsageScreenComponent.Category {
    init(_ category: StorageUsageStats.CategoryKey) {
        switch category {
        case .photos:
            self = .photos
        case .videos:
            self = .videos
        case .files:
            self = .files
        case .music:
            self = .music
        case .stickers:
            self = .stickers
        case .avatars:
            self = .avatars
        case .misc:
            self = .misc
        case .stories:
            self = .stories
        }
    }
}

final class StorageUsageScreenComponent: Component {
    typealias EnvironmentType = ViewControllerComponentContainer.Environment
    
    let context: AccountContext
    let makeStorageUsageExceptionsScreen: (CacheStorageSettings.PeerStorageCategory) -> ViewController?
    let peer: EnginePeer?
    let ready: Promise<Bool>
    
    init(
        context: AccountContext,
        makeStorageUsageExceptionsScreen: @escaping (CacheStorageSettings.PeerStorageCategory) -> ViewController?,
        peer: EnginePeer?,
        ready: Promise<Bool>
    ) {
        self.context = context
        self.makeStorageUsageExceptionsScreen = makeStorageUsageExceptionsScreen
        self.peer = peer
        self.ready = ready
    }
    
    static func ==(lhs: StorageUsageScreenComponent, rhs: StorageUsageScreenComponent) -> Bool {
        if lhs.context !== rhs.context {
            return false
        }
        if lhs.peer != rhs.peer {
            return false
        }
        return true
    }
    
    private final class ScrollViewImpl: UIScrollView {
        override func touchesShouldCancel(in view: UIView) -> Bool {
            return true
        }
        
        override var contentOffset: CGPoint {
            set(value) {
                var value = value
                if value.y > self.contentSize.height - self.bounds.height {
                    value.y = max(0.0, self.contentSize.height - self.bounds.height)
                    self.bounces = false
                } else {
                    self.bounces = true
                }
                super.contentOffset = value
            } get {
                return super.contentOffset
            }
        }
    }
    
    private final class AnimationHint {
        enum Value {
            case firstStatsUpdate
            case clearedItems
        }
        let value: Value
        
        init(value: Value) {
            self.value = value
        }
    }
    
    final class SelectionState: Equatable {
        let selectedPeers: Set<EnginePeer.Id>
        let selectedMessages: StorageMessageSelection<EngineMessage.Id>

        var isEmpty: Bool { self.selectedPeers.isEmpty && self.selectedMessages.isEmpty }

        init(selectedPeers: Set<EnginePeer.Id>, selectedMessages: StorageMessageSelection<EngineMessage.Id>) {
            self.selectedPeers = selectedPeers
            self.selectedMessages = selectedMessages
        }

        static func == (lhs: SelectionState, rhs: SelectionState) -> Bool {
            return lhs === rhs || (lhs.selectedPeers == rhs.selectedPeers && lhs.selectedMessages == rhs.selectedMessages)
        }
    }

    enum Category: Hashable {
        case photos
        case videos
        case files
        case music
        case other
        case stickers
        case avatars
        case misc
        case stories
        
        var color: UIColor {
            switch self {
            case .photos:
                return UIColor(rgb: 0x5AC8FA)
            case .videos:
                return UIColor(rgb: 0x3478F6)
            case .files:
                return UIColor(rgb: 0x34C759)
            case .music:
                return UIColor(rgb: 0xFF2D55)
            case .other:
                return UIColor(rgb: 0xC4C4C6)
            case .stickers:
                return UIColor(rgb: 0x5856D6)
            case .avatars:
                return UIColor(rgb: 0xAF52DE)
            case .misc:
                return UIColor(rgb: 0xFF9500)
            case .stories:
                return UIColor(rgb: 0xFF2D55)
            }
        }
        
        func title(strings: PresentationStrings) -> String {
            switch self {
            case .photos:
                return strings.StorageManagement_SectionPhotos
            case .videos:
                return strings.StorageManagement_SectionVideos
            case .files:
                return strings.StorageManagement_SectionFiles
            case .music:
                return strings.StorageManagement_SectionMusic
            case .other:
                return strings.StorageManagement_SectionOther
            case .stickers:
                return strings.StorageManagement_SectionStickers
            case .avatars:
                return strings.StorageManagement_SectionAvatars
            case .misc:
                return strings.StorageManagement_SectionMiscellaneous
            case .stories:
                return strings.StorageManagement_SectionStories
            }
        }
        
        var particle: String? {
            switch self {
            case .photos:
                return "Settings/Storage/ParticlePhotos"
            case .videos:
                return "Settings/Storage/ParticleVideos"
            case .files:
                return "Settings/Storage/ParticleDocuments"
            case .music:
                return "Settings/Storage/ParticleMusic"
            case .other:
                return "Settings/Storage/ParticleOther"
            case .stickers:
                return "Settings/Storage/ParticleStickers"
            case .avatars:
                return "Settings/Storage/ParticleAvatars"
            case .misc:
                return "Settings/Storage/ParticleOther"
            case .stories:
                return "Settings/Storage/ParticleOther"
            }
        }
    }
    
    private final class AggregatedData {
        let peerId: EnginePeer.Id?
        let stats: AllStorageUsageStats
        let contextStats: StorageUsageStats
        let messages: [EngineMessage.Id: EngineMessage]

        var isSelectingPeers: Bool = false
        private(set) var selectionState: SelectionState

        let existingCategories: Set<Category>
        let availableBytes: [Category: Int64]
        private var categories: StorageCategorySelection<Category, EngineMessage.Id>
        var selectedCategories: Set<Category> { self.categories.checked }
        var clearCategories: Set<Category> { self.categories.authorized }
        var categoryBytes: StorageSelectionBytes<Category> { self.categories.bytes }

        let peerItems: StoragePeerListPanelComponent.Items?
        let imageItems: StorageMediaGridPanelComponent.Items?
        let fileItems: StorageFileListPanelComponent.Items?
        let musicItems: StorageFileListPanelComponent.Items?

        private(set) var selectedSize: Int64 = 0

        // A selected peer contributes its full size less the excluded rows.
        // Otherwise only individually selected rows contribute. Keep the two
        // terms separate when visible sizes exceed the recorded peer total.
        private struct PeerSelection {
            var full: Int64?
            var rows: Int64 = 0

            var bytes: Int64 {
                if let full = self.full { return max(0, full - self.rows) }
                return self.rows
            }
        }
        private let messagesByPeer: [EnginePeer.Id: [EngineMessage.Id]]
        private var contributions: [EnginePeer.Id: PeerSelection] = [:]

        struct ClearSnapshot {
            let peerId: EnginePeer.Id?
            let selection: SelectionState
            let messages: [EngineMessage.Id: EngineMessage]
            let categories: StorageCategorySelection<Category, EngineMessage.Id>

            func clearExceptions() -> (include: [EngineMessage], exclude: [EngineMessage]) {
                if self.peerId != nil {
                    let ids = self.categories.exceptions(selected: self.selection.selectedMessages)
                    return (ids.include.compactMap { self.messages[$0] }, ids.exclude.compactMap { self.messages[$0] })
                }
                var include: [EngineMessage] = []
                var exclude: [EngineMessage] = []
                for (id, message) in self.messages {
                    let selected = self.selection.selectedMessages.contains(id)
                    if self.selection.selectedPeers.contains(id.peerId) {
                        if !selected { exclude.append(message) }
                    } else if selected {
                        include.append(message)
                    }
                }
                return (include, exclude)
            }
        }

        func clearSnapshot() -> ClearSnapshot {
            return ClearSnapshot(peerId: self.peerId, selection: self.selectionState, messages: self.messages, categories: self.categories)
        }

        init(
            peerId: EnginePeer.Id?,
            stats: AllStorageUsageStats,
            messages: [EngineMessage.Id: EngineMessage],
            peerItems: StoragePeerListPanelComponent.Items?,
            imageItems: StorageMediaGridPanelComponent.Items?,
            fileItems: StorageFileListPanelComponent.Items?,
            musicItems: StorageFileListPanelComponent.Items?
        ) {
            self.peerId = peerId
            self.stats = stats
            if let peerId {
                self.contextStats = stats.peers[peerId]?.stats ?? StorageUsageStats(categories: [:])
            } else {
                self.contextStats = stats.totalStats
            }
            
            self.messages = messages
            
            self.messagesByPeer = peerId == nil ? Dictionary(grouping: messages.keys, by: { $0.peerId }) : [:]
            
            self.peerItems = peerItems
            self.imageItems = imageItems
            self.fileItems = fileItems
            self.musicItems = musicItems
            
            var availableBytes: [Category: Int64] = [:]
            for (category, value) in self.contextStats.categories {
                if value.size > 0 {
                    availableBytes[Category(category)] = value.size
                }
            }
            self.availableBytes = availableBytes
            self.existingCategories = Set(availableBytes.keys)
            var rows: [Category: [EngineMessage.Id: Int64]] = [:]
            var complete = Set<Category>()
            var selected = StorageMessageSelection(messages.keys)
            if peerId != nil {
                // Match the renderer's precedence for media carrying both types.
                let videos = self.contextStats.categories[.videos]?.messages
                if let imageItems {
                    for item in imageItems.items {
                        let category: Category = videos?[item.message.id] != nil ? .videos : .photos
                        rows[category, default: [:]][item.message.id] = item.size
                    }
                }
                if let fileItems {
                    for item in fileItems.items { rows[.files, default: [:]][item.message.id] = item.size }
                }
                if let musicItems {
                    for item in musicItems.items { rows[.music, default: [:]][item.message.id] = item.size }
                }
                for (key, stats) in self.contextStats.categories {
                    let category = Category(key)
                    guard let sizes = rows[category] else { continue }
                    let ids = Set(sizes.keys)
                    for id in ids { selected.set(id, selected: true) }
                    if StorageUsagePresentation.coversCategory(visible: ids, selected: ids, sizes: stats.messages, total: stats.size) {
                        complete.insert(category)
                    }
                }
            }
            self.selectionState = SelectionState(selectedPeers: [], selectedMessages: selected)
            self.categories = StorageCategorySelection(totals: availableBytes, rows: rows, complete: complete)
            if peerId != nil { self.selectedSize = self.categoryBytes.total }
        }

        func toggleCategories(_ categories: Set<Category>) {
            guard !categories.isEmpty else { return }
            var selected = self.selectionState.selectedMessages
            self.categories.toggle(categories, selected: &selected)
            self.selectionState = SelectionState(selectedPeers: self.selectionState.selectedPeers, selectedMessages: selected)
            if self.peerId != nil { self.selectedSize = self.categoryBytes.total }
        }

        func clearPeerSelection() {
            guard self.peerId == nil else { return }
            var messages = self.selectionState.selectedMessages
            messages.clear()
            self.selectionState = SelectionState(selectedPeers: [], selectedMessages: messages)
            self.contributions.removeAll()
            self.selectedSize = 0
        }

        private func updateContribution(_ value: PeerSelection?, for peer: EnginePeer.Id) {
            let previous = self.contributions[peer]?.bytes ?? 0
            self.contributions[peer] = value
            if self.selectedSize == .max {
                self.selectedSize = self.contributions.values.reduce(0) { StorageUsagePresentation.addBytes($0, $1.bytes) }
            } else {
                self.selectedSize = StorageUsagePresentation.addBytes(self.selectedSize - previous, value?.bytes ?? 0)
            }
        }

        func togglePeerSelection(id: EnginePeer.Id) {
            guard self.peerId == nil, let stats = self.stats.peers[id]?.stats else { return }
            var peers = self.selectionState.selectedPeers
            var messages = self.selectionState.selectedMessages
            let selecting = peers.insert(id).inserted
            if !selecting { peers.remove(id) }
            if let ids = self.messagesByPeer[id] {
                for message in ids { messages.set(message, selected: selecting) }
            }
            self.selectionState = SelectionState(selectedPeers: peers, selectedMessages: messages)
            let total = stats.categories.values.reduce(Int64(0)) { StorageUsagePresentation.addBytes($0, $1.size) }
            self.updateContribution(selecting ? PeerSelection(full: total) : nil, for: id)
        }

        func toggleMessageSelection(id: EngineMessage.Id) {
            guard self.messages[id] != nil else { return }
            var messages = self.selectionState.selectedMessages
            let selecting = !messages.contains(id)
            messages.set(id, selected: selecting)
            self.selectionState = SelectionState(selectedPeers: self.selectionState.selectedPeers, selectedMessages: messages)
            if self.peerId != nil {
                self.categories.changed(id, selected: messages)
                self.selectedSize = self.categoryBytes.total
                return
            }
            let peer = id.peerId
            var contribution = self.contributions[peer] ?? PeerSelection()
            let wholePeer = contribution.full != nil
            let stats = wholePeer ? self.stats.peers[peer]?.stats : self.contextStats
            func bytes(_ message: EngineMessage.Id) -> Int64 {
                return stats?.categories.values.reduce(Int64(0)) {
                    StorageUsagePresentation.addBytes($0, $1.messages[message, default: 0])
                } ?? 0
            }
            if selecting != wholePeer {
                contribution.rows = StorageUsagePresentation.addBytes(contribution.rows, bytes(id))
            } else if contribution.rows == .max {
                // Saturation lost information. Recover only this peer.
                contribution.rows = 0
                for other in self.messagesByPeer[peer] ?? [] where messages.contains(other) != wholePeer {
                    contribution.rows = StorageUsagePresentation.addBytes(contribution.rows, bytes(other))
                }
            } else {
                contribution.rows = max(0, contribution.rows - bytes(id))
            }
            self.updateContribution(wholePeer || contribution.rows > 0 ? contribution : nil, for: peer)
        }
    }

    class View: UIView, UIScrollViewDelegate {
        private let scrollView: ScrollViewImpl
        
        private var aggregatedData: AggregatedData?
        private var otherCategories: Set<Category> = Set()
        
        private var cacheSettings: CacheStorageSettings?
        private var cacheSettingsExceptionCount: [CacheStorageSettings.PeerStorageCategory: Int32]?
        
        private var currentSelectedPanelId: AnyHashable?
        
        private var clearingDisplayTimestamp: Double?
        private weak var pendingClear: AnyObject?
        private var reloading = false
        private var clearForegroundDisposable: Disposable?
        private var clearInForeground = false
        private var showClearEffects: Bool {
            return self.isClearing && self.screenVisible && self.window != nil && self.clearInForeground
        }
        private var activeClear: StorageClearProgress? {
            didSet {
                self.clearForegroundDisposable?.dispose()
                self.clearForegroundDisposable = nil
                self.clearInForeground = false
                if let operation = self.activeClear, let component = self.component {
                    self.clearForegroundDisposable = (component.context.sharedContext.applicationBindings.applicationInForeground
                    |> distinctUntilChanged
                    |> deliverOnMainQueue).startStrict(next: { [weak self] foreground in
                        guard let self, self.activeClear === operation else { return }
                        self.clearInForeground = foreground
                        self.updateClearActivity()
                    })
                }
                self.updateClearActivity()
            }
        }
        private var isClearing: Bool { self.activeClear != nil }
        private var isBusy: Bool { self.isClearing || self.reloading }
        private let clearDisposable = MetaDisposable()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            self.updateClearActivity()
        }

        private func updateClearActivity() {
            let active = self.showClearEffects
            if active {
                if self.keepScreenActiveDisposable == nil {
                    self.keepScreenActiveDisposable = self.component?.context.sharedContext.applicationBindings.pushIdleTimerExtension()
                }
            } else {
                self.keepScreenActiveDisposable?.dispose()
                self.keepScreenActiveDisposable = nil
            }
            self.clearingNode?.setAnimationVisible(active)
        }

        private var isOtherCategoryExpanded: Bool = false
        
        private let navigationRightButtonsBackground: GlassBackgroundView
        private let navigationEditButton = ComponentView<Empty>()
        private let navigationDoneButton = ComponentView<Empty>()
        
        private let edgeEffectView: EdgeEffectView
        
        private let headerView = ComponentView<Empty>()
        private let headerOffsetContainer: UIView
        private let headerDescriptionView = ComponentView<Empty>()
        
        private let headerProgressBackgroundLayer: SimpleLayer
        private let headerProgressForegroundLayer: SimpleLayer
        
        private var chartAvatarNode: AvatarNode?
        private var chartHasData: Bool = false
        
        private var doneStatusCircle: SimpleShapeLayer?
        private var doneStatusNode: RadialStatusNode?
        
        private let scrollContainerView: UIView
        private let topContentOverlayView: UIView

        private let pieChartView = ComponentView<Empty>()
        private let chartTotalLabel = ComponentView<Empty>()
        private let categoriesView = ComponentView<Empty>()
        private let categoriesDescriptionView = ComponentView<Empty>()
        
        private let keepDurationTitleView = ComponentView<Empty>()
        private let keepDurationDescriptionView = ComponentView<Empty>()
        private var keepDurationSectionContainerView: UIView
        private var keepDurationItems: [AnyHashable: ComponentView<Empty>] = [:]
        
        private let keepSizeTitleView = ComponentView<Empty>()
        private let keepSizeView = ComponentView<Empty>()
        private let keepSizeDescriptionView = ComponentView<Empty>()
        
        private let panelContainer = ComponentView<StorageUsagePanelContainerEnvironment>()
        
        private var selectionPanel: ComponentView<Empty>?
        
        private var clearingNode: StorageUsageClearProgressOverlayNode?
        
        private var loadingView: UIActivityIndicatorView?
        
        private var component: StorageUsageScreenComponent?
        private weak var state: EmptyComponentState?
        private var screenVisible = false
        private var navigationMetrics: (navigationHeight: CGFloat, statusBarHeight: CGFloat)?
        private var controller: (() -> ViewController?)?
        
        private var enableVelocityTracking: Bool = false
        private var previousVelocityM1: CGFloat = 0.0
        private var previousVelocity: CGFloat = 0.0
        
        private var ignoreScrolling: Bool = false
        
        private var statsDisposable: Disposable?
        private var messagesDisposable: Disposable?
        private var cacheSettingsDisposable: Disposable?
        private var keepScreenActiveDisposable: Disposable?
        
        override init(frame: CGRect) {
            self.headerOffsetContainer = SparseContainerView()
            
            self.scrollContainerView = UIView()

            self.topContentOverlayView = UIView()
            self.topContentOverlayView.isUserInteractionEnabled = false
            self.topContentOverlayView.alpha = 0.0

            self.scrollView = ScrollViewImpl()
            
            self.keepDurationSectionContainerView = UIView()
            self.keepDurationSectionContainerView.clipsToBounds = true
            self.keepDurationSectionContainerView.layer.cornerRadius = 26.0
            
            self.headerProgressBackgroundLayer = SimpleLayer()
            self.headerProgressForegroundLayer = SimpleLayer()
            
            self.navigationRightButtonsBackground = GlassBackgroundView()
            
            self.edgeEffectView = EdgeEffectView()
            
            super.init(frame: frame)
            
            self.scrollView.delaysContentTouches = true
            self.scrollView.canCancelContentTouches = true
            self.scrollView.clipsToBounds = false
            if #available(iOSApplicationExtension 11.0, iOS 11.0, *) {
                self.scrollView.contentInsetAdjustmentBehavior = .never
            }
            if #available(iOS 13.0, *) {
                self.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
            }
            self.scrollView.showsVerticalScrollIndicator = false
            self.scrollView.showsHorizontalScrollIndicator = false
            self.scrollView.alwaysBounceHorizontal = false
            self.scrollView.scrollsToTop = false
            self.scrollView.delegate = self
            self.scrollView.clipsToBounds = true
            self.addSubview(self.scrollView)
            
            self.scrollView.addSubview(self.scrollContainerView)
            
            self.scrollContainerView.addSubview(self.keepDurationSectionContainerView)
            
            self.scrollView.layer.addSublayer(self.headerProgressBackgroundLayer)
            self.scrollView.layer.addSublayer(self.headerProgressForegroundLayer)
            
            self.addSubview(self.edgeEffectView)
        }
        
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
        
        deinit {
            self.clearForegroundDisposable?.dispose()
            self.clearDisposable.dispose()
            self.cacheSettingsDisposable?.dispose()
            self.statsDisposable?.dispose()
            self.messagesDisposable?.dispose()
            self.keepScreenActiveDisposable?.dispose()
        }
        
        // VoiceOver order: the header that floats over the content (title, total, which live in a zero-size container
        // VoiceOver does not walk into on its own), Edit/Done, the scrolling content, the selection panel. The
        // progress overlay temporarily replaces controls blocked by the operation.
        override var accessibilityElements: [Any]? {
            get {
                if self.showClearEffects, let clearingNode = self.clearingNode {
                    return [clearingNode.view]
                }
                var elements: [Any] = []
                let headerViews = self.headerOffsetContainer.subviews.filter { !$0.isHidden && $0.alpha > 0.01 && !$0.accessibilityElementsHidden }.sorted { lhs, rhs in
                    if abs(lhs.frame.minY - rhs.frame.minY) > 1.0 {
                        return lhs.frame.minY < rhs.frame.minY
                    }
                    return lhs.frame.minX < rhs.frame.minX
                }
                elements.append(contentsOf: headerViews)
                if self.navigationRightButtonsBackground.superview != nil, !self.navigationRightButtonsBackground.isHidden, self.navigationRightButtonsBackground.alpha > 0.01 {
                    elements.append(self.navigationRightButtonsBackground)
                }
                // The scrolling content top to bottom (sections are added as data arrives, so their subview order is
                // not the reading order: the cache-size footer could follow the panel).
                // The panels (chats / media / files) are the last section; their frame starts above the footer before them.
                let panelView = self.panelContainer.view
                let contentViews = self.scrollContainerView.subviews.filter { !$0.isHidden && $0.alpha > 0.01 && !$0.accessibilityElementsHidden && $0 !== panelView }.sorted { $0.frame.minY < $1.frame.minY }
                elements.append(contentsOf: contentViews)
                if let panelView, panelView.superview != nil, !panelView.isHidden {
                    elements.append(panelView)
                }
                if let selectionPanelView = self.selectionPanel?.view, selectionPanelView.superview != nil {
                    elements.append(selectionPanelView)
                }
                return elements
            } set(value) {
            }
        }
        
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard let result = super.hitTest(point, with: event) else {
                return nil
            }
            var currentParent: UIView? = result
            while true {
                if currentParent == nil || currentParent === self {
                    break
                }
                if let scrollView = currentParent as? UIScrollView {
                    if scrollView === self.scrollView {
                        break
                    }
                    if scrollView.isDecelerating && scrollView.contentOffset.y < -scrollView.contentInset.top {
                        return self.scrollView
                    }
                }
                currentParent = currentParent?.superview
            }
            return result
        }
        
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            self.enableVelocityTracking = true
        }
        
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if !self.ignoreScrolling {
                if self.enableVelocityTracking {
                    self.previousVelocityM1 = self.previousVelocity
                    if let value = (scrollView.value(forKey: (["_", "verticalVelocity"] as [String]).joined()) as? NSNumber)?.doubleValue {
                        self.previousVelocity = CGFloat(value)
                    }
                }
                
                self.updateScrolling(transition: .immediate)
            }
        }
        
        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            guard let _ = self.navigationMetrics else {
                return
            }
            
            let paneAreaExpansionDistance: CGFloat = 32.0
            let paneAreaExpansionFinalPoint: CGFloat = scrollView.contentSize.height - scrollView.bounds.height
            if targetContentOffset.pointee.y > paneAreaExpansionFinalPoint - paneAreaExpansionDistance && targetContentOffset.pointee.y < paneAreaExpansionFinalPoint {
                targetContentOffset.pointee.y = paneAreaExpansionFinalPoint
                self.enableVelocityTracking = false
                self.previousVelocity = 0.0
                self.previousVelocityM1 = 0.0
            }
        }
        
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            if let panelContainerView = self.panelContainer.view as? StorageUsagePanelContainerComponent.View {
                let _ = panelContainerView
                let paneAreaExpansionFinalPoint: CGFloat = scrollView.contentSize.height - scrollView.bounds.height
                if abs(scrollView.contentOffset.y - paneAreaExpansionFinalPoint) < .ulpOfOne {
                    //panelContainerView.transferVelocity(self.previousVelocityM1)
                }
            }
        }
        
        private func updateScrolling(transition: ComponentTransition) {
            let scrollBounds = self.scrollView.bounds
            
            let isLockedAtPanels = scrollBounds.maxY == self.scrollView.contentSize.height
            
            if let headerView = self.headerView.view, let navigationMetrics = self.navigationMetrics {
                var headerOffset: CGFloat = scrollBounds.minY
                
                let minY = navigationMetrics.statusBarHeight + floor((navigationMetrics.navigationHeight - navigationMetrics.statusBarHeight) / 2.0)
                
                let minOffset = headerView.center.y - minY
                
                headerOffset = min(headerOffset, minOffset)
                
                let animatedTransition = ComponentTransition(animation: .curve(duration: 0.18, curve: .easeInOut))
                let navigationBackgroundAlpha: CGFloat = abs(headerOffset - minOffset) < 4.0 ? 1.0 : 0.0
                
                var buttonsMasterAlpha: CGFloat = 1.0
                if let component = self.component, component.peer != nil {
                    buttonsMasterAlpha = 0.0
                } else {
                    if self.currentSelectedPanelId == nil || self.currentSelectedPanelId == AnyHashable("peers") {
                        buttonsMasterAlpha = 1.0
                    } else {
                        buttonsMasterAlpha = 0.0
                    }
                }
                
                animatedTransition.setAlpha(view: self.navigationRightButtonsBackground, alpha: buttonsMasterAlpha * navigationBackgroundAlpha)
                
                let expansionDistance: CGFloat = 32.0
                var expansionDistanceFactor: CGFloat = abs(scrollBounds.maxY - self.scrollView.contentSize.height) / expansionDistance
                expansionDistanceFactor = max(0.0, min(1.0, expansionDistanceFactor))
                
                if let panelContainerView = self.panelContainer.view as? StorageUsagePanelContainerComponent.View {
                    panelContainerView.updateNavigationMergeFactor(value: 1.0 - expansionDistanceFactor, transition: transition)
                }
                self.topContentOverlayView.alpha = 1.0 - expansionDistanceFactor
                
                var offsetFraction: CGFloat = abs(headerOffset - minOffset) / 60.0
                offsetFraction = min(1.0, max(0.0, offsetFraction))
                transition.setScale(view: headerView, scale: 1.0 * offsetFraction + 0.8 * (1.0 - offsetFraction))
                
                transition.setBounds(view: self.headerOffsetContainer, bounds: CGRect(origin: CGPoint(x: 0.0, y: headerOffset), size: self.headerOffsetContainer.bounds.size))
                
                let headerContentsAlpha = offsetFraction
                let chartContentsAlpha = self.chartHasData ? headerContentsAlpha : 0.0
                if let chartAvatarNode = self.chartAvatarNode {
                    transition.setAlpha(view: chartAvatarNode.view, alpha: chartContentsAlpha)
                }
                (self.pieChartView.view as? PieChartComponent.View)?.setChartVisible(self.screenVisible && headerContentsAlpha > 0.0 && !self.isClearing)
                if let pieChartComponentView = self.pieChartView.view {
                    transition.setAlpha(view: pieChartComponentView, alpha: headerContentsAlpha)
                }
                if let doneStatusNode = self.doneStatusNode {
                    transition.setAlpha(view: doneStatusNode.view, alpha: headerContentsAlpha)
                }
                if let chartTotalLabelView = self.chartTotalLabel.view {
                    transition.setAlpha(view: chartTotalLabelView, alpha: chartContentsAlpha)
                }
            }
            
            let _ = self.panelContainer.updateEnvironment(
                transition: transition,
                environment: {
                    StorageUsagePanelContainerEnvironment(isScrollable: isLockedAtPanels)
                }
            )
        }
        
        func update(component: StorageUsageScreenComponent, availableSize: CGSize, state: EmptyComponentState, environment: Environment<ViewControllerComponentContainer.Environment>, transition: ComponentTransition) -> CGSize {
            self.component = component
            self.state = state
            
            let environment = environment[ViewControllerComponentContainer.Environment.self].value
            if self.screenVisible != environment.isVisible {
                self.screenVisible = environment.isVisible
                self.updateClearActivity()
            }
            
            if self.aggregatedData == nil {
                let loadingView: UIActivityIndicatorView
                if let current = self.loadingView {
                    loadingView = current
                } else {
                    let style: UIActivityIndicatorView.Style
                    if environment.theme.overallDarkAppearance {
                        style = .large
                    } else {
                        if #available(iOS 13.0, *) {
                            style = .large
                        } else {
                            style = .gray
                        }
                    }
                    loadingView = UIActivityIndicatorView(style: style)
                    self.loadingView = loadingView
                    loadingView.sizeToFit()
                    self.insertSubview(loadingView, belowSubview: self.scrollView)
                }
                let loadingViewSize = loadingView.bounds.size
                transition.setFrame(view: loadingView, frame: CGRect(origin: CGPoint(x: floor((availableSize.width - loadingViewSize.width) / 2.0), y: floor((availableSize.height - loadingViewSize.height) / 2.0)), size: loadingViewSize))
                if !loadingView.isAnimating {
                    loadingView.startAnimating()
                }
            } else {
                if let loadingView = self.loadingView {
                    self.loadingView = nil
                    if environment.isVisible {
                        loadingView.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.2, removeOnCompletion: false, completion: { [weak loadingView] _ in
                            loadingView?.removeFromSuperview()
                        })
                    } else {
                        loadingView.removeFromSuperview()
                    }
                }
            }
            
            if component.peer == nil && self.cacheSettingsDisposable == nil {
                let context = component.context
                let cacheSettingsExceptionCount: Signal<[CacheStorageSettings.PeerStorageCategory: Int32], NoError> = context.engine.data.subscribe(
                    TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: PreferencesKeys.accountSpecificCacheStorageSettings)
                )
                |> map { preferencesEntry -> AccountSpecificCacheStorageSettings in
                    return preferencesEntry?.get(AccountSpecificCacheStorageSettings.self) ?? AccountSpecificCacheStorageSettings.defaultSettings
                }
                |> distinctUntilChanged
                |> mapToSignal { accountSpecificSettings -> Signal<[CacheStorageSettings.PeerStorageCategory: Int32], NoError> in
                    return context.engine.data.get(
                        EngineDataMap(accountSpecificSettings.peerStorageTimeoutExceptions.map(\.key).map(TelegramEngine.EngineData.Item.Peer.Peer.init(id:)))
                    )
                    |> map { peers -> [CacheStorageSettings.PeerStorageCategory: Int32] in
                        var result: [CacheStorageSettings.PeerStorageCategory: Int32] = [:]
                        
                        for (_, peer) in peers {
                            guard let peer else {
                                continue
                            }
                            switch peer {
                            case .user, .secretChat:
                                result[.privateChats, default: 0] += 1
                            case .legacyGroup:
                                result[.groups, default: 0] += 1
                            case let .channel(channel):
                                if case .group = channel.info {
                                    result[.groups, default: 0] += 1
                                } else {
                                    result[.channels, default: 0] += 1
                                }
                            case .community:
                                break
                            }
                        }
                        
                        return result
                    }
                }
                
                self.cacheSettingsDisposable = (combineLatest(queue: .mainQueue(),
                    component.context.sharedContext.accountManager.sharedData(keys: [SharedDataKeys.cacheStorageSettings])
                    |> map { sharedData -> CacheStorageSettings in
                        let cacheSettings: CacheStorageSettings
                        if let value = sharedData.entries[SharedDataKeys.cacheStorageSettings]?.get(CacheStorageSettings.self) {
                            cacheSettings = value
                        } else {
                            cacheSettings = CacheStorageSettings.defaultSettings
                        }
                        
                        return cacheSettings
                    },
                    cacheSettingsExceptionCount
                )
                |> deliverOnMainQueue).start(next: { [weak self] cacheSettings, cacheSettingsExceptionCount in
                    guard let self else {
                        return
                    }
                    guard self.cacheSettings != cacheSettings || self.cacheSettingsExceptionCount != cacheSettingsExceptionCount else { return }
                    self.cacheSettings = cacheSettings
                    self.cacheSettingsExceptionCount = cacheSettingsExceptionCount
                    if self.aggregatedData != nil {
                        self.state?.updated(transition: .immediate)
                    }
                })
            }
            if self.statsDisposable == nil {
                self.reloadStats(firstTime: true, completion: { _ in })
            }
            
            if self.headerOffsetContainer.superview == nil {
                self.addSubview(self.headerOffsetContainer)
            }
            if self.navigationRightButtonsBackground.superview == nil {
                self.addSubview(self.navigationRightButtonsBackground)
            }
            
            var wasLockedAtPanels = false
            if let panelContainerView = self.panelContainer.view {
                if self.scrollView.bounds.minY > 0.0 && abs(self.scrollView.bounds.minY - (panelContainerView.frame.minY - 0.0)) <= UIScreenPixel {
                    wasLockedAtPanels = true
                }
            }
            
            let animationHint = transition.userData(AnimationHint.self)
            
            if let animationHint {
                if case .firstStatsUpdate = animationHint.value {
                    let alphaTransition: ComponentTransition
                    if environment.isVisible {
                        alphaTransition = .easeInOut(duration: 0.25)
                    } else {
                        alphaTransition = .immediate
                    }
                    alphaTransition.setAlpha(view: self.scrollView, alpha: self.aggregatedData != nil ? 1.0 : 0.0)
                    alphaTransition.setAlpha(view: self.headerOffsetContainer, alpha: self.aggregatedData != nil ? 1.0 : 0.0)
                } else if case .clearedItems = animationHint.value {
                    if let snapshotView = self.scrollContainerView.snapshotView(afterScreenUpdates: false) {
                        snapshotView.frame = self.scrollContainerView.frame
                        self.scrollView.insertSubview(snapshotView, aboveSubview: self.scrollContainerView)
                        self.scrollContainerView.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.2)
                        snapshotView.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.25, removeOnCompletion: false, completion: { [weak snapshotView] _ in
                            snapshotView?.removeFromSuperview()
                        })
                    }
                }
            } else {
                transition.setAlpha(view: self.scrollView, alpha: self.aggregatedData != nil ? 1.0 : 0.0)
                transition.setAlpha(view: self.headerOffsetContainer, alpha: self.aggregatedData != nil ? 1.0 : 0.0)
            }
            
            self.controller = environment.controller
            
            self.navigationMetrics = (environment.navigationHeight, environment.statusBarHeight)
            
            let navigationEditButtonSize = self.navigationEditButton.update(
                transition: transition,
                component: AnyComponent(Button(
                    content: AnyComponent(Text(text: environment.strings.Common_Edit, font: Font.regular(17.0), color: environment.theme.chat.inputPanel.panelControlColor)),
                    contentInsets: UIEdgeInsets(top: 0.0, left: 6.0, bottom: 0.0, right: 6.0),
                    action: { [weak self] in
                        guard let self else {
                            return
                        }
                        if let aggregatedData = self.aggregatedData, !aggregatedData.isSelectingPeers {
                            aggregatedData.isSelectingPeers = true
                            self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                        }
                    }
                ).minSize(CGSize(width: 44.0, height: 44.0))),
                environment: {},
                containerSize: CGSize(width: 150.0, height: 44.0)
            )
            if let navigationEditButtonView = self.navigationEditButton.view {
                if navigationEditButtonView.superview == nil {
                    self.navigationRightButtonsBackground.contentView.addSubview(navigationEditButtonView)
                }
                transition.setFrame(view: navigationEditButtonView, frame: CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: navigationEditButtonSize))
            }
            
            let navigationDoneButtonSize = self.navigationDoneButton.update(
                transition: transition,
                component: AnyComponent(Button(
                    content: AnyComponent(Text(text: environment.strings.Common_Done, font: Font.semibold(17.0), color: environment.theme.chat.inputPanel.panelControlColor)),
                    contentInsets: UIEdgeInsets(top: 0.0, left: 6.0, bottom: 0.0, right: 6.0),
                    action: { [weak self] in
                        guard let self, let aggregatedData = self.aggregatedData else {
                            return
                        }
                        aggregatedData.isSelectingPeers = false
                        aggregatedData.clearPeerSelection()
                        self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                    }
                ).minSize(CGSize(width: 44.0, height: 44.0))),
                environment: {},
                containerSize: CGSize(width: 150.0, height: 44.0)
            )
            if let navigationDoneButtonView = self.navigationDoneButton.view {
                if navigationDoneButtonView.superview == nil {
                    self.navigationRightButtonsBackground.contentView.addSubview(navigationDoneButtonView)
                }
                transition.setFrame(view: navigationDoneButtonView, frame: CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: navigationDoneButtonSize))
            }
            
            let navigationRightButtonMaxWidth: CGFloat = max(navigationEditButtonSize.width, navigationDoneButtonSize.width)
            
            var rightButtonsWidth: CGFloat = 0.0
            let isSelectingPeers = self.aggregatedData?.isSelectingPeers ?? false
            if let navigationEditButtonView = self.navigationEditButton.view {
                if !isSelectingPeers {
                    rightButtonsWidth += navigationEditButtonSize.width
                }
                transition.setAlpha(view: navigationEditButtonView, alpha: isSelectingPeers ? 0.0 : 1.0)
            }
            if let navigationDoneButtonView = self.navigationDoneButton.view {
                if isSelectingPeers {
                    rightButtonsWidth += navigationDoneButtonSize.width
                }
                transition.setAlpha(view: navigationDoneButtonView, alpha: isSelectingPeers ? 1.0 : 0.0)
            }
            
            let navigationRightButtonsBackgroundSize = CGSize(width: max(44.0, rightButtonsWidth), height: 44.0)
            self.navigationRightButtonsBackground.update(size: navigationRightButtonsBackgroundSize, cornerRadius: 44.0 * 0.5, isDark: environment.theme.overallDarkAppearance, tintColor: .init(kind: .panel), isInteractive: true, transition: transition)
            let navigationRightButtonsBackgroundFrame = CGRect(origin: CGPoint(x: availableSize.width - environment.safeInsets.right - environment.navigationBarTrailingButtonsInset - 16.0 - navigationRightButtonsBackgroundSize.width, y: environment.statusBarHeight + 2.0 + floor((environment.navigationHeight - environment.statusBarHeight - 44.0) * 0.5)), size: navigationRightButtonsBackgroundSize)
            transition.setFrame(view: self.navigationRightButtonsBackground, frame: navigationRightButtonsBackgroundFrame)
            
            self.backgroundColor = environment.theme.list.blocksBackgroundColor
            
            let edgeEffectHeight: CGFloat = environment.navigationHeight + 24.0
            let edgeEffectFrame = CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: CGSize(width: availableSize.width, height: edgeEffectHeight))
            transition.setFrame(view: self.edgeEffectView, frame: edgeEffectFrame)
            self.edgeEffectView.update(content: environment.theme.list.blocksBackgroundColor, alpha: 1.0, rect: edgeEffectFrame, edge: .top, edgeSize: min(64.0, edgeEffectHeight), transition: transition)
            
            var contentHeight: CGFloat = 0.0
            
            let topInset: CGFloat = 19.0
            let sideInset: CGFloat = 16.0 + environment.safeInsets.left
            // iPhone Duo: one side's safe inset is the side strip, so the right margin is its own and centered
            // content is centered in the band between the insets. With equal insets both are the old values.
            let rightSideInset: CGFloat = 16.0 + environment.safeInsets.right
            let bandCenterX: CGFloat = environment.safeInsets.left + (availableSize.width - environment.safeInsets.left - environment.safeInsets.right) / 2.0
            
            var bottomInset: CGFloat = environment.safeInsets.bottom
            
            var bottomPanelSelectionData: (size: Int64, isComplete: Bool)?
            if let aggregatedData = self.aggregatedData {
                if let _ = component.peer {
                    bottomPanelSelectionData = (aggregatedData.selectedSize, true)
                } else if !aggregatedData.selectionState.isEmpty {
                    bottomPanelSelectionData = (aggregatedData.selectedSize, false)
                }
            }
            
            if let bottomPanelSelectionData {
                let selectionPanel: ComponentView<Empty>
                var selectionPanelTransition = transition
                if let current = self.selectionPanel {
                    selectionPanel = current
                } else {
                    selectionPanelTransition = .immediate
                    selectionPanel = ComponentView()
                    self.selectionPanel = selectionPanel
                }
                
                // The bottom panel spans iPhone Duo's side strip; it keeps clear only of a corner block at the bottom.
                let selectionPanelSideInsets = environment.bottomEdgeSideInsets()
                let selectionPanelSize = selectionPanel.update(
                    transition: selectionPanelTransition,
                    component: AnyComponent(BottomButtonPanelComponent(
                        theme: environment.theme,
                        title: bottomPanelSelectionData.isComplete ? environment.strings.StorageManagement_ClearCache : environment.strings.StorageManagement_ClearSelected,
                        label: bottomPanelSelectionData.size == 0 ? nil : dataSizeString(Int(bottomPanelSelectionData.size), formatting: DataSizeStringFormatting(strings: environment.strings, decimalSeparator: environment.dateTimeFormat.decimalSeparator)),
                        isEnabled: !self.isBusy && bottomPanelSelectionData.size > 0,
                        insets: UIEdgeInsets(top: 0.0, left: 16.0 + selectionPanelSideInsets.left, bottom: environment.safeInsets.bottom, right: 16.0 + selectionPanelSideInsets.right),
                        action: { [weak self] in
                            guard let self else {
                                return
                            }
                            self.requestClear(fromCategories: false)
                        }
                    )),
                    environment: {},
                    containerSize: availableSize
                )
                if let selectionPanelView = selectionPanel.view {
                    var animateIn = false
                    if selectionPanelView.superview == nil {
                        self.addSubview(selectionPanelView)
                        animateIn = true
                    }
                    selectionPanelTransition.setFrame(view: selectionPanelView, frame: CGRect(origin: CGPoint(x: 0.0, y: availableSize.height - selectionPanelSize.height), size: selectionPanelSize))
                    if animateIn {
                        transition.animatePosition(view: selectionPanelView, from: CGPoint(x: 0.0, y: selectionPanelSize.height), to: CGPoint(), additive: true)
                    }
                }
                bottomInset = selectionPanelSize.height
            } else if let selectionPanel = self.selectionPanel {
                self.selectionPanel = nil
                if let selectionPanelView = selectionPanel.view {
                    transition.setPosition(view: selectionPanelView, position: CGPoint(x: selectionPanelView.center.x, y: availableSize.height + selectionPanelView.bounds.height * 0.5), completion: { [weak selectionPanelView] _ in
                        selectionPanelView?.removeFromSuperview()
                    })
                }
            }
            
            contentHeight += environment.statusBarHeight + topInset
            
            let allCategories: [Category] = [
                .photos,
                .videos,
                .files,
                .music,
                .stickers,
                .avatars,
                .misc,
                .stories
            ]
            
            var listCategories: [StorageCategoriesComponent.CategoryData] = []
            
            let availableBytes = self.aggregatedData?.availableBytes ?? [:]
            let selection = self.aggregatedData?.categoryBytes ?? StorageSelectionBytes<Category>()
            let selectedTotal = selection.total
            let overview = selectedTotal == 0
            let totalStatsSize = availableBytes.values.reduce(Int64(0), StorageUsagePresentation.addBytes)
            let totalSelectedCategorySize = overview ? totalStatsSize : selectedTotal
            if let aggregatedData = self.aggregatedData {
                for category in allCategories {
                    let available = availableBytes[category, default: 0]
                    let contribution = overview ? available : selection[category]
                    let categorySize = contribution > 0 ? contribution : available
                    let categoryFraction = totalSelectedCategorySize == 0 ? 0.0 : Double(contribution) / Double(totalSelectedCategorySize)
                    if available > 0 {
                        listCategories.append(StorageCategoriesComponent.CategoryData(
                            key: category, color: category.color, title: category.title(strings: environment.strings), size: categorySize, sizeFraction: categoryFraction, isSelected: aggregatedData.selectedCategories.contains(category), subcategories: []))
                    }
                }
            }
            
            self.chartHasData = !listCategories.isEmpty
            // Group membership must stay stable as individual messages are toggled.
            listCategories.sort { availableBytes[$0.key, default: 0] > availableBytes[$1.key, default: 0] }
            
            var otherListCategories: [StorageCategoriesComponent.CategoryData] = []
            if listCategories.count > 5 {
                for i in (4 ..< listCategories.count).reversed() {
                    otherListCategories.insert(listCategories[i], at: 0)
                    listCategories.remove(at: i)
                }
            }
            self.otherCategories = Set(otherListCategories.map(\.key))
            
            var chartItems: [PieChartComponent.ChartData.Item] = []
            for listCategory in listCategories {
                chartItems.append(PieChartComponent.ChartData.Item(id: listCategory.key, displayValue: listCategory.sizeFraction, displaySize: listCategory.size, value: listCategory.sizeFraction, color: listCategory.color, particle: listCategory.key.particle, title: listCategory.title, mergeable: false, mergeFactor: 1.0, decimalSeparator: environment.dateTimeFormat.decimalSeparator))
            }

            var group = StorageCategoryGroup()
            var otherSum: CGFloat = 0.0
            for listCategory in otherListCategories {
                group.add(bytes: availableBytes[listCategory.key, default: 0], selectedBytes: selection[listCategory.key])
                var chartItem = PieChartComponent.ChartData.Item(id: listCategory.key, displayValue: listCategory.sizeFraction, displaySize: listCategory.size, value: listCategory.sizeFraction, color: listCategory.color, particle: listCategory.key.particle, title: listCategory.title, mergeable: false, mergeFactor: 1.0, decimalSeparator: environment.dateTimeFormat.decimalSeparator)

                if chartItem.value > 0.00001 {
                    chartItem.value = max(chartItem.value, 0.01)
                }
                otherSum += chartItem.value
                
                if !self.isOtherCategoryExpanded {
                    chartItem.value = 0.0
                }
                
                chartItems.append(chartItem)
            }
            
            if !otherListCategories.isEmpty {
                let display = group.display(overview: overview, chartBytes: totalSelectedCategorySize)
                let title = Category.other.title(strings: environment.strings)
                let listColor = self.isOtherCategoryExpanded ? Category.other.color : Category.misc.color
                listCategories.append(StorageCategoriesComponent.CategoryData(
                    key: Category.other, color: listColor, title: title, size: display.bytes, sizeFraction: display.fraction,
                    isSelected: otherListCategories.allSatisfy { $0.isSelected }, subcategories: otherListCategories))
                chartItems.append(PieChartComponent.ChartData.Item(id: AnyHashable(Category.other), displayValue: display.fraction, displaySize: display.bytes, value: self.isOtherCategoryExpanded ? 0.0 : otherSum, color: Category.misc.color, particle: Category.misc.particle, title: title, mergeable: false, mergeFactor: 1.0, decimalSeparator: environment.dateTimeFormat.decimalSeparator))
            }

            let chartData = PieChartComponent.ChartData(items: chartItems)
            self.pieChartView.parentState = state
            
            var pieChartTransition = transition
            if transition.animation.isImmediate, let animationHint, case .clearedItems = animationHint.value {
                pieChartTransition = ComponentTransition(animation: .curve(duration: 0.4, curve: .spring))
            }
            
            let pieChartSize = self.pieChartView.update(
                transition: pieChartTransition,
                component: AnyComponent(PieChartComponent(
                    theme: environment.theme,
                    strings: environment.strings,
                    emptyColor: UIColor(rgb: 0x34C759),
                    chartData: chartData
                )),
                environment: {},
                containerSize: CGSize(width: availableSize.width, height: 60.0)
            )
            let pieChartFrame = CGRect(origin: CGPoint(x: bandCenterX - availableSize.width / 2.0, y: contentHeight), size: pieChartSize)
            if let pieChartComponentView = self.pieChartView.view {
                if pieChartComponentView.superview == nil {
                    self.headerOffsetContainer.addSubview(pieChartComponentView)
                }
                
                pieChartTransition.setFrame(view: pieChartComponentView, frame: pieChartFrame)
            }
            if let _ = self.aggregatedData, listCategories.isEmpty {
                let checkColor = UIColor(rgb: 0x34C759)
                
                let doneStatusNode: RadialStatusNode
                var animateIn = false
                if let current = self.doneStatusNode {
                    doneStatusNode = current
                } else {
                    doneStatusNode = RadialStatusNode(backgroundNodeColor: .clear)
                    self.doneStatusNode = doneStatusNode
                    self.headerOffsetContainer.addSubview(doneStatusNode.view)
                    animateIn = true
                }
                let doneSize = CGSize(width: 100.0, height: 100.0)
                doneStatusNode.frame = CGRect(origin: CGPoint(x: floor(bandCenterX - doneSize.width / 2.0), y: contentHeight + (92.0 - doneSize.height) * 0.5), size: doneSize)
                
                let doneStatusCircle: SimpleShapeLayer
                if let current = self.doneStatusCircle {
                    doneStatusCircle = current
                } else {
                    doneStatusCircle = SimpleShapeLayer()
                    self.doneStatusCircle = doneStatusCircle
                    //self.scrollView.layer.addSublayer(doneStatusCircle)
                    doneStatusCircle.opacity = 0.0
                }
                
                if animateIn {
                    Queue.mainQueue().after(0.18, {
                        doneStatusNode.transitionToState(.check(checkColor, lineWidth: 6.0), animated: true)
                        doneStatusCircle.opacity = 1.0
                        doneStatusCircle.animateAlpha(from: 0.0, to: 1.0, duration: 0.12)
                    })
                }
                
                doneStatusCircle.lineWidth = 6.0
                doneStatusCircle.strokeColor = checkColor.cgColor
                doneStatusCircle.fillColor = nil
                doneStatusCircle.path = UIBezierPath(ovalIn: CGRect(origin: CGPoint(x: doneStatusCircle.lineWidth * 0.5, y: doneStatusCircle.lineWidth * 0.5), size: CGSize(width: doneSize.width - doneStatusCircle.lineWidth * 0.5, height: doneSize.height - doneStatusCircle.lineWidth * 0.5))).cgPath
                
                doneStatusCircle.frame = CGRect(origin: CGPoint(x: floor(bandCenterX - doneSize.width / 2.0), y: contentHeight), size: doneSize).insetBy(dx: -doneStatusCircle.lineWidth * 0.5, dy: -doneStatusCircle.lineWidth * 0.5)
                
                contentHeight += doneSize.height
            } else {
                contentHeight += pieChartSize.height
                
                if let doneStatusNode = self.doneStatusNode {
                    self.doneStatusNode = nil
                    doneStatusNode.removeFromSupernode()
                }
                if let doneStatusCircle = self.doneStatusCircle {
                    self.doneStatusCircle = nil
                    doneStatusCircle.removeFromSuperlayer()
                }
            }
            
            contentHeight += 23.0
            
            let headerText: String
            if listCategories.isEmpty {
                headerText = environment.strings.StorageManagement_TitleCleared
            } else if let peer = component.peer {
                if peer.id == component.context.account.peerId {
                    headerText = environment.strings.DialogList_SavedMessages
                } else {
                    headerText = peer.displayTitle(strings: environment.strings, displayOrder: .firstLast)
                }
            } else {
                headerText = environment.strings.StorageManagement_Title
            }
            let headerViewSize = self.headerView.update(
                transition: transition,
                component: AnyComponent(Text(text: headerText, font: Font.semibold(20.0), color: environment.theme.list.itemPrimaryTextColor)),
                environment: {},
                containerSize: CGSize(width: floor((availableSize.width - navigationRightButtonMaxWidth * 2.0) / 0.8), height: 100.0)
            )
            let headerViewFrame = CGRect(origin: CGPoint(x: floor(bandCenterX - headerViewSize.width / 2.0), y: contentHeight), size: headerViewSize)
            if let headerComponentView = self.headerView.view {
                if headerComponentView.superview == nil {
                    headerComponentView.accessibilityTraits = .header
                    self.headerOffsetContainer.addSubview(headerComponentView)
                }
                transition.setPosition(view: headerComponentView, position: headerViewFrame.center)
                transition.setBounds(view: headerComponentView, bounds: CGRect(origin: CGPoint(), size: headerViewFrame.size))
            }
            contentHeight += headerViewSize.height
            
            contentHeight += 6.0
            
            let body = MarkdownAttributeSet(font: Font.regular(13.0), textColor: environment.theme.list.freeTextColor)
            let bold = MarkdownAttributeSet(font: Font.semibold(13.0), textColor: environment.theme.list.freeTextColor)
            
            var usageFraction: Double = 0.0
            let totalUsageText: String
            if listCategories.isEmpty {
                totalUsageText = environment.strings.StorageManagement_DescriptionCleared
            } else if let aggregatedData = self.aggregatedData {
                let denominator: Double
                if component.peer != nil {
                    denominator = Double(aggregatedData.stats.totalStats.categories.values.reduce(Int64(0)) { StorageUsagePresentation.addBytes($0, $1.size) })
                } else if aggregatedData.stats.deviceAvailableSpace > 0 || aggregatedData.stats.deviceFreeSpace > 0 {
                    denominator = Double(totalStatsSize) + Double(max(0, aggregatedData.stats.deviceFreeSpace))
                } else {
                    denominator = 0.0
                }
                if denominator > 0 && totalStatsSize > 0 {
                    usageFraction = min(1.0, Double(totalStatsSize) / denominator)
                    let number = StorageUsagePresentation.percentageNumber(usageFraction, decimalSeparator: environment.dateTimeFormat.decimalSeparator)
                    totalUsageText = component.peer != nil ? environment.strings.StorageManagement_DescriptionChatUsage(number).string : environment.strings.StorageManagement_DescriptionAppUsage(number).string
                } else {
                    totalUsageText = " "
                }
            } else {
                totalUsageText = " "
            }
            let headerDescriptionSize = self.headerDescriptionView.update(
                transition: transition,
                component: AnyComponent(MultilineTextComponent(text: .markdown(text: totalUsageText, attributes: MarkdownAttributes(
                    body: body,
                    bold: bold,
                    link: body,
                    linkAttribute: { _ in nil }
                )), horizontalAlignment: .center, maximumNumberOfLines: 0)),
                environment: {},
                containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset - 15.0 * 2.0, height: 10000.0)
            )
            let headerDescriptionFrame = CGRect(origin: CGPoint(x: floor(bandCenterX - headerDescriptionSize.width / 2.0), y: contentHeight), size: headerDescriptionSize)
            if let headerDescriptionComponentView = self.headerDescriptionView.view {
                if headerDescriptionComponentView.superview == nil {
                    self.scrollContainerView.addSubview(headerDescriptionComponentView)
                }
                transition.setFrame(view: headerDescriptionComponentView, frame: headerDescriptionFrame)
            }
            contentHeight += headerDescriptionSize.height
            contentHeight += 8.0
            
            let headerProgressWidth: CGFloat = min(200.0, availableSize.width - sideInset - rightSideInset)
            let headerProgressFrame = CGRect(origin: CGPoint(x: floor(bandCenterX - headerProgressWidth / 2.0), y: contentHeight), size: CGSize(width: headerProgressWidth, height: 4.0))
            transition.setFrame(layer: self.headerProgressBackgroundLayer, frame: headerProgressFrame)
            transition.setCornerRadius(layer: self.headerProgressBackgroundLayer, cornerRadius: headerProgressFrame.height * 0.5)
            self.headerProgressBackgroundLayer.backgroundColor = environment.theme.list.itemAccentColor.withMultipliedAlpha(0.2).cgColor
            
            let headerProgress: CGFloat = usageFraction
            transition.setFrame(layer: self.headerProgressForegroundLayer, frame: CGRect(origin: headerProgressFrame.origin, size: CGSize(width: max(headerProgressFrame.height, floorToScreenPixels(headerProgress * headerProgressFrame.width)), height: headerProgressFrame.height)))
            transition.setCornerRadius(layer: self.headerProgressForegroundLayer, cornerRadius: headerProgressFrame.height * 0.5)
            self.headerProgressForegroundLayer.backgroundColor = environment.theme.list.itemAccentColor.cgColor
            contentHeight += 4.0
            
            transition.setAlpha(layer: self.headerProgressBackgroundLayer, alpha: listCategories.isEmpty ? 0.0 : 1.0)
            transition.setAlpha(layer: self.headerProgressForegroundLayer, alpha: listCategories.isEmpty ? 0.0 : 1.0)
            
            contentHeight += 24.0
            
            if let peer = component.peer {
                let avatarSize = CGSize(width: 72.0, height: 72.0)
                let avatarFrame: CGRect = CGRect(origin: CGPoint(x: pieChartFrame.minX + floor((pieChartFrame.width - avatarSize.width) / 2.0), y: pieChartFrame.minY + floor((pieChartFrame.height - avatarSize.height) / 2.0)), size: avatarSize)
                
                let chartAvatarNode: AvatarNode
                if let current = self.chartAvatarNode {
                    chartAvatarNode = current
                    transition.setFrame(view: chartAvatarNode.view, frame: avatarFrame)
                } else {
                    chartAvatarNode = AvatarNode(font: avatarPlaceholderFont(size: 17.0))
                    self.chartAvatarNode = chartAvatarNode
                    self.headerOffsetContainer.addSubview(chartAvatarNode.view)
                    chartAvatarNode.frame = avatarFrame
                    
                    if peer.id == component.context.account.peerId {
                        chartAvatarNode.setPeer(context: component.context, theme: environment.theme, peer: peer, overrideImage: .savedMessagesIcon, displayDimensions: avatarSize)
                    } else {
                        chartAvatarNode.setPeer(context: component.context, theme: environment.theme, peer: peer, displayDimensions: avatarSize)
                    }
                }
            } else {
                let sizeText = dataSizeString(Int(totalSelectedCategorySize), forceDecimal: true, formatting: DataSizeStringFormatting(strings: environment.strings, decimalSeparator: environment.dateTimeFormat.decimalSeparator))
                
                var animatedTextItems: [AnimatedTextComponent.Item] = []
                var remainingSizeText = sizeText
                if let separator = remainingSizeText.range(of: environment.dateTimeFormat.decimalSeparator) {
                    animatedTextItems.append(AnimatedTextComponent.Item(id: "n-full", content: .text(String(remainingSizeText[..<separator.lowerBound]))))
                    animatedTextItems.append(AnimatedTextComponent.Item(id: "dot", content: .text(environment.dateTimeFormat.decimalSeparator)))
                    remainingSizeText = String(remainingSizeText[separator.upperBound...])
                }
                if let index = remainingSizeText.firstIndex(of: " ") {
                    animatedTextItems.append(AnimatedTextComponent.Item(id: "n-fract", content: .text(String(remainingSizeText[remainingSizeText.startIndex ..< index]))))
                    remainingSizeText = String(remainingSizeText[index...])
                }
                if !remainingSizeText.isEmpty {
                    animatedTextItems.append(AnimatedTextComponent.Item(id: "rest", isUnbreakable: true, content: .text(remainingSizeText)))
                }
                
                let chartTotalLabelSize = self.chartTotalLabel.update(
                    transition: transition,
                    /*component: AnyComponent(Text(
                        text: dataSizeString(Int(totalSelectedCategorySize), formatting: DataSizeStringFormatting(strings: environment.strings, decimalSeparator: environment.dateTimeFormat.decimalSeparator)),
                        font: Font.with(size: 20.0, design: .round, weight: .bold), color: environment.theme.list.itemPrimaryTextColor
                    )),*/
                    component: AnyComponent(AnimatedTextComponent(
                        font: Font.with(size: 20.0, design: .round, weight: .bold),
                        color: environment.theme.list.itemPrimaryTextColor,
                        items: animatedTextItems
                    )),
                    environment: {},
                    containerSize: CGSize(width: 200.0, height: 200.0)
                )
                if let chartTotalLabelView = self.chartTotalLabel.view {
                    if chartTotalLabelView.superview == nil {
                        self.headerOffsetContainer.addSubview(chartTotalLabelView)
                    }
                    let totalLabelFrame = CGRect(origin: CGPoint(x: pieChartFrame.minX + floor((pieChartFrame.width - chartTotalLabelSize.width) / 2.0), y: pieChartFrame.minY + floor((pieChartFrame.height - chartTotalLabelSize.height) / 2.0)), size: chartTotalLabelSize)
                    transition.setFrame(view: chartTotalLabelView, frame: totalLabelFrame)
                }
            }
            
            if !listCategories.isEmpty {
                self.categoriesView.parentState = state
                let categoriesSize = self.categoriesView.update(
                    transition: transition,
                    component: AnyComponent(StorageCategoriesComponent(
                        theme: environment.theme,
                        strings: environment.strings,
                        decimalSeparator: environment.dateTimeFormat.decimalSeparator,
                        isBusy: self.isBusy,
                        categories: listCategories,
                        isOtherExpanded: self.isOtherCategoryExpanded,
                        selectedBytes: selectedTotal,
                        displayAction: component.peer == nil,
                        toggleCategorySelection: { [weak self] key in
                            guard let self, !self.isBusy, let aggregatedData = self.aggregatedData else {
                                return
                            }
                            let categories: Set<Category> = key == .other ? self.otherCategories.intersection(aggregatedData.existingCategories) : [key]
                            aggregatedData.toggleCategories(categories)
                            self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                        },
                        toggleOtherExpanded: { [weak self] in
                            guard let self, !self.isBusy else {
                                return
                            }
                            
                            self.isOtherCategoryExpanded = !self.isOtherCategoryExpanded
                            self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                        },
                        clearAction: { [weak self] in
                            guard let self, !self.isBusy else {
                                return
                            }
                            self.requestClear(fromCategories: true)
                        }
                    )),
                    environment: {},
                    containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset, height: .greatestFiniteMagnitude)
                )
                if let categoriesComponentView = self.categoriesView.view {
                    if categoriesComponentView.superview == nil {
                        self.scrollContainerView.addSubview(categoriesComponentView)
                    }
                    
                    transition.setFrame(view: categoriesComponentView, frame: CGRect(origin: CGPoint(x: sideInset, y: contentHeight), size: categoriesSize))
                }
                contentHeight += categoriesSize.height
                contentHeight += 8.0
                
                
                let categoriesDescriptionSize = self.categoriesDescriptionView.update(
                    transition: transition,
                    component: AnyComponent(MultilineTextComponent(text: .markdown(text: environment.strings.StorageManagement_SectionsDescription, attributes: MarkdownAttributes(
                        body: body,
                        bold: bold,
                        link: body,
                        linkAttribute: { _ in nil }
                    )), maximumNumberOfLines: 0)),
                    environment: {},
                    containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset - 15.0 * 2.0, height: 10000.0)
                )
                let categoriesDescriptionFrame = CGRect(origin: CGPoint(x: sideInset + 15.0, y: contentHeight), size: categoriesDescriptionSize)
                if let categoriesDescriptionComponentView = self.categoriesDescriptionView.view {
                    if categoriesDescriptionComponentView.superview == nil {
                        self.scrollContainerView.addSubview(categoriesDescriptionComponentView)
                    }
                    transition.setFrame(view: categoriesDescriptionComponentView, frame: categoriesDescriptionFrame)
                }
                contentHeight += categoriesDescriptionSize.height
                contentHeight += 40.0
            } else {
                self.categoriesView.view?.removeFromSuperview()
                self.categoriesDescriptionView.view?.removeFromSuperview()
            }
            
            if component.peer == nil {
                let keepDurationTitleSize = self.keepDurationTitleView.update(
                    transition: transition,
                    component: AnyComponent(MultilineTextComponent(
                        text: .markdown(
                            text: environment.strings.StorageManagement_AutoremoveHeader, attributes: MarkdownAttributes(
                                body: body,
                                bold: bold,
                                link: body,
                                linkAttribute: { _ in nil }
                            )
                        ),
                        maximumNumberOfLines: 0
                    )),
                    environment: {},
                    containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset - 15.0 * 2.0, height: 10000.0)
                )
                let keepDurationTitleFrame = CGRect(origin: CGPoint(x: sideInset + 15.0, y: contentHeight), size: keepDurationTitleSize)
                if let keepDurationTitleComponentView = self.keepDurationTitleView.view {
                    if keepDurationTitleComponentView.superview == nil {
                        keepDurationTitleComponentView.accessibilityTraits = .header
                        self.scrollContainerView.addSubview(keepDurationTitleComponentView)
                    }
                    transition.setFrame(view: keepDurationTitleComponentView, frame: keepDurationTitleFrame)
                }
                contentHeight += keepDurationTitleSize.height
                contentHeight += 8.0
                
                var keepContentHeight: CGFloat = 0.0
                for i in 0 ..< 4 {
                    let item: ComponentView<Empty>
                    if let current = self.keepDurationItems[i] {
                        item = current
                    } else {
                        item = ComponentView<Empty>()
                        self.keepDurationItems[i] = item
                    }
                    
                    let mappedCategory: CacheStorageSettings.PeerStorageCategory
                    
                    let icon: UIImage?
                    let title: String
                    switch i {
                    case 0:
                        icon = PresentationResourcesSettings.privateChats
                        title = environment.strings.Notifications_PrivateChats
                        mappedCategory = .privateChats
                    case 1:
                        icon = PresentationResourcesSettings.groups
                        title = environment.strings.Notifications_GroupChats
                        mappedCategory = .groups
                    case 3:
                        icon = PresentationResourcesSettings.stories
                        title = environment.strings.Notifications_Stories
                        mappedCategory = .stories
                    default:
                        icon = PresentationResourcesSettings.channels
                        title = environment.strings.Notifications_Channels
                        mappedCategory = .channels
                    }
                    
                    let value = self.cacheSettings?.categoryStorageTimeout[mappedCategory] ?? Int32.max
                    let optionText: String
                    if value == Int32.max {
                        optionText = environment.strings.ClearCache_Never
                    } else {
                        optionText = timeIntervalString(strings: environment.strings, value: value)
                    }
                    
                    var subtitle: String?
                    if mappedCategory != .stories {
                        if let cacheSettingsExceptionCount = self.cacheSettingsExceptionCount, let categoryCount = cacheSettingsExceptionCount[mappedCategory] {
                            subtitle = environment.strings.CacheEvictionMenu_CategoryExceptions(Int32(categoryCount))
                        }
                    }
                    
                    let itemSize = item.update(
                        transition: transition,
                        component: AnyComponent(StoragePeerTypeItemComponent(
                            theme: environment.theme,
                            icon: icon!,
                            title: title,
                            subtitle: subtitle,
                            value: optionText,
                            hasNext: i != 4 - 1,
                            action: { [weak self] sourceView in
                                guard let self else {
                                    return
                                }
                                self.openKeepMediaCategory(mappedCategory: mappedCategory, sourceView: sourceView)
                            }
                        )),
                        environment: {},
                        containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset, height: 10000.0)
                    )
                    let itemFrame = CGRect(origin: CGPoint(x: 0.0, y: keepContentHeight), size: itemSize)
                    if let itemView = item.view {
                        if itemView.superview == nil {
                            self.keepDurationSectionContainerView.addSubview(itemView)
                        }
                        transition.setFrame(view: itemView, frame: itemFrame)
                    }
                    keepContentHeight += itemSize.height
                }
                self.keepDurationSectionContainerView.backgroundColor = environment.theme.list.itemBlocksBackgroundColor
                transition.setFrame(view: self.keepDurationSectionContainerView, frame: CGRect(origin: CGPoint(x: sideInset, y: contentHeight), size: CGSize(width: availableSize.width - sideInset - rightSideInset, height: keepContentHeight)))
                contentHeight += keepContentHeight
                contentHeight += 8.0
                
                let keepDurationDescriptionSize = self.keepDurationDescriptionView.update(
                    transition: transition,
                    component: AnyComponent(MultilineTextComponent(
                        text: .markdown(
                            text: environment.strings.StorageManagement_AutoremoveDescription, attributes: MarkdownAttributes(
                                body: body,
                                bold: bold,
                                link: body,
                                linkAttribute: { _ in nil }
                            )
                        ),
                        maximumNumberOfLines: 0
                    )),
                    environment: {},
                    containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset - 15.0 * 2.0, height: 10000.0)
                )
                let keepDurationDescriptionFrame = CGRect(origin: CGPoint(x: sideInset + 15.0, y: contentHeight), size: keepDurationDescriptionSize)
                if let keepDurationDescriptionComponentView = self.keepDurationDescriptionView.view {
                    if keepDurationDescriptionComponentView.superview == nil {
                        self.scrollContainerView.addSubview(keepDurationDescriptionComponentView)
                    }
                    transition.setFrame(view: keepDurationDescriptionComponentView, frame: keepDurationDescriptionFrame)
                }
                contentHeight += keepDurationDescriptionSize.height
                contentHeight += 40.0
                
                let keepSizeTitleSize = self.keepSizeTitleView.update(
                    transition: transition,
                    component: AnyComponent(MultilineTextComponent(
                        text: .markdown(
                            text: environment.strings.Cache_MaximumCacheSize.uppercased(), attributes: MarkdownAttributes(
                                body: body,
                                bold: bold,
                                link: body,
                                linkAttribute: { _ in nil }
                            )
                        ),
                        maximumNumberOfLines: 0
                    )),
                    environment: {},
                    containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset - 15.0 * 2.0, height: 10000.0)
                )
                let keepSizeTitleFrame = CGRect(origin: CGPoint(x: sideInset + 15.0, y: contentHeight), size: keepSizeTitleSize)
                if let keepSizeTitleComponentView = self.keepSizeTitleView.view {
                    if keepSizeTitleComponentView.superview == nil {
                        keepSizeTitleComponentView.accessibilityTraits = .header
                        self.scrollContainerView.addSubview(keepSizeTitleComponentView)
                    }
                    transition.setFrame(view: keepSizeTitleComponentView, frame: keepSizeTitleFrame)
                }
                contentHeight += keepSizeTitleSize.height
                contentHeight += 8.0
                
                let keepSizeSize = self.keepSizeView.update(
                    transition: transition,
                    component: AnyComponent(StorageKeepSizeComponent(
                        theme: environment.theme,
                        strings: environment.strings,
                        value: cacheSettings?.defaultCacheStorageLimitGigabytes ?? 16,
                        updateValue: { [weak self] value in
                            guard let self, let component = self.component else {
                                return
                            }
                            let value = max(5, value)
                            let _ = updateCacheStorageSettingsInteractively(accountManager: component.context.sharedContext.accountManager, { current in
                                var current = current
                                current.defaultCacheStorageLimitGigabytes = value
                                return current
                            }).start()
                        }
                    )),
                    environment: {},
                    containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset, height: 10000.0)
                )
                let keepSizeFrame = CGRect(origin: CGPoint(x: sideInset, y: contentHeight), size: keepSizeSize)
                if let keepSizeComponentView = self.keepSizeView.view {
                    if keepSizeComponentView.superview == nil {
                        self.scrollContainerView.addSubview(keepSizeComponentView)
                    }
                    transition.setFrame(view: keepSizeComponentView, frame: keepSizeFrame)
                }
                contentHeight += keepSizeSize.height
                contentHeight += 8.0
                
                let keepSizeDescriptionSize = self.keepSizeDescriptionView.update(
                    transition: transition,
                    component: AnyComponent(MultilineTextComponent(
                        text: .markdown(
                            text: environment.strings.StorageManagement_AutoremoveSpaceDescription, attributes: MarkdownAttributes(
                                body: body,
                                bold: bold,
                                link: body,
                                linkAttribute: { _ in nil }
                            )
                        ),
                        maximumNumberOfLines: 0
                    )),
                    environment: {},
                    containerSize: CGSize(width: availableSize.width - sideInset - rightSideInset - 15.0 * 2.0, height: 10000.0)
                )
                let keepSizeDescriptionFrame = CGRect(origin: CGPoint(x: sideInset + 15.0, y: contentHeight), size: keepSizeDescriptionSize)
                if let keepSizeDescriptionComponentView = self.keepSizeDescriptionView.view {
                    if keepSizeDescriptionComponentView.superview == nil {
                        self.scrollContainerView.addSubview(keepSizeDescriptionComponentView)
                    }
                    transition.setFrame(view: keepSizeDescriptionComponentView, frame: keepSizeDescriptionFrame)
                }
                contentHeight += keepSizeDescriptionSize.height
                contentHeight += 40.0
            }
            
            var panelItems: [StorageUsagePanelContainerComponent.Item] = []
            if let aggregatedData = self.aggregatedData, let peerItems = aggregatedData.peerItems, !peerItems.items.isEmpty, !listCategories.isEmpty {
                panelItems.append(StorageUsagePanelContainerComponent.Item(
                    id: "peers",
                    title: environment.strings.StorageManagement_TabChats,
                    panel: AnyComponent(StoragePeerListPanelComponent(
                        context: component.context,
                        items: peerItems,
                        selectionState: aggregatedData.isSelectingPeers ? aggregatedData.selectionState : nil,
                        peerAction: { [weak self] peer in
                            guard let self, let aggregatedData = self.aggregatedData else {
                                return
                            }
                            if aggregatedData.isSelectingPeers {
                                aggregatedData.togglePeerSelection(id: peer.id)
                                
                                self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                            } else {
                                self.openPeer(peer: peer)
                            }
                        },
                        contextAction: { [weak self] peer, sourceView, gesture in
                            guard let self, let component = self.component else {
                                return
                            }
                            
                            let presentationData = component.context.sharedContext.currentPresentationData.with { $0 }
                            
                            var itemList: [ContextMenuItem] = []
                            itemList.append(.action(ContextMenuActionItem(
                                text: presentationData.strings.StorageManagement_PeerShowDetails,
                                icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Info"), color: theme.contextMenu.primaryColor) },
                                action: { [weak self] c, _ in
                                    c?.dismiss(completion: { [weak self] in
                                        guard let self else {
                                            return
                                        }
                                        self.openPeer(peer: peer)
                                    })
                                })
                            ))
                            itemList.append(.action(ContextMenuActionItem(
                                text: presentationData.strings.StorageManagement_PeerOpenProfile,
                                icon: { theme in
                                    if case .user = peer {
                                        return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/User"), color: theme.contextMenu.primaryColor)
                                    } else {
                                        return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Groups"), color: theme.contextMenu.primaryColor)
                                    }
                                },
                                action: { [weak self] c, _ in
                                    c?.dismiss(completion: { [weak self] in
                                        guard let self, let component = self.component, let controller = self.controller?() else {
                                            return
                                        }
                                        component.context.sharedContext.pushPeerInfoController(context: component.context, peer: peer, source: controller, push: { [weak controller] peerInfoController in
                                            controller?.push(peerInfoController)
                                        })
                                    })
                                })
                            ))
                            itemList.append(.action(ContextMenuActionItem(
                                text: presentationData.strings.StorageManagement_ContextSelect,
                                icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Select"), color: theme.contextMenu.primaryColor) },
                                action: { [weak self] c, _ in
                                    c?.dismiss(completion: {
                                    })
                                    
                                    guard let self, let aggregatedData = self.aggregatedData else {
                                        return
                                    }
                                    aggregatedData.togglePeerSelection(id: peer.id)
                                    self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                                })
                            ))
                            let items = ContextController.Items(content: .list(itemList))
                            
                            let controller = makeContextController(
                                presentationData: presentationData,
                                source: .extracted(StorageUsageListContextExtractedContentSource(contentView: sourceView)), items: .single(items), recognizer: nil, gesture: gesture)
                            
                            self.controller?()?.forEachController({ controller in
                                if let controller = controller as? UndoOverlayController {
                                    controller.dismiss()
                                }
                                return true
                            })
                            self.controller?()?.presentInGlobalOverlay(controller)
                        }
                    ))
                ))
            }
            if let aggregatedData = self.aggregatedData, let imageItems = aggregatedData.imageItems, !imageItems.items.isEmpty, !listCategories.isEmpty {
                panelItems.append(StorageUsagePanelContainerComponent.Item(
                    id: "images",
                    title: environment.strings.StorageManagement_TabMedia,
                    panel: AnyComponent(StorageMediaGridPanelComponent(
                        context: component.context,
                        items: aggregatedData.imageItems,
                        selectionState: aggregatedData.selectionState,
                        action: { [weak self] messageId in
                            guard let self, let aggregatedData = self.aggregatedData else {
                                return
                            }
                            guard let _ = aggregatedData.messages[messageId] else {
                                return
                            }
                            aggregatedData.toggleMessageSelection(id: messageId)
                            self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                        },
                        contextAction: { [weak self] messageId, containerView, sourceRect, gesture in
                            guard let self else {
                                return
                            }
                            self.messageGaleryContextAction(messageId: messageId, sourceView: containerView, sourceRect: sourceRect, gesture: gesture)
                        }
                    ))
                ))
            }
            if let aggregatedData = self.aggregatedData, let fileItems = aggregatedData.fileItems, !fileItems.items.isEmpty, !listCategories.isEmpty {
                panelItems.append(StorageUsagePanelContainerComponent.Item(
                    id: "files",
                    title: environment.strings.StorageManagement_TabFiles,
                    panel: AnyComponent(StorageFileListPanelComponent(
                        context: component.context,
                        items: fileItems,
                        selectionState: aggregatedData.selectionState,
                        action: { [weak self] messageId in
                            guard let self, let aggregatedData = self.aggregatedData else {
                                return
                            }
                            guard let _ = aggregatedData.messages[messageId] else {
                                return
                            }
                            aggregatedData.toggleMessageSelection(id: messageId)
                            self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                        },
                        contextAction: { [weak self] messageId, containerView, gesture in
                            guard let self else {
                                return
                            }
                            self.messageContextAction(messageId: messageId, sourceView: containerView, gesture: gesture)
                        }
                    ))
                ))
            }
            if let aggregatedData = self.aggregatedData, let musicItems = aggregatedData.musicItems, !musicItems.items.isEmpty, !listCategories.isEmpty {
                panelItems.append(StorageUsagePanelContainerComponent.Item(
                    id: "music",
                    title: environment.strings.StorageManagement_TabMusic,
                    panel: AnyComponent(StorageFileListPanelComponent(
                        context: component.context,
                        items: musicItems,
                        selectionState: aggregatedData.selectionState,
                        action: { [weak self] messageId in
                            guard let self, let aggregatedData = self.aggregatedData else {
                                return
                            }
                            guard let _ = aggregatedData.messages[messageId] else {
                                return
                            }
                            aggregatedData.toggleMessageSelection(id: messageId)
                            self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                        },
                        contextAction: { [weak self] messageId, containerView, gesture in
                            guard let self else {
                                return
                            }
                            self.messageContextAction(messageId: messageId, sourceView: containerView, gesture: gesture)
                        }
                    ))
                ))
            }
            
            if !panelItems.isEmpty {
                let panelContainerSize = self.panelContainer.update(
                    transition: transition,
                    component: AnyComponent(StorageUsagePanelContainerComponent(
                        theme: environment.theme,
                        strings: environment.strings,
                        dateTimeFormat: environment.dateTimeFormat,
                        insets: UIEdgeInsets(top: environment.navigationHeight, left: environment.safeInsets.left, bottom: bottomInset, right: environment.safeInsets.right),
                        items: panelItems,
                        currentPanelUpdated: { [weak self] id, transition in
                            guard let self else {
                                return
                            }
                            self.currentSelectedPanelId = id
                            self.state?.updated(transition: transition)
                        }
                    )),
                    environment: {
                        StorageUsagePanelContainerEnvironment(isScrollable: wasLockedAtPanels)
                    },
                    containerSize: CGSize(width: availableSize.width, height: availableSize.height)
                )
                if let panelContainerView = self.panelContainer.view {
                    if panelContainerView.superview == nil {
                        self.scrollContainerView.addSubview(panelContainerView)
                    }
                    transition.setFrame(view: panelContainerView, frame: CGRect(origin: CGPoint(x: 0.0, y: contentHeight - environment.navigationHeight), size: panelContainerSize))
                    if self.topContentOverlayView.superview == nil {
                        self.scrollContainerView.insertSubview(self.topContentOverlayView, belowSubview: panelContainerView)
                    }
                    self.topContentOverlayView.backgroundColor = environment.theme.list.blocksBackgroundColor
                    transition.setFrame(view: self.topContentOverlayView, frame: CGRect(origin: CGPoint(x: 0.0, y: panelContainerView.frame.minY - availableSize.height), size: availableSize))
                }
                contentHeight += panelContainerSize.height - environment.navigationHeight
            } else {
                self.panelContainer.view?.removeFromSuperview()
                self.topContentOverlayView.removeFromSuperview()
            }
            
            self.ignoreScrolling = true
            
            let contentOffset = self.scrollView.bounds.minY
            transition.setPosition(view: self.scrollView, position: CGRect(origin: CGPoint(), size: availableSize).center)
            let contentSize = CGSize(width: availableSize.width, height: contentHeight)
            if self.scrollView.contentSize != contentSize {
                self.scrollView.contentSize = contentSize
            }
            transition.setFrame(view: self.scrollContainerView, frame: CGRect(origin: CGPoint(), size: contentSize))
            
            var scrollViewBounds = self.scrollView.bounds
            scrollViewBounds.size = availableSize
            if wasLockedAtPanels, let panelContainerView = self.panelContainer.view {
                scrollViewBounds.origin.y = panelContainerView.frame.minY
            }
            transition.setBounds(view: self.scrollView, bounds: scrollViewBounds)
            
            if !wasLockedAtPanels && !transition.animation.isImmediate && self.scrollView.bounds.minY != contentOffset {
                let deltaOffset = self.scrollView.bounds.minY - contentOffset
                transition.animateBoundsOrigin(view: self.scrollView, from: CGPoint(x: 0.0, y: -deltaOffset), to: CGPoint(), additive: true)
            }
            
            self.ignoreScrolling = false
            
            self.updateScrolling(transition: transition)
            
            if let activeClear = self.activeClear {
                let clearingNode: StorageUsageClearProgressOverlayNode
                var animateIn = false
                if let current = self.clearingNode {
                    clearingNode = current
                } else {
                    animateIn = true
                    clearingNode = StorageUsageClearProgressOverlayNode(presentationData: component.context.sharedContext.currentPresentationData.with { $0 })
                    self.clearingNode = clearingNode
                    self.addSubnode(clearingNode)
                    self.clearingDisplayTimestamp = CACurrentMediaTime()
                }
                
                let clearingSize = CGSize(width: availableSize.width, height: availableSize.height)
                clearingNode.frame = CGRect(origin: CGPoint(x: floor((availableSize.width - clearingSize.width) / 2.0), y: floor((availableSize.height - clearingSize.height) / 2.0)), size: clearingSize)
                clearingNode.setAnimationVisible(self.showClearEffects)
                clearingNode.setProgress(activeClear.percent)
                clearingNode.updateLayout(size: clearingSize, bottomInset: environment.safeInsets.bottom, transition: .immediate)
                
                if animateIn {
                    clearingNode.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.25, delay: 0.4)
                }
            } else {
                if let clearingNode = self.clearingNode {
                    clearingNode.setAnimationVisible(false)
                    self.clearingNode = nil
                    
                    clearingNode.view.isUserInteractionEnabled = false
                    let elapsed = CACurrentMediaTime() - (self.clearingDisplayTimestamp ?? 0)
                    self.clearingDisplayTimestamp = nil
                    if elapsed < 0.4 || !environment.isVisible {
                        clearingNode.removeFromSupernode()
                    } else {
                        let alpha = CGFloat(clearingNode.layer.presentation()?.opacity ?? 1.0)
                        clearingNode.layer.animateAlpha(from: alpha, to: 0.0, duration: 0.2, removeOnCompletion: false, completion: { [weak clearingNode] _ in
                            clearingNode?.removeFromSupernode()
                        })
                    }
                }
            }
            
            return availableSize
        }
        
        private func reportClearFinished(statsUpdated: Bool) {
            guard let component = self.component, let controller = self.controller?() else { return }
            let data = component.context.sharedContext.currentPresentationData.with { $0 }
            let russian = data.strings.baseLanguageCode.prefix { $0 != "-" && $0 != "_" }.lowercased() == "ru"
            let text = StorageClearProgress.notice(russian: russian, statsUpdated: statsUpdated)
            controller.present(UndoOverlayController(presentationData: data, content: .info(title: nil, text: text, timeout: nil, customUndoText: nil), elevatedLayout: false, action: { _ in return false }), in: .current)
        }

        private func reloadStats(firstTime: Bool, completion: @escaping (StorageUsageStats?) -> Void) {
            guard let component = self.component else {
                completion(nil)
                return
            }

            self.reloading = true
            self.statsDisposable?.dispose()
            self.messagesDisposable?.dispose()
            let peerId = component.peer?.id
            let owner = ObjectIdentifier(component.context)
            // deliverOn queues next and completion separately. A concurrent queue can
            // finish the stream while its only value is still being transformed.
            let worker = Queue(name: "StorageUsageScreen.reloadStats")
            self.statsDisposable = (component.context.engine.resources.collectStorageUsageStats()
            |> take(1)
            |> deliverOn(worker)
            |> map { stats -> AggregatedData in
                var peerItems: [StoragePeerListPanelComponent.Item] = []
                if peerId == nil {
                    peerItems = stats.peers.values.map { item in
                        let size = item.stats.categories.values.reduce(Int64(0)) { StorageUsagePresentation.addBytes($0, $1.size) }
                        return StoragePeerListPanelComponent.Item(peer: item.peer, size: size)
                    }
                    peerItems.sort { $0.size == $1.size ? $0.peer.id < $1.peer.id : $0.size > $1.size }
                }
                return AggregatedData(
                    peerId: peerId,
                    stats: stats,
                    messages: [:],
                    peerItems: StoragePeerListPanelComponent.Items(items: peerItems),
                    imageItems: nil,
                    fileItems: nil,
                    musicItems: nil
                )
            }
            |> deliverOnMainQueue).start(next: { [weak self] initialAggregatedData in
                guard let self, let component = self.component, component.peer?.id == peerId, ObjectIdentifier(component.context) == owner else {
                    self?.reloading = false
                    completion(nil)
                    return
                }

                let stats = initialAggregatedData.stats
                let peerItems = initialAggregatedData.peerItems
                let contextStats = initialAggregatedData.contextStats
                
                if firstTime {
                    self.aggregatedData = initialAggregatedData
                    
                    self.state?.updated(transition: ComponentTransition(animation: .none).withUserData(AnimationHint(value: .firstStatsUpdate)))
                    self.component?.ready.set(.single(true))
                }
                
                // Constructing the native signal unwraps the entire previous message map.
                // Keep that work off main, without retaining the view during the transaction.
                let resources = component.context.engine.resources
                let existing = self.aggregatedData?.messages ?? [:]
                self.messagesDisposable = (deferred {
                    resources.renderStorageUsageStatsMessages(stats: contextStats, categories: [.files, .photos, .videos, .music], existingMessages: existing)
                }
                |> runOn(worker)
                |> take(1)
                |> deliverOn(worker)
                |> map { messages -> AggregatedData in
                    var imageItems: [StorageMediaGridPanelComponent.Item] = []
                    var fileItems: [StorageFileListPanelComponent.Item] = []
                    var musicItems: [StorageFileListPanelComponent.Item] = []

                    // TelegramCore already selected the renderable messages. Look up
                    // their sizes, preserving video precedence for a shared media id.
                    let photos = contextStats.categories[.photos]?.messages
                    let videos = contextStats.categories[.videos]?.messages
                    let files = contextStats.categories[.files]?.messages
                    let music = contextStats.categories[.music]?.messages
                    for (id, message) in messages {
                        if let size = videos?[id] ?? photos?[id], size > 0,
                           message.media.contains(where: { $0 is TelegramMediaImage || ($0 as? TelegramMediaFile)?.isVideo == true }) {
                            imageItems.append(StorageMediaGridPanelComponent.Item(message: message, size: size))
                        }
                        if let size = files?[id], size > 0,
                           message.media.contains(where: { media in
                               guard let file = media as? TelegramMediaFile else { return false }
                               return !file.isSticker && !file.isCustomEmoji
                           }) {
                            fileItems.append(StorageFileListPanelComponent.Item(message: message, size: size))
                        }
                        if let size = music?[id], size > 0, message.media.contains(where: { $0 is TelegramMediaFile }) {
                            musicItems.append(StorageFileListPanelComponent.Item(message: message, size: size))
                        }
                    }
                    imageItems.sort { $0.size == $1.size ? $0.message.id < $1.message.id : $0.size > $1.size }
                    fileItems.sort { $0.size == $1.size ? $0.message.id < $1.message.id : $0.size > $1.size }
                    musicItems.sort { $0.size == $1.size ? $0.message.id < $1.message.id : $0.size > $1.size }

                    return AggregatedData(
                        peerId: peerId,
                        stats: stats,
                        messages: messages,
                        peerItems: peerItems,
                        imageItems: StorageMediaGridPanelComponent.Items(items: imageItems),
                        fileItems: StorageFileListPanelComponent.Items(items: fileItems),
                        musicItems: StorageFileListPanelComponent.Items(items: musicItems)
                    )
                }
                |> deliverOnMainQueue).start(next: { [weak self] result in
                    guard let self, let component = self.component, component.peer?.id == peerId, ObjectIdentifier(component.context) == owner else {
                        self?.reloading = false
                        completion(nil)
                        return
                    }

                    if !firstTime, component.peer != nil, let controller = self.controller?() as? StorageUsageScreen, let childCompleted = controller.childCompleted {
                        if contextStats.categories.values.allSatisfy({ $0.size == 0 }) {
                            childCompleted({ [weak self] in
                                self?.reloading = false
                                completion(contextStats)
                                self?.controller?()?.dismiss(animated: true)
                            })
                            return
                        }
                        childCompleted({})
                    }

                    self.aggregatedData = result
                    self.reloading = false
                    completion(contextStats)
                    
                    if !firstTime {
                        self.state?.updated(transition: ComponentTransition(animation: .none).withUserData(AnimationHint(value: .clearedItems)))
                    } else {
                        self.state?.updated(transition: ComponentTransition(animation: .none))
                    }

                })
            })
        }
        
        private func openPeer(peer: EnginePeer) {
            guard !self.isBusy, let component = self.component else {
                return
            }
            guard let controller = self.controller?() else {
                return
            }
            
            let childController = StorageUsageScreen(context: component.context, makeStorageUsageExceptionsScreen: component.makeStorageUsageExceptionsScreen, peer: peer)
            childController.childCompleted = { [weak self] completed in
                guard let self else {
                    completed()
                    return
                }
                self.reloadStats(firstTime: false, completion: { _ in completed() })
            }
            controller.push(childController)
        }
        
        private func messageGaleryContextAction(messageId: EngineMessage.Id, sourceView: UIView, sourceRect: CGRect, gesture: ContextGesture?) {
            guard let component = self.component, let aggregatedData = self.aggregatedData, let message = aggregatedData.messages[messageId] else {
                gesture?.cancel()
                return
            }
            
            let _ = (chatMediaListPreviewControllerData(
                context: component.context,
                chatLocation: .peer(id: message.id.peerId),
                chatFilterTag: nil,
                chatLocationContextHolder: nil,
                message: message._asMessage(),
                standalone: true,
                reverseMessageGalleryOrder: false,
                navigationController: self.controller?()?.navigationController as? NavigationController
            )
            |> deliverOnMainQueue).start(next: { [weak self] previewData in
                guard let self, let component = self.component, let previewData else {
                    gesture?.cancel()
                    return
                }
                
                let context = component.context
                let presentationData = context.sharedContext.currentPresentationData.with { $0 }
                let strings = presentationData.strings
                
                var items: [ContextMenuItem] = []
                
                var openTitle: String = presentationData.strings.StorageManagement_OpenPhoto
                for media in message.media {
                    if let _ = media as? TelegramMediaImage {
                        openTitle = presentationData.strings.StorageManagement_OpenPhoto
                    } else if let file = media as? TelegramMediaFile {
                        if file.isVideo {
                            openTitle = presentationData.strings.StorageManagement_OpenVideo
                        } else {
                            openTitle = presentationData.strings.StorageManagement_OpenFile
                        }
                    }
                }
                
                items.append(.action(ContextMenuActionItem(
                    text: openTitle,
                    icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Expand"), color: theme.contextMenu.primaryColor) },
                    action: { [weak self] c, _ in
                        c?.dismiss(completion: { [weak self] in
                            guard let self else {
                                return
                            }
                            self.openMessage(message: message)
                        })
                    })
                ))
                
                items.append(.action(ContextMenuActionItem(text: strings.SharedMedia_ViewInChat, icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/GoToMessage"), color: theme.contextMenu.primaryColor) }, action: { [weak self] c, f in
                    c?.dismiss(completion: { [weak self] in
                        guard let self, let component = self.component, let controller = self.controller?(), let navigationController = controller.navigationController as? NavigationController else {
                            return
                        }
                        guard let peer = message.peers[message.id.peerId].flatMap(EnginePeer.init) else {
                            return
                        }
                        
                        var chatLocation: NavigateToChatControllerParams.Location = .peer(peer)
                        if case let .channel(channel) = peer, channel.isForumOrMonoForum, let threadId = message.threadId {
                            chatLocation = .replyThread(ChatReplyThreadMessage(peerId: peer.id, threadId: threadId, channelMessageId: nil, isChannelPost: false, isForumPost: true, isMonoforumPost: false, maxMessage: nil, maxReadIncomingMessageId: nil, maxReadOutgoingMessageId: nil, unreadCount: 0, initialFilledHoles: IndexSet(), initialAnchor: .automatic, isNotAvailable: false))
                        }
                        
                        component.context.sharedContext.navigateToChatController(NavigateToChatControllerParams(
                            navigationController: navigationController,
                            context: component.context,
                            chatLocation: chatLocation,
                            subject: .message(id: .id(message.id), highlight: ChatControllerSubject.MessageHighlight(quote: nil), timecode: nil, setupReply: false),
                            keepStack: .always
                        ))
                    })
                })))
                    
                items.append(.action(ContextMenuActionItem(text: strings.Conversation_ContextMenuSelect, icon: { theme in
                    return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Select"), color: theme.actionSheet.primaryTextColor)
                }, action: { [weak self] c, _ in
                    c?.dismiss(completion: {
                    })
                    
                    guard let self, let aggregatedData = self.aggregatedData else {
                        return
                    }
                    aggregatedData.toggleMessageSelection(id: message.id)
                    self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                })))
                
                switch previewData {
                case let .gallery(gallery):
                    gallery.setHintWillBePresentedInPreviewingContext(true)
                    let contextController = makeContextController(
                        presentationData: presentationData,
                        source: .controller(StorageUsageListContextGalleryContentSourceImpl(
                            controller: gallery,
                            sourceView: sourceView,
                            sourceRect: sourceRect
                        )),
                        items: .single(ContextController.Items(content: .list(items))),
                        gesture: gesture
                    )
                    self.controller?()?.presentInGlobalOverlay(contextController)
                case .instantPage:
                    break
                }
            })
        }
        
        private func messageContextAction(messageId: EngineMessage.Id, sourceView: ContextExtractedContentContainingView, gesture: ContextGesture?) {
            guard let component = self.component, let aggregatedData = self.aggregatedData else {
                return
            }
            guard let message = aggregatedData.messages[messageId] else {
                return
            }
            
            let presentationData = component.context.sharedContext.currentPresentationData.with { $0 }
            
            var openTitle: String = presentationData.strings.Conversation_LinkDialogOpen
            var isAudio: Bool = false
            for media in message.media {
                if let _ = media as? TelegramMediaImage {
                    openTitle = presentationData.strings.StorageManagement_OpenPhoto
                } else if let file = media as? TelegramMediaFile {
                    if file.isVideo {
                        openTitle = presentationData.strings.StorageManagement_OpenVideo
                    } else {
                        openTitle = presentationData.strings.StorageManagement_OpenFile
                    }
                    isAudio = file.isMusic || file.isVoice
                }
            }
            
            var itemList: [ContextMenuItem] = []
            if !isAudio {
                itemList.append(.action(ContextMenuActionItem(
                    text: openTitle,
                    icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Expand"), color: theme.contextMenu.primaryColor) },
                    action: { [weak self] c, _ in
                        c?.dismiss(completion: { [weak self] in
                            guard let self else {
                                return
                            }
                            self.openMessage(message: message)
                        })
                    })
                ))
            }
            
            itemList.append(.action(ContextMenuActionItem(
                text: presentationData.strings.SharedMedia_ViewInChat,
                icon: { theme in
                    return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/GoToMessage"), color: theme.contextMenu.primaryColor)
                },
                action: { [weak self] c, _ in
                    c?.dismiss(completion: { [weak self] in
                        guard let self, let component = self.component, let controller = self.controller?(), let navigationController = controller.navigationController as? NavigationController else {
                            return
                        }
                        guard let peer = message.peers[message.id.peerId].flatMap(EnginePeer.init) else {
                            return
                        }
                        
                        var chatLocation: NavigateToChatControllerParams.Location = .peer(peer)
                        if case let .channel(channel) = peer, channel.isForumOrMonoForum, let threadId = message.threadId {
                            chatLocation = .replyThread(ChatReplyThreadMessage(peerId: peer.id, threadId: threadId, channelMessageId: nil, isChannelPost: false, isForumPost: true, isMonoforumPost: false, maxMessage: nil, maxReadIncomingMessageId: nil, maxReadOutgoingMessageId: nil, unreadCount: 0, initialFilledHoles: IndexSet(), initialAnchor: .automatic, isNotAvailable: false))
                        }
                        
                        component.context.sharedContext.navigateToChatController(NavigateToChatControllerParams(
                            navigationController: navigationController,
                            context: component.context,
                            chatLocation: chatLocation,
                            subject: .message(id: .id(message.id), highlight: ChatControllerSubject.MessageHighlight(quote: nil), timecode: nil, setupReply: false),
                            keepStack: .always
                        ))
                    })
                })
            ))
            itemList.append(.action(ContextMenuActionItem(
                text: aggregatedData.selectionState.selectedMessages.contains(messageId) ? presentationData.strings.StorageManagement_ContextDeselect : presentationData.strings.StorageManagement_ContextSelect,
                icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Select"), color: theme.contextMenu.primaryColor) },
                action: { [weak self] c, _ in
                    c?.dismiss(completion: {
                    })
                    
                    guard let self, let aggregatedData = self.aggregatedData else {
                        return
                    }
                    aggregatedData.toggleMessageSelection(id: message.id)
                    self.state?.updated(transition: ComponentTransition(animation: .curve(duration: 0.4, curve: .spring)))
                })
            ))
            let items = ContextController.Items(content: .list(itemList))
            
            let controller = makeContextController(
                presentationData: presentationData,
                source: .extracted(StorageUsageListContextExtractedContentSource(contentView: sourceView)), items: .single(items), recognizer: nil, gesture: gesture)
            
            self.controller?()?.forEachController({ controller in
                if let controller = controller as? UndoOverlayController {
                    controller.dismiss()
                }
                return true
            })
            self.controller?()?.presentInGlobalOverlay(controller)
        }
        
        private func openMessage(message: EngineMessage) {
            guard let component = self.component else {
                return
            }
            guard let controller = self.controller?(), let navigationController = controller.navigationController as? NavigationController else {
                return
            }
            self.endEditing(true)

            let _ = component.context.sharedContext.openChatMessage(OpenChatMessageParams(
                context: component.context,
                chatLocation: .peer(id: message.id.peerId),
                chatFilterTag: nil,
                chatLocationContextHolder: nil,
                message: message._asMessage(),
                standalone: true,
                reverseMessageGalleryOrder: true,
                navigationController: navigationController,
                dismissInput: { [weak self] in
                    self?.endEditing(true)
                },
                present: { [weak self] c, a, _ in
                    guard let self else {
                        return
                    }
                    self.controller?()?.present(c, in: .window(.root), with: a, blockInteraction: true)
                },
                transitionNode: { [weak self] messageId, media, _ in
                    guard let self else {
                        return nil
                    }
                    
                    if let panelContainerView = self.panelContainer.view as? StorageUsagePanelContainerComponent.View {
                        if let currentPanelView = panelContainerView.currentPanelView as? StorageMediaGridPanelComponent.View {
                            return currentPanelView.transitionNodeForGallery(messageId: messageId, media: EngineMedia(media))
                        }
                    }
                    
                    return nil
                }, addToTransitionSurface: { [weak self] view in
                    guard let self else {
                        return
                    }
                    if let panelContainerView = self.panelContainer.view as? StorageUsagePanelContainerComponent.View {
                        panelContainerView.currentPanelView?.addSubview(view)
                    }
                }, openUrl: { [weak self] url in
                    guard let self else {
                        return
                    }
                    let _ = self
                }, openPeer: { [weak self] peer, navigation in
                    guard let self else {
                        return
                    }
                    let _ = self
                },
                callPeer: { _, _ in
                }, openConferenceCall: { _ in
                },
                enqueueMessage: { _ in
                },
                sendSticker: nil,
                sendEmoji: nil,
                setupTemporaryHiddenMedia: { _, _, _ in },
                chatAvatarHiddenMedia: { _, _ in },
                actionInteraction: GalleryControllerActionInteraction(openUrl: { [weak self] url, concealed, forceExternal in
                    guard let self else {
                        return
                    }
                    let _ = self
                    //strongSelf.openUrl(url: url, concealed: false, external: false)
                }, openUrlIn: { [weak self] url in
                    guard let self else {
                        return
                    }
                    let _ = self
                }, openPeerMention: { [weak self] mention in
                    guard let self else {
                        return
                    }
                    let _ = self
                }, openPeer: { [weak self] peer in
                    guard let self else {
                        return
                    }
                    let _ = self
                }, openHashtag: { [weak self] peerName, hashtag in
                    guard let self else {
                        return
                    }
                    let _ = self
                }, openBotCommand: { _ in
                }, openAd: { _ in
                }, addContact: { _ in
                }, storeMediaPlaybackState: { [weak self] messageId, timestamp, playbackRate in
                    guard let self else {
                        return
                    }
                    let _ = self
                }, editMedia: { _, _, _ in
                }, updateCanReadHistory: { _ in
                }, sendSticker: nil),
                centralItemUpdated: { [weak self] messageId in
                    //let _ = self?.paneContainerNode.requestExpandTabs?()
                    //self?.paneContainerNode.currentPane?.node.ensureMessageIsVisible(id: messageId)
                    
                    guard let self else {
                        return
                    }
                    let _ = self
                }
            ))
        }
        
        private func requestClear(fromCategories: Bool) {
            guard !self.isBusy, self.pendingClear == nil, let component = self.component, let aggregatedData = self.aggregatedData else {
                return
            }
            let context = component.context
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            
            let clearTitle: String
            if let _ = aggregatedData.peerId {
                clearTitle = presentationData.strings.StorageManagement_ClearSelected
            } else {
                if aggregatedData.selectedCategories == aggregatedData.existingCategories, fromCategories {
                    clearTitle = presentationData.strings.StorageManagement_ClearAll
                } else {
                    clearTitle = presentationData.strings.StorageManagement_ClearSelected
                }
            }
            let categories = aggregatedData.clearCategories
            let selection = aggregatedData.selectionState
            let alertController = textAlertController(
                context: context,
                title: presentationData.strings.StorageManagement_ClearConfirmationTitle,
                text: presentationData.strings.StorageManagement_ClearConfirmationText,
                actions: [
                    TextAlertAction(type: .defaultAction, title: clearTitle, action: { [weak self, weak aggregatedData] in
                        guard let self, let aggregatedData, self.aggregatedData === aggregatedData,
                              self.component?.context === context, aggregatedData.clearCategories == categories, aggregatedData.selectionState === selection else {
                            return
                        }
                        self.commitClear(fromCategories: fromCategories)
                    }),
                    TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {})
                ],
                actionLayout: .vertical
            )
            self.pendingClear = alertController
            self.controller?()?.present(alertController, in: .window(.root))
        }
        
        private func commitClear(fromCategories: Bool) {
            guard !self.isBusy, let component = self.component, let aggregatedData = self.aggregatedData,
                  aggregatedData.peerId == component.peer?.id else { return }

            var mappedCategories: [StorageUsageStats.CategoryKey] = []
            for category in aggregatedData.clearCategories {
                switch category {
                case .photos:
                    mappedCategories.append(.photos)
                case .videos:
                    mappedCategories.append(.videos)
                case .files:
                    mappedCategories.append(.files)
                case .music:
                    mappedCategories.append(.music)
                case .other:
                    break
                case .stickers:
                    mappedCategories.append(.stickers)
                case .avatars:
                    mappedCategories.append(.avatars)
                case .misc:
                    mappedCategories.append(.misc)
                case .stories:
                    mappedCategories.append(.stories)
                }
            }

            if aggregatedData.peerId == nil && fromCategories {
                guard mappedCategories.contains(where: { (aggregatedData.contextStats.categories[$0]?.size ?? 0) > 0 }) else { return }
            } else {
                guard aggregatedData.selectedSize > 0 else { return }
            }

            let snapshot = aggregatedData.clearSnapshot()
            let categories = mappedCategories
            let byCategories = snapshot.peerId == nil && fromCategories
            let resources = component.context.engine.resources
            let operation = StorageClearProgress()
            self.activeClear = operation
            self.state?.updated(transition: .immediate)

            // SDK v1 §5.4: "Clear cache" also deletes every message widget's storage, which Storage Usage does not list.
            if MessageWidgetStorageStore.clearsWidgetStorage(chatScoped: aggregatedData.peerId != nil, clearingCategories: fromCategories) {
                let _ = MessageWidgetStorageStore.shared.clearAll(accountPeerId: component.context.account.peerId, writer: MessageWidgetEngineStorageWriter(engine: component.context.engine)).startStandalone()
            }

            if byCategories && mappedCategories.contains(.misc) {
                // Converted media is shared between accounts. Keep the existing
                // independent check for active sends.
                let _ = (component.context.sharedContext.activeAccountContexts
                |> take(1)
                |> mapToSignal { _, accountContexts, _ -> Signal<Int64, NoError> in
                    return chatMediaSendRemoveStaleConvertedMedia(engines: accountContexts.map { $0.1.engine })
                }).startStandalone()
            }

            // After confirmation the operation outlives its progress view,
            // just like StorageBox.remove. Only immutable inputs leave main.
            let clear = Signal<Float, NoError> { subscriber in
                Queue.concurrentDefaultQueue().justDispatch {
                    let request: Signal<Float, NoError>
                    if byCategories {
                        request = resources.clearStorage(peerId: nil, categories: categories, includeMessages: [], excludeMessages: [])
                    } else {
                        let exceptions = snapshot.clearExceptions()
                        if let peerId = snapshot.peerId {
                            request = resources.clearStorage(peerId: peerId, categories: categories, includeMessages: exceptions.include, excludeMessages: exceptions.exclude)
                        } else {
                            request = resources.clearStorage(peerIds: snapshot.selection.selectedPeers, includeMessages: exceptions.include, excludeMessages: exceptions.exclude)
                        }
                    }
                    let _ = request.startStandalone(next: subscriber.putNext, completed: subscriber.putCompletion)
                }
                return EmptyDisposable
            }

            self.clearDisposable.set((clear
            |> map { StorageClearProgress.visiblePercent($0) }
            |> distinctUntilChanged
            |> deliverOnMainQueue).start(next: { [weak self] percent in
                guard let self, self.activeClear === operation, operation.advance(to: percent) else { return }
                self.clearingNode?.setProgress(operation.percent)
            }, completed: { [weak self] in
                guard let self, self.activeClear === operation, operation.finishEngineWork() else { return }
                self.clearingNode?.setProgress(operation.percent)
                self.reloadStats(firstTime: false) { [weak self] updated in
                    guard let self, self.activeClear === operation else { return }
                    let wasForeground = self.clearInForeground
                    self.activeClear = nil
                    if self.screenVisible && self.window != nil && wasForeground {
                        self.reportClearFinished(statsUpdated: updated != nil)
                    }
                }
            }))
        }

        private func openKeepMediaCategory(mappedCategory: CacheStorageSettings.PeerStorageCategory, sourceView: StoragePeerTypeItemComponent.View) {
            guard let component = self.component else {
                return
            }
            let context = component.context
            let makeStorageUsageExceptionsScreen = component.makeStorageUsageExceptionsScreen
            
            let pushControllerImpl: ((ViewController) -> Void)? = { [weak self] c in
                guard let self else {
                    return
                }
                self.controller?()?.push(c)
            }
            let presentInGlobalOverlay: ((ViewController) -> Void)? = { [weak self] c in
                guard let self else {
                    return
                }
                self.controller?()?.presentInGlobalOverlay(c, with: nil)
            }
            
            let accountSpecificSettings: Signal<AccountSpecificCacheStorageSettings, NoError> = context.engine.data.subscribe(
                TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: PreferencesKeys.accountSpecificCacheStorageSettings)
            )
            |> map { preferencesEntry -> AccountSpecificCacheStorageSettings in
                return preferencesEntry?.get(AccountSpecificCacheStorageSettings.self) ?? AccountSpecificCacheStorageSettings.defaultSettings
            }
            |> distinctUntilChanged

            let peerExceptions: Signal<[(peer: EnginePeer, value: Int32)], NoError> = accountSpecificSettings
            |> mapToSignal { accountSpecificSettings -> Signal<[(peer: EnginePeer, value: Int32)], NoError> in
                return context.engine.data.get(
                    EngineDataMap(accountSpecificSettings.peerStorageTimeoutExceptions.map(\.key).map(TelegramEngine.EngineData.Item.Peer.Peer.init(id:)))
                )
                |> map { peers -> [(peer: EnginePeer, value: Int32)] in
                    var result: [(peer: EnginePeer, value: Int32)] = []

                    for item in accountSpecificSettings.peerStorageTimeoutExceptions {
                        guard let peer = peers[item.key] ?? nil else {
                            continue
                        }
                        let peerCategory: CacheStorageSettings.PeerStorageCategory
                        switch peer {
                        case .user, .secretChat:
                            peerCategory = .privateChats
                        case .legacyGroup:
                            peerCategory = .groups
                        case let .channel(channel):
                            if case .group = channel.info {
                                peerCategory = .groups
                            } else {
                                peerCategory = .channels
                            }
                        case .community:
                            continue
                        }

                        if peerCategory != mappedCategory {
                            continue
                        }

                        result.append((peer: peer, value: item.value))
                    }

                    return result.sorted(by: { lhs, rhs in
                        if lhs.value != rhs.value {
                            return lhs.value < rhs.value
                        }
                        return lhs.peer.debugDisplayTitle < rhs.peer.debugDisplayTitle
                    })
                }
            }
            
            let cacheSettings = context.sharedContext.accountManager.sharedData(keys: [SharedDataKeys.cacheStorageSettings])
            |> map { sharedData -> CacheStorageSettings in
                let cacheSettings: CacheStorageSettings
                if let value = sharedData.entries[SharedDataKeys.cacheStorageSettings]?.get(CacheStorageSettings.self) {
                    cacheSettings = value
                } else {
                    cacheSettings = CacheStorageSettings.defaultSettings
                }
                
                return cacheSettings
            }
            
            let _ = (combineLatest(
                cacheSettings |> take(1),
                peerExceptions |> take(1)
            )
            |> deliverOnMainQueue).start(next: { [sourceView] cacheSettings, peerExceptions in
                let currentValue: Int32 = cacheSettings.categoryStorageTimeout[mappedCategory] ?? Int32.max
                
                let applyValue: (Int32) -> Void = { value in
                    let _ = updateCacheStorageSettingsInteractively(accountManager: context.sharedContext.accountManager, { cacheSettings in
                        var cacheSettings = cacheSettings
                        cacheSettings.categoryStorageTimeout[mappedCategory] = value
                        return cacheSettings
                    }).start()
                }
                
                var subItems: [ContextMenuItem] = []
                let presentationData = context.sharedContext.currentPresentationData.with { $0 }
                
                var presetValues: [Int32]
                
                if case .stories = mappedCategory {
                    presetValues = [
                        7 * 24 * 60 * 60,
                        2 * 24 * 60 * 60,
                        1 * 24 * 60 * 60
                    ]
                } else {
                    presetValues = [
                        Int32.max,
                        31 * 24 * 60 * 60,
                        7 * 24 * 60 * 60,
                        1 * 24 * 60 * 60
                    ]
                }
                
                if currentValue != 0 && !presetValues.contains(currentValue) {
                    presetValues.append(currentValue)
                    presetValues.sort(by: >)
                }
                
                for value in presetValues {
                    let optionText: String
                    if value == Int32.max {
                        optionText = presentationData.strings.ClearCache_Never
                    } else {
                        optionText = timeIntervalString(strings: presentationData.strings, value: value)
                    }
                    subItems.append(.action(ContextMenuActionItem(text: optionText, icon: { theme in
                        if currentValue == value {
                            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Check"), color: theme.contextMenu.primaryColor)
                        } else {
                            return UIImage()
                        }
                    }, action: { _, f in
                        applyValue(value)
                        f(.default)
                    })))
                }
                
                subItems.append(.separator)
                
                if mappedCategory != .stories {
                    if peerExceptions.isEmpty {
                        let exceptionsText = presentationData.strings.GroupInfo_Permissions_AddException
                        subItems.append(.action(ContextMenuActionItem(text: exceptionsText, icon: { theme in
                            if case .privateChats = mappedCategory {
                                return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/AddUser"), color: theme.contextMenu.primaryColor)
                            } else {
                                return generateTintedImage(image: UIImage(bundleImageName: "Location/CreateGroupIcon"), color: theme.contextMenu.primaryColor)
                            }
                        }, action: { _, f in
                            f(.default)
                            
                            if let exceptionsController = makeStorageUsageExceptionsScreen(mappedCategory) {
                                pushControllerImpl?(exceptionsController)
                            }
                        })))
                    } else {
                        subItems.append(.custom(MultiplePeerAvatarsContextItem(context: context, peers: peerExceptions.prefix(3).map { $0.peer }, totalCount: peerExceptions.count, action: { c, _ in
                            c.dismiss(completion: {
                                
                            })
                            if let exceptionsController = makeStorageUsageExceptionsScreen(mappedCategory) {
                                pushControllerImpl?(exceptionsController)
                            }
                        }), false))
                    }
                }
                
                if case .separator = subItems.last {
                    subItems.removeLast()
                }
                
                if let sourceLabelView = sourceView.labelView {
                    let items: Signal<ContextController.Items, NoError> = .single(ContextController.Items(content: .list(subItems)))
                    let source: ContextContentSource = .reference(StorageUsageContextReferenceContentSource(sourceView: sourceLabelView))
                    
                    let contextController = makeContextController(
                        presentationData: presentationData,
                        source: source,
                        items: items,
                        gesture: nil
                    )
                    sourceView.setHasAssociatedMenu(true)
                    contextController.dismissed = { [weak sourceView] in
                        sourceView?.setHasAssociatedMenu(false)
                    }
                    presentInGlobalOverlay?(contextController)
                }
            })
        }
    }
    
    func makeView() -> View {
        return View(frame: CGRect())
    }
    
    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<ViewControllerComponentContainer.Environment>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, state: state, environment: environment, transition: transition)
    }
}

public final class StorageUsageScreen: ViewControllerComponentContainer {
    private let context: AccountContext
    
    private let readyValue = Promise<Bool>()
    override public var ready: Promise<Bool> {
        return self.readyValue
    }
    
    fileprivate var childCompleted: ((@escaping () -> Void) -> Void)?
    
    public init(context: AccountContext, makeStorageUsageExceptionsScreen: @escaping (CacheStorageSettings.PeerStorageCategory) -> ViewController?, peer: EnginePeer? = nil, focusOnItemTag: StorageUsageEntryTag? = nil) {
        self.context = context
        
        let componentReady = Promise<Bool>()
        super.init(context: context, component: StorageUsageScreenComponent(context: context, makeStorageUsageExceptionsScreen: makeStorageUsageExceptionsScreen, peer: peer, ready: componentReady), navigationBarAppearance: .transparent)
        
        if peer != nil {
            self.navigationPresentation = .modal
            self._hasGlassStyle = true
        }
        
        self.readyValue.set(componentReady.get() |> timeout(0.3, queue: .mainQueue(), alternate: .single(true)))
    }
    
    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override public func viewDidLoad() {
        super.viewDidLoad()
    }
}

private final class StorageUsageContextReferenceContentSource: ContextReferenceContentSource {
    private let sourceView: UIView
    
    init(sourceView: UIView) {
        self.sourceView = sourceView
    }
    
    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: mainWindowScreenBounds, insets: UIEdgeInsets(top: -4.0, left: 0.0, bottom: -4.0, right: 0.0))
    }
}

final class MultiplePeerAvatarsContextItem: ContextMenuCustomItem {
    fileprivate let context: AccountContext
    fileprivate let peers: [EnginePeer]
    fileprivate let totalCount: Int
    fileprivate let action: (ContextControllerProtocol, @escaping (ContextMenuActionResult) -> Void) -> Void

    init(context: AccountContext, peers: [EnginePeer], totalCount: Int, action: @escaping (ContextControllerProtocol, @escaping (ContextMenuActionResult) -> Void) -> Void) {
        self.context = context
        self.peers = peers
        self.totalCount = totalCount
        self.action = action
    }

    func node(presentationData: PresentationData, getController: @escaping () -> ContextControllerProtocol?, actionSelected: @escaping (ContextMenuActionResult) -> Void) -> ContextMenuCustomNode {
        return MultiplePeerAvatarsContextItemNode(presentationData: presentationData, item: self, getController: getController, actionSelected: actionSelected)
    }
}

private final class MultiplePeerAvatarsContextItemNode: ASDisplayNode, ContextMenuCustomNode, ContextActionNodeProtocol {
    private let item: MultiplePeerAvatarsContextItem
    private var presentationData: PresentationData
    private let getController: () -> ContextControllerProtocol?
    private let actionSelected: (ContextMenuActionResult) -> Void

    private let backgroundNode: ASDisplayNode
    private let highlightedBackgroundNode: ASDisplayNode
    private let textNode: ImmediateTextNode

    private let avatarsNode: AnimatedAvatarSetNode
    private let avatarsContext: AnimatedAvatarSetContext

    private let buttonNode: HighlightTrackingButtonNode

    private var pointerInteraction: PointerInteraction?

    init(presentationData: PresentationData, item: MultiplePeerAvatarsContextItem, getController: @escaping () -> ContextControllerProtocol?, actionSelected: @escaping (ContextMenuActionResult) -> Void) {
        self.item = item
        self.presentationData = presentationData
        self.getController = getController
        self.actionSelected = actionSelected

        let textFont = Font.regular(presentationData.listsFontSize.baseDisplaySize)

        self.backgroundNode = ASDisplayNode()
        self.backgroundNode.isAccessibilityElement = false
        self.backgroundNode.backgroundColor = presentationData.theme.contextMenu.itemBackgroundColor
        self.highlightedBackgroundNode = ASDisplayNode()
        self.highlightedBackgroundNode.isAccessibilityElement = false
        self.highlightedBackgroundNode.backgroundColor = presentationData.theme.contextMenu.itemHighlightedBackgroundColor
        self.highlightedBackgroundNode.alpha = 0.0

        self.textNode = ImmediateTextNode()
        self.textNode.isAccessibilityElement = false
        self.textNode.isUserInteractionEnabled = false
        self.textNode.displaysAsynchronously = false
        self.textNode.attributedText = NSAttributedString(string: " ", font: textFont, textColor: presentationData.theme.contextMenu.primaryColor)
        self.textNode.maximumNumberOfLines = 1

        self.buttonNode = HighlightTrackingButtonNode()
        self.buttonNode.isAccessibilityElement = true
        self.buttonNode.accessibilityTraits = .button

        self.avatarsNode = AnimatedAvatarSetNode()
        self.avatarsContext = AnimatedAvatarSetContext()

        super.init()

        self.addSubnode(self.backgroundNode)
        self.addSubnode(self.highlightedBackgroundNode)
        self.addSubnode(self.textNode)
        self.addSubnode(self.avatarsNode)
        self.addSubnode(self.buttonNode)

        self.buttonNode.highligthedChanged = { [weak self] highligted in
            guard let strongSelf = self else {
                return
            }
            if highligted {
                strongSelf.highlightedBackgroundNode.alpha = 1.0
            } else {
                strongSelf.highlightedBackgroundNode.alpha = 0.0
                strongSelf.highlightedBackgroundNode.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.3)
            }
        }
        self.buttonNode.addTarget(self, action: #selector(self.buttonPressed), forControlEvents: .touchUpInside)
        self.buttonNode.isUserInteractionEnabled = true
    }

    deinit {
    }

    override func didLoad() {
        super.didLoad()

        self.pointerInteraction = PointerInteraction(node: self.buttonNode, style: .hover, willEnter: { [weak self] in
            if let strongSelf = self {
                strongSelf.highlightedBackgroundNode.alpha = 0.75
            }
        }, willExit: { [weak self] in
            if let strongSelf = self {
                strongSelf.highlightedBackgroundNode.alpha = 0.0
            }
        })
    }

    private var validLayout: (calculatedWidth: CGFloat, size: CGSize)?

    func updateLayout(constrainedWidth: CGFloat, constrainedHeight: CGFloat) -> (CGSize, (CGSize, ContainedViewLayoutTransition) -> Void) {
        let sideInset: CGFloat = 14.0
        let verticalInset: CGFloat = 12.0

        let rightTextInset: CGFloat = sideInset + 36.0

        let calculatedWidth = min(constrainedWidth, 250.0)

        let textFont = Font.regular(self.presentationData.listsFontSize.baseDisplaySize)
        let text: String = self.presentationData.strings.CacheEvictionMenu_CategoryExceptions(Int32(self.item.totalCount))
        self.buttonNode.accessibilityLabel = text
        self.textNode.attributedText = NSAttributedString(string: text, font: textFont, textColor: self.presentationData.theme.contextMenu.primaryColor)

        let textSize = self.textNode.updateLayout(CGSize(width: calculatedWidth - sideInset - rightTextInset, height: .greatestFiniteMagnitude))

        let combinedTextHeight = textSize.height
        return (CGSize(width: calculatedWidth, height: verticalInset * 2.0 + combinedTextHeight), { size, transition in
            self.validLayout = (calculatedWidth: calculatedWidth, size: size)
            let verticalOrigin = floor((size.height - combinedTextHeight) / 2.0)
            let textFrame = CGRect(origin: CGPoint(x: sideInset, y: verticalOrigin), size: textSize)
            transition.updateFrameAdditive(node: self.textNode, frame: textFrame)

            let avatarsContent: AnimatedAvatarSetContext.Content

            let avatarsPeers: [EnginePeer] = self.item.peers
            
            avatarsContent = self.avatarsContext.update(peers: avatarsPeers, animated: false)

            let avatarsSize = self.avatarsNode.update(context: self.item.context, content: avatarsContent, itemSize: CGSize(width: 24.0, height: 24.0), customSpacing: 10.0, animated: false, synchronousLoad: true)
            self.avatarsNode.frame = CGRect(origin: CGPoint(x: size.width - sideInset - 12.0 - avatarsSize.width, y: floor((size.height - avatarsSize.height) / 2.0)), size: avatarsSize)

            transition.updateFrame(node: self.backgroundNode, frame: CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: CGSize(width: size.width, height: size.height)))
            transition.updateFrame(node: self.highlightedBackgroundNode, frame: CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: CGSize(width: size.width, height: size.height)))
            transition.updateFrame(node: self.buttonNode, frame: CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: CGSize(width: size.width, height: size.height)))
        })
    }

    func updateTheme(presentationData: PresentationData) {
        self.presentationData = presentationData

        self.backgroundNode.backgroundColor = presentationData.theme.contextMenu.itemBackgroundColor
        self.highlightedBackgroundNode.backgroundColor = presentationData.theme.contextMenu.itemHighlightedBackgroundColor

        let textFont = Font.regular(presentationData.listsFontSize.baseDisplaySize)

        let text = presentationData.strings.CacheEvictionMenu_CategoryExceptions(Int32(self.item.totalCount))
        self.buttonNode.accessibilityLabel = text
        self.textNode.attributedText = NSAttributedString(string: text, font: textFont, textColor: presentationData.theme.contextMenu.primaryColor)
    }

    @objc private func buttonPressed() {
        self.performAction()
    }

    private var actionTemporarilyDisabled: Bool = false
    
    func canBeHighlighted() -> Bool {
        return self.isActionEnabled
    }
    
    func updateIsHighlighted(isHighlighted: Bool) {
        self.setIsHighlighted(isHighlighted)
    }

    func performAction() {
        if self.actionTemporarilyDisabled {
            return
        }
        self.actionTemporarilyDisabled = true
        Queue.mainQueue().async { [weak self] in
            self?.actionTemporarilyDisabled = false
        }

        guard let controller = self.getController() else {
            return
        }
        self.item.action(controller, { [weak self] result in
            self?.actionSelected(result)
        })
    }

    var isActionEnabled: Bool {
        return true
    }

    func setIsHighlighted(_ value: Bool) {
        if value {
            self.highlightedBackgroundNode.alpha = 1.0
        } else {
            self.highlightedBackgroundNode.alpha = 0.0
        }
    }
    
    func actionNode(at point: CGPoint) -> ContextActionNodeProtocol {
        return self
    }
}

/// The data page uses the same ClearCache node as Telegram storage.
public final class JerkgramStorageClearProgressView: UIView {
    private let overlay: StorageUsageClearProgressOverlayNode

    public init(in parent: UIView, presentationData: PresentationData) {
        self.overlay = StorageUsageClearProgressOverlayNode(presentationData: presentationData)
        self.overlay.clearPages = 0
        super.init(frame: parent.bounds)
        self.accessibilityViewIsModal = true
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.addSubview(self.overlay.view)
        parent.addSubview(self)
        if self.window != nil && UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .screenChanged, argument: self.overlay.view)
        }
    }

    public required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        self.overlay.frame = self.bounds
        self.overlay.updateLayout(size: self.bounds.size, bottomInset: self.safeAreaInsets.bottom, transition: .immediate)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        self.overlay.setAnimationVisible(self.window != nil && !self.isHidden)
    }

    public override var isHidden: Bool {
        didSet { self.overlay.setAnimationVisible(self.window != nil && !self.isHidden) }
    }

    public func setClearProgress(completed: Int, stages: Int) {
        guard stages > 0, completed < stages else { return }
        self.overlay.setProgress(completed * 100 / stages)
    }

    public func recordClearPage() {
        let pages = (self.overlay.clearPages ?? 0) + 1
        self.overlay.clearPages = pages
        if pages == 1 || pages % 8 == 0 {
            self.overlay.refreshProgressValue()
            self.setNeedsLayout()
        }
    }

    public func finish(completed: Bool) {
        if completed { self.overlay.setProgress(100) }
        let restoreFocus = self.window != nil && !self.isHidden && UIAccessibility.isVoiceOverRunning
        self.removeFromSuperview()
        if restoreFocus { UIAccessibility.post(notification: .screenChanged, argument: nil) }
    }
}

private class StorageUsageClearProgressOverlayNode: ASDisplayNode {
    private let presentationData: PresentationData
    
    private let blurredView: BlurredBackgroundView
    private let animationNode: AnimatedStickerNode
    private let progressText = ComponentView<Empty>()
    private let descriptionText = ComponentView<Empty>()
    private let progressBackgroundNode: ASDisplayNode
    private let progressForegroundNode: ASDisplayNode

    private var validLayout: (CGSize, CGFloat)?
    
    init(presentationData: PresentationData) {
        self.presentationData = presentationData
        
        self.blurredView = BlurredBackgroundView(color: presentationData.theme.list.plainBackgroundColor, enableBlur: false)
        
        self.animationNode = DefaultAnimatedStickerNodeImpl()
        self.animationNode.visibility = false
        
        self.progressBackgroundNode = ASDisplayNode()
        self.progressBackgroundNode.backgroundColor = self.presentationData.theme.actionSheet.controlAccentColor.withMultipliedAlpha(0.2)
        self.progressBackgroundNode.cornerRadius = 3.0
        
        self.progressForegroundNode = ASDisplayNode()
        self.progressForegroundNode.backgroundColor = self.presentationData.theme.actionSheet.controlAccentColor
        self.progressForegroundNode.cornerRadius = 3.0
        
        super.init()
        
        self.isAccessibilityElement = true
        self.accessibilityTraits = [.staticText, .updatesFrequently]
        self.accessibilityLabel = presentationData.strings.ClearCache_KeepOpenedDescription
        self.accessibilityValue = "0%"
        self.view.addSubview(self.blurredView)
        self.addSubnode(self.animationNode)
        self.addSubnode(self.progressBackgroundNode)
        self.addSubnode(self.progressForegroundNode)
    }
    
    private var effectsObservation: StorageEffectsObservation?
    private var animationEnabled = false
    private var animationConfigured = false

    func setAnimationVisible(_ visible: Bool) {
        guard visible != (self.effectsObservation != nil) else { return }
        if visible {
            self.effectsObservation = StorageEffectsObservation(includeTransparency: true) { [weak self] in
                self?.updateEffects()
            }
        } else {
            self.effectsObservation = nil
        }
        if visible {
            self.updateEffects()
        } else {
            self.animationEnabled = false
            if self.clearPages != nil { self.animationNode.overrideVisibility = false }
            self.animationNode.visibility = false
            self.blurredView.updateColor(color: self.presentationData.theme.list.plainBackgroundColor, enableBlur: false, transition: .immediate)
        }
    }

    private func updateEffects() {
        let visible = self.effectsObservation != nil
        self.animationEnabled = visible && StorageEffectsObservation.allowsAnimation
        let blur = visible && !ProcessInfo.processInfo.isLowPowerModeEnabled && !UIAccessibility.isReduceTransparencyEnabled
        let background = self.presentationData.theme.list.plainBackgroundColor
        self.blurredView.updateColor(color: blur ? background.withMultipliedAlpha(0.7) : background, enableBlur: blur, transition: .immediate)
        if let (size, bottomInset) = self.validLayout {
            self.updateLayout(size: size, bottomInset: bottomInset, transition: .immediate)
        }
    }

    var clearPages: Int?
    private var percent = 0
    private var progressLabel: String {
        let percentage = "\(self.percent)%"
        guard let pages = self.clearPages, pages > 0 else { return percentage }
        let page = self.presentationData.strings.jerkgram.languageCode.hasPrefix("ru") ? "стр. " : "p. "
        return percentage + " · " + page + String(pages)
    }
    func refreshProgressValue() {
        self.accessibilityValue = self.progressLabel
    }
    func setProgress(_ percent: Int) {
        guard self.percent != percent else { return }
        self.percent = percent
        self.refreshProgressValue()

        if self.effectsObservation != nil, let (size, bottomInset) = self.validLayout {
            self.updateLayout(size: size, bottomInset: bottomInset, transition: self.animationEnabled ? .animated(duration: 0.5, curve: .linear) : .immediate)
        }
    }
    
    func updateLayout(size: CGSize, bottomInset: CGFloat, transition: ContainedViewLayoutTransition) {
        self.validLayout = (size, bottomInset)
        
        transition.updateFrame(view: self.blurredView, frame: CGRect(origin: CGPoint(), size: size))
        self.blurredView.update(size: size, transition: transition)
        
        let inset: CGFloat = 40.0
        let progressHeight: CGFloat = 6.0
        let spacing: CGFloat = 16.0
        let contentWidth = max(0.0, size.width - inset * 2.0)
        let imageSize = CGSize(width: 160.0, height: 160.0)

        let descriptionTextSize = self.descriptionText.update(
            transition: .immediate,
            component: AnyComponent(BalancedTextComponent(
                text: .plain(NSAttributedString(string: self.presentationData.strings.ClearCache_KeepOpenedDescription, font: Font.regular(15.0), textColor: self.presentationData.theme.actionSheet.primaryTextColor)),
                balanced: true,
                horizontalAlignment: .center,
                maximumNumberOfLines: 0,
                lineSpacing: 0.2
            )),
            environment: {},
            containerSize: CGSize(width: contentWidth, height: size.height)
        )

        let progressTextSize = self.progressText.update(
            transition: .immediate,
            component: AnyComponent(MultilineTextComponent(
                text: .plain(NSAttributedString(string: self.progressLabel, font: Font.with(size: 24.0, design: .regular, weight: .semibold, traits: [.monospacedNumbers]), textColor: self.presentationData.theme.actionSheet.primaryTextColor)),
                horizontalAlignment: .center
            )),
            environment: {},
            containerSize: CGSize(width: contentWidth, height: size.height)
        )

        let topInset: CGFloat = 100.0
        let contentBottomInset = max(bottomInset, 24.0)
        let availableHeight = max(0.0, size.height - topInset - contentBottomInset)
        let textContentHeight = progressTextSize.height + spacing + progressHeight + spacing + descriptionTextSize.height
        let displayAnimation = self.animationEnabled && imageSize.height + spacing + textContentHeight <= availableHeight
        let contentHeight = textContentHeight + (displayAnimation ? imageSize.height + spacing : 0.0)
        let contentOriginY = floorToScreenPixels(max(topInset, min(size.height * 0.5 - 24.0 - contentHeight * 0.5, size.height - contentBottomInset - contentHeight)))

        let animationFrame = CGRect(origin: CGPoint(x: floorToScreenPixels((size.width - imageSize.width) / 2.0), y: contentOriginY), size: imageSize)
        if displayAnimation {
            if !self.animationConfigured {
                self.animationConfigured = true
                self.animationNode.setup(source: AnimatedStickerNodeLocalFileSource(name: "ClearCache"), width: 256, height: 256, playbackMode: .loop, mode: .direct(cachePathPrefix: nil))
            }
            self.animationNode.frame = animationFrame
            self.animationNode.updateLayout(size: imageSize)
        }
        self.animationNode.alpha = displayAnimation ? 1.0 : 0.0
        if self.clearPages != nil { self.animationNode.overrideVisibility = displayAnimation }
        self.animationNode.visibility = displayAnimation

        let progressTextFrame = CGRect(origin: CGPoint(x: floorToScreenPixels((size.width - progressTextSize.width) / 2.0), y: contentOriginY + (displayAnimation ? imageSize.height + spacing : 0.0)), size: progressTextSize)
        if let progressTextView = self.progressText.view {
            if progressTextView.superview == nil {
                self.view.addSubview(progressTextView)
            }
            progressTextView.frame = progressTextFrame
        }

        let progressFrame = CGRect(x: inset, y: progressTextFrame.maxY + spacing, width: contentWidth, height: progressHeight)
        self.progressBackgroundNode.frame = progressFrame
        let progressForegroundFrame = CGRect(origin: progressFrame.origin, size: CGSize(width: floorToScreenPixels(progressFrame.width * CGFloat(self.percent) / 100.0), height: progressHeight))
        if !self.progressForegroundNode.frame.origin.x.isZero {
            transition.updateFrame(node: self.progressForegroundNode, frame: progressForegroundFrame, beginWithCurrentState: true)
        } else {
            self.progressForegroundNode.frame = progressForegroundFrame
        }
        
        if let descriptionTextView = self.descriptionText.view {
            if descriptionTextView.superview == nil {
                self.view.addSubview(descriptionTextView)
            }
            descriptionTextView.frame = CGRect(origin: CGPoint(x: floorToScreenPixels((size.width - descriptionTextSize.width) / 2.0), y: progressFrame.maxY + spacing), size: descriptionTextSize)
        }
    }
}

private final class StorageUsageListContextGalleryContentSourceImpl: ContextControllerContentSource {
    let controller: ViewController
    weak var sourceView: UIView?
    let sourceRect: CGRect
    
    let navigationController: NavigationController? = nil
    
    let passthroughTouches: Bool
    
    init(controller: ViewController, sourceView: UIView?, sourceRect: CGRect = CGRect(origin: CGPoint(), size: CGSize()), passthroughTouches: Bool = false) {
        self.controller = controller
        self.sourceView = sourceView
        self.sourceRect = sourceRect
        self.passthroughTouches = passthroughTouches
    }
    
    func transitionInfo() -> ContextControllerTakeControllerInfo? {
        let sourceView = self.sourceView
        let sourceRect = self.sourceRect
        return ContextControllerTakeControllerInfo(contentAreaInScreenSpace: CGRect(origin: CGPoint(), size: CGSize(width: 10.0, height: 10.0)), sourceNode: { [weak sourceView] in
            if let sourceView = sourceView {
                let rect = sourceRect.isEmpty ? sourceView.bounds : sourceRect
                return (sourceView, rect)
            } else {
                return nil
            }
        })
    }
    
    func animatedIn() {
        self.controller.didAppearInContextPreview()
    }
}

private final class StorageUsageListContextExtractedContentSource: ContextExtractedContentSource {
    let keepInPlace: Bool = false
    let ignoreContentTouches: Bool = false
    let blurBackground: Bool = true
    
    //let actionsHorizontalAlignment: ContextActionsHorizontalAlignment = .center
    
    private let contentView: ContextExtractedContentContainingView
    
    init(contentView: ContextExtractedContentContainingView) {
        self.contentView = contentView
    }
    
    func takeView() -> ContextControllerTakeViewInfo? {
        return ContextControllerTakeViewInfo(containingItem: .view(self.contentView), contentAreaInScreenSpace: mainWindowScreenBounds)
    }
    
    func putBack() -> ContextControllerPutBackViewInfo? {
        return ContextControllerPutBackViewInfo(contentAreaInScreenSpace: mainWindowScreenBounds)
    }
}
