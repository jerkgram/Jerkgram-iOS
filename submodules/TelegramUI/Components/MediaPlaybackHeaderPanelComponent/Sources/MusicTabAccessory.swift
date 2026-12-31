import Foundation
import UIKit
import AccountContext
import AppBundle
import ComponentFlow
import ComponentDisplayAdapters
import Display
import GlassBackgroundComponent
import GlobalControlPanelsContext
import JerkgramTide
import SwiftSignalKit
import TabBarLayout
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import UIKitRuntimeUtils

/// Both chat-list implementations can be laid out before addChild, including
/// the neighbour in a tab swipe. Give them the root's decision directly.
@MainActor public protocol MusicTabListHost: AnyObject {
    func setMusicTabPlaying(_ playing: Bool)
}

enum MusicBarPhase: Equatable {
    case absent
    // The global playlist can outlive a logout. Neither the old title
    // nor a native control wired to another account belongs on screen.
    case unavailable
    case checking
    case ready

    var visible: Bool { self == .checking || self == .ready }

    static func resolve(enabled: Bool, verified: Bool, checking: Bool, header: Bool, previous: Self) -> Self {
        guard enabled else { return .absent }
        if verified { return .ready }
        // Only a previously occupied tab row can bridge a short buffering
        // gap. An idle root must not create a player on every foreground.
        if checking && (header || previous != .absent) { return .checking }
        return .absent
    }
}

/// One transport, two placements. On a chat's header the surrounding panel
/// already owns the glass. The tab bar and standalone panes need their own.
public final class MusicTabAccessory: UIView, TabBarBottomAccessory {
    private enum Placement { case tabs, header, pane }
    private static let mounted = NSHashTable<MusicTabAccessory>.weakObjects()
    private static let tabs = NSHashTable<MusicTabAccessory>.weakObjects()
    private static var nextMount: UInt64 = 0
    private static var reconciling = false
    private static var needsReconciliation = false
    private var mount: UInt64 = 0
    private var ownsPresentation = false
    private var showsTransitionPreview = false
    private var presentationGeneration: UInt64 = 0
    private var paneCurrent = true
    private var headerVisible = false
    private let placement: Placement
    private let context: AccountContext
    private weak var list: MusicTabListHost?
    private let search: () -> Void
    private var active = false
    private(set) var route: TideHeader?
    private var source: (item: SharedMediaPlaylistItem, kind: MediaManagerPlayerType, account: Account)?
    private var ownerBinding: MetaDisposable?
    private weak var owner: AccountContext?
    private var snapshot: TideHeader.Panel?
    private var phase: MusicBarPhase = .absent
    private var hold: DispatchWorkItem?
    private var content: MusicTabContent?
    private var coverage: NSObjectProtocol?
    private var covered = false
    private var inline = false
    private weak var selectedItem: UITabBarItem?
    private var needsHeaderLayout = false
    private var headerReserved = false
    var shouldPerformAction: ((@escaping () -> Void) -> Void)?

    public var availabilityChanged: (() -> Void)?
    public var revealTabs: (() -> Void)?
    public var isAvailable: Bool { self.phase.visible }
    public var replacesNativePanel: Bool { self.phase != .absent }

    // History preloading and the controller must use the same live login.
    // Re-check the binding when the asynchronous preload finishes.
    public static func nativeOwner(in presenter: AccountContext, source: Account, header: MusicTabAccessory?) -> AccountContext? {
        if source === presenter.account { return presenter }
        guard let header, header.context === presenter, header.active, header.source?.account === source,
              let owner = header.owner, owner.account === source else { return nil }
        return owner
    }

    // Keep a verified panel painted during willResignActive, even before
    // UIApplication reports inactivity. A loading row still has tab shortcuts.
    private var controlsLive: Bool {
        self.ownsPresentation && !self.covered && (self.snapshot == nil || self.route?.checkingPanel == false)
    }

    public convenience init(context: AccountContext, list: ViewController, search: @escaping () -> Void) {
        self.init(context: context, placement: .tabs, search: search)
        self.list = list as? MusicTabListHost
        Self.tabs.add(self)
    }

    private init(context: AccountContext, placement: Placement, search: @escaping () -> Void) {
        self.context = context
        self.placement = placement
        self.search = search
        super.init(frame: .zero)
        self.isAccessibilityElement = false
        self.isHidden = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(self.updateRoute), name: JerkgramMusicPlayer.changed, object: nil)
        center.addObserver(self, selector: #selector(self.becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        for name in [Font.jerkgramDidChange, UIAccessibility.reduceTransparencyStatusDidChangeNotification,
                     UIAccessibility.boldTextStatusDidChangeNotification] {
            center.addObserver(self, selector: #selector(self.appearanceChanged), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        self.ownerBinding?.dispose()
        self.hold?.cancel()
        if let coverage = self.coverage { NotificationCenter.default.removeObserver(coverage) }
    }

    public static func replaces(_ playback: GlobalControlPanelsContext.MediaPlayback, in context: AccountContext, hasTabPlayer: Bool) -> Bool {
        // The global context and the verified session publish in independent
        // turns. A stale title, loading gap or renewed file reference must
        // not create a second presenter. Each command still checks identity.
        guard hasTabPlayer, TideHeader.supports(playback.kind, item: playback.item) else { return false }
        return Self.tabs.allObjects.contains { $0.context === context && $0.owner?.account === playback.account }
    }

    /// Keep a lightweight host for a music source, including while its
    /// preference is off. A preference change needs no new playback event.
    public static func header(_ previous: MusicTabAccessory?, in parent: UIView, context: AccountContext,
                              source: (item: SharedMediaPlaylistItem, kind: MediaManagerPlayerType, account: Account)?,
                              embedded: Bool, changed: @escaping () -> Void) -> MusicTabAccessory? {
        guard let source, TideHeader.supports(source.kind, item: source.item) else {
            previous?.detachHeader()
            return nil
        }
        let placement: Placement = embedded ? .header : .pane
        let host: MusicTabAccessory
        if let previous, previous.context === context, previous.source?.account === source.account, previous.placement == placement {
            host = previous
        } else {
            previous?.detachHeader()
            host = MusicTabAccessory(context: context, placement: placement, search: {})
        }
        let updated = host.source.map {
            $0.kind != source.kind || ($0.item as AnyObject) !== (source.item as AnyObject)
        } ?? true
        if let prior = host.source, updated, prior.kind != source.kind || !TideHeader.sameMusicItem(prior.item, source.item) {
            host.presentationGeneration &+= 1
        }
        host.source = source
        if host.superview !== parent { parent.addSubview(host) }
        if host.window == nil {
            // A component is measured before it enters the window. Reserve
            // the final frame without starting a transport offscreen.
            host.phase = JerkgramMusicPlayer.isEnabled ? .checking : .absent
            host.setPresenting(false)
        } else if updated {
            host.refresh()
        }
        if !host.isAvailable { host.headerReserved = false }
        host.availabilityChanged = changed
        return host
    }

    private func detachHeader() {
        self.availabilityChanged = nil
        self.shouldPerformAction = nil
        self.source = nil
        self.removeFromSuperview()
        self.setHostActive(false)
    }

    public func setHostActive(_ value: Bool) {
        guard self.active != value else { return }
        self.active = value
        self.updateRoute()
    }

    @objc private func updateRoute() {
        // Even the stock player needs the registry when a different login
        // owns the track. Keep just the weak binding in that case, no Tide UI.
        let foreign = self.source.map { $0.account !== self.context.account } ?? false
        guard self.active && (JerkgramMusicPlayer.isEnabled || foreign) else {
            self.ownerBinding?.dispose()
            self.ownerBinding = nil
            self.bind(nil)
            return
        }
        guard self.ownerBinding == nil else {
            if (self.route != nil) != (self.owner != nil && JerkgramMusicPlayer.isEnabled) {
                self.bind(self.owner)
            } else {
                self.refresh()
            }
            return
        }
        let binding = MetaDisposable()
        self.ownerBinding = binding
        binding.set(TideHeader.musicOwner(in: self.context, source: self.source?.account).startStrict(next: { [weak self, weak binding] owner in
            guard let self, let binding, self.ownerBinding === binding else { return }
            self.bind(owner)
        }))
        // The registry can publish its first snapshot asynchronously.
        if self.route == nil && self.source != nil { self.refresh() }
    }

    private func bind(_ owner: AccountContext?) {
        if self.owner != nil && owner != nil && self.owner !== owner {
            // A direct A -> B handoff can reach the list before this observer.
            // Drop A's claim so that a ready B also invalidates the header.
            // Both list implementations coalesce the two updates next turn.
            self.list?.setMusicTabPlaying(false)
        }
        if let coverage = self.coverage { NotificationCenter.default.removeObserver(coverage) }
        self.coverage = nil
        self.covered = false
        if let previous = self.route {
            self.presentationGeneration &+= 1
            self.route = nil
            self.removeContent()
            previous.setVisible(false)
        }
        self.owner = owner
        guard let owner, JerkgramMusicPlayer.isEnabled else {
            self.refresh()
            return
        }
        let route = TideHeader(context: owner, presenter: self.context)
        self.route = route
        route.panelChanged = { [weak self, weak route] in
            guard let self, self.route === route else { return }
            self.refresh()
        }
        self.coverage = TideHeader.observeMusicCoverage(context: self.context) { [weak self] covered in
            guard let self, self.covered != covered else { return }
            self.covered = covered
            self.presentationGeneration &+= 1
            self.refresh()
            if !covered && self.ownsPresentation { self.content?.refreshMaterial() }
        }
        route.setVisible(true)
        self.refresh()
    }

    private func refresh() {
        let header = self.placement != .tabs
        // A foreign source without a verified owner must never fall back to
        // the native row wired to the visible account's chat navigation.
        let foreign = self.source.map { $0.account !== self.context.account } ?? false
        let selected = self.active && JerkgramMusicPlayer.isEnabled
        let enabled = selected && self.route != nil
        var next = enabled ? self.route?.panel : nil
        var checking = enabled && (UIApplication.shared.applicationState != .active || self.route?.checkingPanel == true)
        if let source, let panel = next,
           source.kind != panel.kind || !TideHeader.sameMusicItem(source.item, panel.item) {
            // The component and the live transport can advance in either
            // order. Never expose the previous native row during a handoff.
            next = nil
            checking = true
        }
        let previous = self.phase
        let identityChanged = self.snapshot?.version != next?.version || self.snapshot?.playerIndex != next?.playerIndex
        // A chat can defer an action behind its voice-message discard alert.
        // Returning to the same verified item must not revive the old touch.
        if checking && self.snapshot != nil { self.presentationGeneration &+= 1 }
        self.snapshot = next
        self.phase = .resolve(enabled: enabled, verified: next != nil, checking: checking,
                              header: header, previous: previous)
        if header && self.phase == .absent &&
            ((selected && (self.route == nil || foreign)) || (self.active && foreign && self.owner == nil)) {
            self.phase = .unavailable
        }
        if !header && self.phase == .checking {
            // Mirror GlobalControlPanelsContext's 200 ms grace period. Clear
            // data and disable controls immediately, keeping only the geometry.
            if self.hold == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.phase == .checking else { return }
                    self.hold = nil
                    self.phase = .absent
                    self.removeContent()
                    Self.reconcilePresenters()
                    self.availabilityChanged?()
                }
                self.hold = work
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
            }
        } else {
            self.hold?.cancel()
            self.hold = nil
        }
        self.list?.setMusicTabPlaying(self.isAvailable || checking)
        if self.isAvailable && (!header || self.headerReserved) {
            if let content = self.content {
                if self.ownsPresentation || self.showsTransitionPreview {
                    content.display(next, live: self.controlsLive)
                }
            } else if self.superview != nil && !self.bounds.isEmpty {
                // A short loading gap may clear and restore the same track
                // before the tab bar has had reason to invalidate its frames.
                self.updateLayout(size: self.bounds.size, inline: self.inline, selectedItem: self.selectedItem, transition: .immediate)
            }
        } else {
            self.removeContent()
        }
        let availabilityChanged = previous.visible != self.phase.visible || (previous == .absent) != (self.phase == .absent)
        if availabilityChanged || (self.placement == .header && identityChanged) {
            Self.reconcilePresenters()
        }
        guard availabilityChanged else { return }
        if header {
            // Never update a parent inside its ComponentFlow update. A
            // synchronous Tide callback can run while layout mounts us.
            if self.availabilityChanged != nil, !self.needsHeaderLayout {
                self.needsHeaderLayout = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.needsHeaderLayout = false
                    if self.window != nil { self.availabilityChanged?() }
                }
            }
        } else {
            self.availabilityChanged?()
        }
    }

    private func removeContent() {
        self.setPresenting(false)
        self.content?.removeFromSuperview()
        self.content = nil
    }

    // A cached neighbour is still in a window. Only the selected, exposed
    // pane may take over. Carry the intersection through each clipping ancestor
    // so two individually partial clips cannot leave an invisible winner.
    private var visibleDepth: Int? {
        guard let window = self.window, self.isAvailable, self.active, self.content != nil, !self.bounds.isEmpty,
              self.placement == .tabs || (self.headerReserved && self.headerVisible && self.paneCurrent) else { return nil }
        var depth = 0
        var rect = self.bounds
        var space: UIView = self
        var ancestor = self.superview
        var opacity = self.alpha
        while let parent = ancestor {
            opacity *= parent.alpha
            guard !parent.isHidden, opacity > 0.01 else { return nil }
            if parent.clipsToBounds || (self.placement == .pane && depth == 0) {
                rect = parent.convert(rect, from: space).intersection(parent.bounds)
                guard !rect.isEmpty else { return nil }
                space = parent
            }
            depth += 1
            ancestor = parent.superview
        }
        guard depth > 0, !window.convert(rect, from: space).intersection(window.bounds).isEmpty else { return nil }
        return depth
    }

    // A pop can reattach the *back* controller last. Prefer the actual front
    // branch of their common ancestor, independent of layout and event order.
    private func inFront(of other: MusicTabAccessory, depth: Int, otherDepth: Int) -> Bool {
        if (self.placement == .tabs) != (other.placement == .tabs) { return other.placement == .tabs }
        var a: UIView = self
        var b: UIView = other
        for _ in 0 ..< max(0, depth - otherDepth) { if let parent = a.superview { a = parent } }
        for _ in 0 ..< max(0, otherDepth - depth) { if let parent = b.superview { b = parent } }
        while let parentA = a.superview, let parentB = b.superview {
            if parentA === parentB {
                if a.layer.zPosition != b.layer.zPosition { return a.layer.zPosition > b.layer.zPosition }
                for child in parentA.subviews.reversed() where child === a || child === b { return child === a }
                break
            }
            a = parentA
            b = parentB
        }
        return self.mount > other.mount
    }

    private func setPresenting(_ value: Bool, preview: Bool = false) {
        guard value != self.ownsPresentation || preview != self.showsTransitionPreview else { return }
        self.ownsPresentation = value
        self.showsTransitionPreview = preview
        self.presentationGeneration &+= 1
        self.isHidden = !value && !preview
        self.isUserInteractionEnabled = value
        self.content?.display(self.isHidden ? nil : self.snapshot, live: self.controlsLive)
        if value { self.content?.refreshMaterial() }
    }

    // During a slide the outgoing and revealed headers are both on screen.
    // Paint the verified track underneath, without a second touch or VoiceOver target.
    private func canPreview(behind front: MusicTabAccessory) -> Bool {
        guard self.placement == .header, front.placement == .header,
              self.context === front.context, self.owner === front.owner, self.window === front.window,
              let panel = self.snapshot, let current = front.snapshot,
              panel.version == current.version, panel.playerIndex == current.playerIndex,
              panel.kind == current.kind, self.visibleDepth != nil else { return false }
        return TideHeader.sameMusicItem(panel.item, current.item)
    }

    private static func reconcilePresenters() {
        guard !Self.reconciling else { Self.needsReconciliation = true; return }
        Self.reconciling = true
        defer { Self.reconciling = false }
        repeat {
            Self.needsReconciliation = false
            let hosts = Self.mounted.allObjects
            var winners: [(host: MusicTabAccessory, depth: Int)] = []
            for host in hosts {
                guard let depth = host.visibleDepth else { continue }
                if let i = winners.firstIndex(where: { $0.host.context === host.context && $0.host.window === host.window }) {
                    if host.inFront(of: winners[i].host, depth: depth, otherDepth: winners[i].depth) {
                        winners[i] = (host, depth)
                    }
                } else {
                    winners.append((host, depth))
                }
            }
            // Revoke controls and pending touches before handing over. No
            // parent invalidation or transport subscription during selection.
            for host in hosts where !winners.contains(where: { $0.host === host }) {
                host.setPresenting(false, preview: winners.contains { host.canPreview(behind: $0.host) })
            }
            for winner in winners { winner.host.setPresenting(true) }
        } while Self.needsReconciliation
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        Self.mounted.remove(self)
        self.setPresenting(false)
        if self.window != nil {
            Self.nextMount &+= 1
            self.mount = Self.nextMount
            Self.mounted.add(self)
        }
        if self.placement == .tabs {
            self.refresh()
        } else {
            self.setHostActive(self.window != nil && self.source != nil)
        }
        Self.reconcilePresenters()
        if self.window != nil, self.placement != .tabs, !self.ownsPresentation {
            // HeaderPanelContainer inserts its child before assigning the
            // clipping frame. A hidden child need not receive layoutSubviews.
            let mount = self.mount
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mount == mount, self.window != nil, self.headerVisible,
                      self.paneCurrent, !self.ownsPresentation else { return }
                Self.reconcilePresenters()
            }
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if self.window != nil { Self.reconcilePresenters() }
    }

    // Pager wrappers may reuse identical layout parameters across a switch.
    // Recheck the selected pane even if only its parent's position changed.
    public func setPaneCurrent(_ current: Bool) {
        guard self.placement == .pane, current || self.paneCurrent else { return }
        self.paneCurrent = current
        if self.window != nil { Self.reconcilePresenters() }
    }

    @objc private func becameActive() {
        guard self.window != nil, self.isAvailable, !self.covered else { return }
        Self.reconcilePresenters()
        if self.ownsPresentation { self.content?.refreshMaterial() }
    }

    @objc private func appearanceChanged() {
        guard self.window != nil, self.isAvailable else { return }
        self.content?.invalidateConfiguration()
        self.content?.configure(size: self.bounds.size, inline: self.inline, item: self.selectedItem, context: self.context, transition: .immediate)
        if self.ownsPresentation { self.content?.display(self.snapshot, live: self.controlsLive) }
    }

    public func layoutHeader(frame: CGRect, visible: Bool = true, current: Bool = true, transition: ContainedViewLayoutTransition) {
        self.headerReserved = true
        self.headerVisible = visible
        self.paneCurrent = current
        let transition: ContainedViewLayoutTransition = self.bounds.isEmpty || UIAccessibility.isReduceMotionEnabled ? .immediate : transition
        transition.updateFrame(view: self, frame: frame)
        self.updateLayout(size: frame.size, inline: false, selectedItem: nil, transition: transition)
    }

    public func updateLayout(size: CGSize, inline: Bool, selectedItem: UITabBarItem?, transition: ContainedViewLayoutTransition) {
        guard self.isAvailable else { return }
        let view: MusicTabContent
        var transition = transition
        if let current = self.content {
            view = current
        } else {
            transition = .immediate
            view = MusicTabContent(frame: CGRect(origin: .zero, size: size), embedded: self.placement == .header)
            self.content = view
            view.perform = { [weak self, weak view] action, expected in
                guard let self, let route = self.route, let window = self.window, self.controlsLive else { return }
                let generation = self.presentationGeneration
                let current = { [weak self, weak view, weak route, weak window] in
                    Self.reconcilePresenters()
                    guard let self, let view, let route, let window, self.content === view, self.route === route,
                          self.window === window, self.presentationGeneration == generation, self.controlsLive,
                          !self.isHidden, self.isUserInteractionEnabled else { return false }
                    return true
                }
                let run = { [weak route, weak window] in
                    guard let route, let window else { return }
                    route.perform(action, from: expected, in: window, isCurrent: current)
                }
                if let shouldPerformAction = self.shouldPerformAction, action != .close {
                    shouldPerformAction(run)
                } else {
                    run()
                }
            }
            view.expand = { [weak self] in
                guard let self, self.ownsPresentation, !self.covered, self.visibleDepth != nil else { return }
                self.revealTabs?()
            }
            view.search = { [weak self] in
                guard let self, self.ownsPresentation, self.inline, !self.covered, self.visibleDepth != nil else { return }
                self.revealTabs?()
                self.search()
            }
        }
        let inlineChanged = self.inline != inline
        self.inline = inline
        self.selectedItem = selectedItem
        transition.updateFrame(view: view, frame: CGRect(origin: .zero, size: size))
        view.configure(size: size, inline: inline, item: selectedItem, context: self.context, transition: ComponentTransition(transition))
        if view.superview == nil {
            view.display(nil, live: false)
            self.addSubview(view)
        } else if inlineChanged && self.ownsPresentation {
            view.display(self.snapshot, live: self.controlsLive)
        }
        if self.window != nil { Self.reconcilePresenters() }
    }
}

/// All three platters use the same material and native glass grouping as
/// the tab bar. Their controls survive a collapse.
private final class MusicTabContent: UIView, UIGestureRecognizerDelegate {
    private let embedded: Bool
    private lazy var group = GlassBackgroundContainerView()
    private lazy var current = GlassBackgroundView()
    private lazy var capsule = GlassBackgroundView()
    private lazy var find = GlassBackgroundView()
    private var needsMaterialRefresh = false
    private var hasTabShortcuts = false
    private struct Configuration: Equatable {
        let size: CGSize
        let inline: Bool
        let item: ObjectIdentifier?
        let theme: ObjectIdentifier
        let strings: ObjectIdentifier
        let reduced: Bool
    }
    private var configuration: Configuration?
    private let track = UIButton(type: .custom)
    private let play = UIButton(type: .custom)
    private let nextButton = UIButton(type: .custom)
    private let close = UIButton(type: .custom)
    private let currentButton = UIButton(type: .custom)
    private let searchButton = UIButton(type: .custom)
    private let title = UILabel()
    private let artist = UILabel()
    private let cover = UIImageView()
    private var snapshot: TideHeader.Panel?
    private var touched: TideHeader.Panel?
    private var swipeOrigin: TideHeader.Panel?
    private var inline = false
    private var russian = false
    private var isDark = false
    private var showsPause: Bool?
    private weak var item: UITabBarItem?
    private var imageListener: Int?
    private var selectedListener: Int?
    private var badgeListener: Int?
    var perform: ((TideHeader.PanelAction, TideHeader.Panel) -> Void)?
    var expand: (() -> Void)?
    var search: (() -> Void)?

    init(frame: CGRect, embedded: Bool) {
        self.embedded = embedded
        super.init(frame: frame)
        if #available(iOS 17.0, *) {
            self.traitOverrides.verticalSizeClass = .compact
            self.traitOverrides.horizontalSizeClass = .compact
        }
        self.isAccessibilityElement = false
        if !self.embedded {
            self.addSubview(self.group)
            self.group.contentView.addSubview(self.capsule)
            self.capsule.contentView.clipsToBounds = true
        }
        let container = self.embedded ? self : self.capsule.contentView
        for button in [self.track, self.play, self.nextButton, self.close] {
            container.addSubview(button)
            button.addTarget(self, action: #selector(self.down), for: .touchDown)
            button.addTarget(self, action: #selector(self.cancel), for: [.touchCancel, .touchUpOutside])
            button.addTarget(self, action: #selector(self.tapped(_:)), for: .touchUpInside)
        }
        self.currentButton.addTarget(self, action: #selector(self.expandTapped), for: .touchUpInside)
        self.searchButton.addTarget(self, action: #selector(self.searchTapped), for: .touchUpInside)
        self.currentButton.imageView?.contentMode = .scaleAspectFit
        self.searchButton.setImage(UIImage(bundleImageName: "Navigation/Search")?.withRenderingMode(.alwaysTemplate)
            ?? UIImage(systemName: "magnifyingglass"), for: .normal)
        self.nextButton.setImage(Self.symbol("forward.fill", size: 17), for: .normal)
        self.close.setImage(Self.symbol("xmark", size: 16), for: .normal)
        for label in [self.title, self.artist] {
            label.lineBreakMode = .byTruncatingTail
            label.isAccessibilityElement = false
            self.track.addSubview(label)
        }
        self.cover.contentMode = .scaleAspectFill
        self.cover.layer.cornerRadius = 9
        self.cover.layer.cornerCurve = .continuous
        self.cover.clipsToBounds = true
        self.track.addSubview(self.cover)
        // Keep the full player's cover gesture on this target only. The
        // buttons, the selected tab and the list keep their own recognizers.
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let gesture = UISwipeGestureRecognizer(target: self, action: #selector(self.changeTrack(_:)))
            gesture.direction = direction
            gesture.delegate = self
            self.track.addGestureRecognizer(gesture)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let token = self.imageListener { self.item?.removeSetImageListener(token) }
        if let token = self.selectedListener { self.item?.removeSetSelectedImageListener(token) }
        if let token = self.badgeListener { self.item?.removeSetBadgeListener(token) }
    }

    private static func symbol(_ name: String, size: CGFloat) -> UIImage? {
        return UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold))
    }

    @objc private func down() { self.touched = self.snapshot }
    @objc private func cancel() { self.touched = nil }
    @objc private func tapped(_ button: UIButton) {
        defer { self.touched = nil }
        guard let expected = self.touched ?? self.snapshot else { return }
        if button === self.track { self.perform?(.open, expected) }
        else if button === self.play { self.perform?(.toggle, expected) }
        else if !self.inline { self.perform?(button === self.nextButton ? .next : .close, expected) }
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.type != .indirectPointer, self.isUserInteractionEnabled, let snapshot = self.snapshot else { return false }
        self.swipeOrigin = snapshot
        return true
    }

    @objc private func changeTrack(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .ended, let expected = self.swipeOrigin else { return }
        self.swipeOrigin = nil
        self.perform?(gesture.direction == .left ? .next : .previous, expected)
    }

    @objc private func expandTapped() { self.expand?() }
    @objc private func searchTapped() { self.search?() }

    private func updateTab() {
        let icon = self.item?.selectedImage ?? self.item?.image
        let mode: UIImage.RenderingMode = icon?.renderingMode == .alwaysOriginal ? .alwaysOriginal : .alwaysTemplate
        self.currentButton.setImage(icon?.withRenderingMode(mode) ?? Self.symbol("square.grid.2x2", size: 19), for: .normal)
        self.currentButton.accessibilityLabel = self.item?.title
        self.currentButton.accessibilityValue = self.item?.accessibilityValue ?? self.item?.badgeValue
        self.currentButton.accessibilityHint = self.russian ? "Показать все вкладки" : "Show all tabs"
    }

    private func bind(_ item: UITabBarItem?) {
        if self.item !== item {
            if let token = self.imageListener { self.item?.removeSetImageListener(token) }
            if let token = self.selectedListener { self.item?.removeSetSelectedImageListener(token) }
            if let token = self.badgeListener { self.item?.removeSetBadgeListener(token) }
            self.item = item
            self.imageListener = item?.addSetImageListener { [weak self] _ in self?.updateTab() }
            self.selectedListener = item?.addSetSelectedImageListener { [weak self] _ in self?.updateTab() }
            self.badgeListener = item.map { item in
                UITabBarItem_addSetBadgeListener(item) { [weak self] _ in self?.updateTab() }
            }
        }
        if item != nil { self.updateTab() }
    }

    // A native group first mounted under an inactive window or during a
    // pop can retain an empty backdrop. Refresh only after a real handoff.
    func refreshMaterial() {
        guard !self.embedded, self.window != nil, GlassBackgroundContainerView.mergesShapes, !self.needsMaterialRefresh else { return }
        self.needsMaterialRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsMaterialRefresh = false
            guard self.window != nil, self.superview?.isHidden == false, !self.bounds.isEmpty else { return }
            self.group.readaptToBackdrop()
        }
    }

    func invalidateConfiguration() {
        self.configuration = nil
    }

    func configure(size: CGSize, inline: Bool, item: UITabBarItem?, context: AccountContext, transition: ComponentTransition) {
        let data = context.sharedContext.currentPresentationData.with { $0 }
        let reduced = UIAccessibility.isReduceTransparencyEnabled
        let configuration = Configuration(size: size, inline: inline, item: item.map(ObjectIdentifier.init),
                                          theme: ObjectIdentifier(data.theme), strings: ObjectIdentifier(data.strings), reduced: reduced)
        guard self.configuration != configuration else { return }
        self.configuration = configuration
        let ru = data.strings.baseLanguageCode.hasPrefix("ru")
        self.russian = ru
        self.inline = inline
        self.isDark = data.theme.overallDarkAppearance
        let ink = self.isDark ? UIColor.white : UIColor.black
        let layout = TabBarAccessoryRow(width: size.width, inline: inline, height: size.height)
        func platter(_ surface: GlassBackgroundView, frame: CGRect, visible: Bool) {
            surface.accessibilityElementsHidden = !visible
            surface.isUserInteractionEnabled = visible
            transition.setAlpha(view: surface, alpha: visible ? 1 : 0)
            if frame.isEmpty { return }
            transition.setFrame(view: surface, frame: frame.offsetBy(dx: 32, dy: 32))
            let backing = reduced ? data.theme.list.plainBackgroundColor : UIColor(white: self.isDark ? 0.0 : 1.0, alpha: 0.22)
            surface.update(size: frame.size, cornerRadius: 24, isDark: self.isDark,
                           tintColor: .init(kind: .untinted, innerColor: backing, innerInset: 0.5),
                           isInteractive: true, transition: transition)
        }
        if self.embedded {
            self.backgroundColor = reduced ? data.theme.list.plainBackgroundColor : .clear
        } else {
            let groupFrame = CGRect(origin: .zero, size: size).insetBy(dx: -32, dy: -32)
            transition.setFrame(view: self.group, frame: groupFrame)
            self.group.update(size: groupFrame.size, isDark: self.isDark, transition: transition)
            // Standalone headers and expanded tabs only need one live
            // glass surface. Avoid two zero-size initial effects.
            if inline && !self.hasTabShortcuts {
                self.hasTabShortcuts = true
                for (surface, button) in [(self.current, self.currentButton), (self.find, self.searchButton)] {
                    surface.contentView.clipsToBounds = true
                    surface.contentView.addSubview(button)
                    self.group.contentView.insertSubview(surface, belowSubview: self.capsule)
                }
            }
            if self.hasTabShortcuts {
                platter(self.current, frame: layout.current, visible: inline)
                platter(self.find, frame: layout.search, visible: inline)
            }
            platter(self.capsule, frame: layout.capsule, visible: true)
        }
        self.bind(inline ? item : nil)
        self.currentButton.frame = CGRect(x: 0, y: 0, width: 48, height: 48)
        self.searchButton.frame = self.currentButton.frame
        self.searchButton.accessibilityLabel = data.strings.Common_Search
        self.currentButton.tintColor = ink.withAlphaComponent(0.65)
        self.searchButton.tintColor = ink
        self.play.tintColor = ink
        self.nextButton.tintColor = ink.withAlphaComponent(0.87)
        self.close.tintColor = ink.withAlphaComponent(0.65)
        self.title.textColor = ink
        self.artist.textColor = ink.withAlphaComponent(0.7)
        self.title.font = Font.semibold(14)
        self.artist.font = Font.regular(12)
        self.cover.tintColor = ink.withAlphaComponent(0.8)
        self.cover.backgroundColor = ink.withAlphaComponent(0.12)
        self.nextButton.accessibilityLabel = ru ? "Следующий трек" : "Next track"
        self.close.accessibilityLabel = ru ? "Закрыть плеер" : "Close player"
        self.track.accessibilityHint = ru ? "Открыть плеер" : "Open player"
        var actions: [UIAccessibilityCustomAction] = []
        func skip(_ title: String, _ action: TideHeader.PanelAction) {
            actions.append(UIAccessibilityCustomAction(name: title) { [weak self] _ in
                guard let self, self.isUserInteractionEnabled, let panel = self.snapshot else { return false }
                self.perform?(action, panel)
                return true
            })
        }
        skip(ru ? "Предыдущий трек" : "Previous track", .previous)
        if layout.next.isEmpty { skip(ru ? "Следующий трек" : "Next track", .next) }
        if layout.close.isEmpty { skip(ru ? "Закрыть плеер" : "Close player", .close) }
        self.track.accessibilityCustomActions = actions
        self.track.accessibilityIdentifier = "music.bar.track"
        self.play.accessibilityIdentifier = "music.bar.play"
        self.nextButton.accessibilityIdentifier = "music.bar.next"
        self.close.accessibilityIdentifier = "music.bar.close"
        self.currentButton.accessibilityIdentifier = "music.bar.tabs"
        self.searchButton.accessibilityIdentifier = "music.bar.search"
        transition.setFrame(view: self.track, frame: layout.open)
        self.cover.frame = layout.cover
        self.title.frame = CGRect(x: layout.text.minX, y: layout.text.minY, width: layout.text.width, height: 18)
        self.artist.frame = CGRect(x: layout.text.minX, y: layout.text.minY + 17, width: layout.text.width, height: 16)
        transition.setFrame(view: self.play, frame: layout.play)
        for (button, frame) in [(self.nextButton, layout.next), (self.close, layout.close)] {
            button.isUserInteractionEnabled = !frame.isEmpty
            button.accessibilityElementsHidden = frame.isEmpty
            if !frame.isEmpty { transition.setFrame(view: button, frame: frame) }
            transition.setAlpha(view: button, alpha: frame.isEmpty ? 0 : 1)
        }
        self.accessibilityElements = inline
            ? [self.currentButton, self.track, self.play, self.searchButton]
            : [self.track, self.play, self.nextButton, self.close].filter { !$0.accessibilityElementsHidden }
    }

    func display(_ panel: TideHeader.Panel?, live: Bool) {
        let live = live && UIApplication.shared.applicationState == .active
        let previous = self.snapshot
        self.snapshot = panel
        if !live || previous?.version != panel?.version || previous?.playerIndex != panel?.playerIndex {
            self.swipeOrigin = nil
            if self.touched != nil {
                for button in [self.track, self.play, self.nextButton, self.close] where button.isTracking {
                    button.cancelTracking(with: nil)
                }
                self.touched = nil
            }
        }
        // A brief transport gap must not disable the two tab shortcuts.
        if self.track.isEnabled != (panel != nil) {
            for button in [self.track, self.play, self.nextButton, self.close] { button.isEnabled = panel != nil }
        }
        self.accessibilityElementsHidden = !live || (panel == nil && !self.inline)
        self.isUserInteractionEnabled = live
        guard let panel else {
            self.title.text = self.russian ? "Загрузка…" : "Loading…"
            self.artist.text = nil
            self.track.accessibilityLabel = nil
            self.cover.contentMode = .center
            self.cover.image = Self.symbol("music.note", size: 15)
            self.play.setImage(nil, for: .normal)
            self.showsPause = nil
            self.play.accessibilityLabel = nil
            return
        }
        if previous?.title != panel.title || previous?.artist != panel.artist {
            self.title.text = panel.title
            self.artist.text = panel.artist
            self.track.accessibilityLabel = [panel.title, panel.artist].joined(separator: ", ")
        }
        if previous == nil || previous?.image !== panel.image {
            self.cover.contentMode = panel.image == nil ? .center : .scaleAspectFill
            self.cover.image = panel.image ?? Self.symbol("music.note", size: 15)
        }
        if self.showsPause != panel.showsPause {
            self.showsPause = panel.showsPause
            self.play.setImage(Self.symbol(panel.showsPause ? "pause.fill" : "play.fill", size: 19), for: .normal)
        }
        self.play.accessibilityLabel = panel.showsPause ? (self.russian ? "Пауза" : "Pause") : (self.russian ? "Воспроизвести" : "Play")
    }
}
