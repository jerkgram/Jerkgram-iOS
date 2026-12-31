import UIKit
import Display
import AccountContext
import TelegramCore
import SettingsUI
import PeerInfoScreen
import SwiftSignalKit
import WallpaperBackgroundNode
import AppBundle
import ContactListUI
import CallListUI
import NewsScreen

/// One reusable field per account navigation root. Chat snow stays inside the wallpaper.
final class JerkgramAmbientCoordinator {
    private weak var root: TelegramRootController?
    private let own: Int64
    private var settings: WinterSettings?
    private let subscriptions = DisposableSet()
    private var surface: AmbientSurface?
    private var scheduled = false
    private var observer: NSObjectProtocol?
    private var navigation: DisposableSet?
    private var recovery: DispatchWorkItem?
    private var recoveryStep = 0
    private static let recoveryDelays = [0.06, 0.18, 0.45, 0.9]

    init(root: TelegramRootController, context: AccountContext) {
        self.root = root
        self.own = context.account.peerId.toInt64()
        let shared = context.sharedContext
        let primary = shared.activeAccountContexts |> map { [weak context] accounts in
            guard let context else { return false }
            return accounts.primary === context
        } |> distinctUntilChanged
        subscriptions.add((combineLatest(WinterPreferences.shared.ambientChanges, primary,
                                         shared.applicationBindings.applicationInForeground,
                                         shared.applicationBindings.applicationIsActive, shared.appLockContext.isPasscodeLocked)
        |> deliverOnMainQueue).start(next: { [weak self] value, current, foreground, active, locked in
            guard let self else { return }
            if !current || locked || value.mode == .off {
                self.settings = nil
                self.endNavigation()
            } else if !foreground || !active {
                self.settings = nil
                self.endNavigation(suspending: true)
            } else {
                if self.settings == nil { self.recoveryStep = 0 }
                self.settings = value
                self.watchNavigation()
                self.schedule()
            }
        }))
    }

    private func watchNavigation() {
        guard navigation == nil, let root else { return }
        let subscriptions = DisposableSet()
        navigation = subscriptions
        observer = NotificationCenter.default.addObserver(forName: JerkgramAmbientPlane.changed, object: nil, queue: .main) { [weak self] _ in
            self?.schedule()
        }
        subscriptions.add(root.viewControllersSignal.start(next: { [weak self] _ in self?.schedule() }))
        subscriptions.add(root.overlayControllersSignal.start(next: { [weak self] _ in self?.schedule() }))
    }

    private func endNavigation(suspending: Bool = false) {
        finishRecovery()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        navigation?.dispose()
        navigation = nil
        if suspending, let surface, surface.window != nil {
            surface.suspend()
        } else {
            stop()
        }
    }

    deinit {
        subscriptions.dispose()
        endNavigation()
    }

    func schedule() {
        guard settings != nil, !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            guard self.settings != nil else { return }
            self.update()
        }
    }

    private func stop() {
        surface?.removeFromSuperview()
        surface = nil
    }

    // The active notification can precede UIKit restoring the ancestor's
    // visibility. No layout is guaranteed when just its alpha changes.
    private func recoverWhenVisible() {
        guard recovery == nil, recoveryStep < Self.recoveryDelays.count else { return }
        let delay = Self.recoveryDelays[recoveryStep]
        recoveryStep += 1
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recovery = nil
            self.schedule()
        }
        recovery = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func finishRecovery() {
        recovery?.cancel()
        recovery = nil
        recoveryStep = Self.recoveryDelays.count
    }

    private func area(_ owner: ViewController, root: TelegramRootController) -> WinterSettings.Area? {
        // The controller owns only the clipped wallpaper. The surrounding
        // list, including exception editors reached from a profile, is Settings.
        if owner is WinterPreviewController { return .settings }
        if owner === root.accountSettingsController { return .settings }
        if owner is ChatListController { return .lists }
        if owner is ChatController { return .chats }
        if let profile = owner as? PeerInfoScreen {
            let id = profile.peerId
            if id.toInt64() == own { return .own }
            return id.namespace == Namespaces.Peer.CloudChannel || id.namespace == Namespaces.Peer.CloudGroup ? .communities : .others
        }
        if owner is ContactsController || owner is CallListController || owner is NewsScreen { return .main }
        return owner.jerkgramSettingsList != nil ? .settings : nil
    }

    private func update() {
        guard let root, let settings else { stop(); return }
        // The field stays on its original canvas behind menus and sheets.
        // Never attach effects to an unrelated screen in the navigation stack.
        var candidate: ViewController?
        for case let controller as ViewController in root.viewControllers.reversed() {
            let page = (controller as? TabBarController)?.currentController ?? controller
            if area(page, root: root) != nil {
                candidate = page
                break
            }
            switch controller.navigationPresentation {
            case .default, .master: stop(); return
            default: continue
            }
        }
        guard let owner = candidate else { stop(); return }
        guard let area = area(owner, root: root) else { stop(); return }
        guard owner.isViewLoaded else { stop(); recoverWhenVisible(); return }
        // ChatController binds its own SGNY snow only when it owns the wallpaper.
        let external = (owner as? ChatControllerImpl)?.externalWallpaper != nil
        let snow = area == .chats && !external ? Float(0) : settings.snowRate(in: area)
        let flight = settings.flightRate(in: area)
        guard snow > 0 || flight > 0 else { stop(); return }
        let provider = (owner as? JerkgramAmbientProviding) ?? (owner.displayNode as? JerkgramAmbientProviding)
        guard let plane = provider?.jerkgramAmbientPlane else { stop(); recoverWhenVisible(); return }
        let field = surface ?? AmbientSurface(frame: .zero)
        surface = field
        // A chat picker uses ChatListItem's native plate policy without
        // inheriting the independent Chat List scope.
        let list = area == .lists || (area == .settings &&
            (owner is PeerSelectionController || owner is ContactMultiselectionControllerImpl))
        field.attach(to: plane, snow: snow, flight: flight, chat: area == .chats, list: list)
        if field.ready {
            finishRecovery()
        } else {
            recoverWhenVisible()
        }
    }
}

private final class AmbientSurface: UIView {
    private var snow: AmbientSnowSurface?
    private var multiplier: Float = 0
    private var flightRate: Float = 0
    private var emitter: CAEmitterLayer?
    private var installedRate: Float = 0
    private var transferring = false
    private var paused = false
    private var suspended = false
    private(set) var ready = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        translatesAutoresizingMaskIntoConstraints = false
        for name: Notification.Name in [.NSProcessInfoPowerStateDidChange, UIAccessibility.reduceMotionStatusDidChangeNotification, ProcessInfo.thermalStateDidChangeNotification, UIScene.willDeactivateNotification, UIScene.didActivateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private weak var anchor: UIView?
    private var isPreview = false
    private var isChat = false
    private var isList = false

    override func willMove(toSuperview newSuperview: UIView?) {
        if isList, let host = superview { JerkgramAmbientPlane.markList(host, active: false) }
        super.willMove(toSuperview: newSuperview)
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if isList, let host = superview { JerkgramAmbientPlane.markList(host, active: true) }
    }

    func attach(to plane: JerkgramAmbientPlane, snow: Float, flight: Float, chat: Bool = false, preview: Bool = false, list: Bool = false) {
        ready = false
        let host: UIView
        let content: UIView?
        switch plane {
        case let .canvas(view):
            host = view
            content = nil
        case let .below(view):
            guard let parent = view.superview else { removeFromSuperview(); return }
            host = parent
            content = view
        }
        isChat = chat || preview
        multiplier = snow
        flightRate = flight
        if superview !== host || anchor !== content || isPreview != preview || isList != list {
            transferring = true
            removeFromSuperview()
            isList = list
            anchor = content
            isPreview = preview
            // Canvas background is painted by the host. A negative sibling
            // plane keeps later ASDK insertions at index zero above the field.
            layer.zPosition = content == nil ? -1 : 0
            if let content {
                host.insertSubview(self, belowSubview: content)
            } else {
                host.insertSubview(self, at: 0)
            }
            NSLayoutConstraint.activate([
                leadingAnchor.constraint(equalTo: host.leadingAnchor),
                trailingAnchor.constraint(equalTo: host.trailingAnchor),
                topAnchor.constraint(equalTo: host.topAnchor),
                bottomAnchor.constraint(equalTo: preview ? host.bottomAnchor : host.keyboardLayoutGuide.topAnchor)
            ])
            transferring = false
            paused = false
        } else if let content, let index = host.subviews.firstIndex(of: content),
                  index == 0 || host.subviews[index - 1] !== self {
            host.insertSubview(self, belowSubview: content)
        }
        if suspended {
            suspended = false
            paused = false
        }
        update()
    }

    // Pause only the decorative field, never the navigation or profile layers.
    // Resuming in the parent's clock keeps the existing particles in place.
    func suspend() {
        suspended = true
        update()
    }

    private func freeze(_ value: Bool) {
        guard value != (layer.speed == 0) else { return }
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if value {
            let local = layer.convertTime(now, from: nil)
            layer.speed = 0
            layer.timeOffset = local
        } else {
            let parent = layer.superlayer?.convertTime(now, from: nil) ?? now
            layer.beginTime = parent - layer.timeOffset
            layer.timeOffset = 0
            layer.speed = 1
        }
        CATransaction.commit()
    }

    @objc private func changed(_ note: Notification) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.changed(note) }
            return
        }
        if let scene = note.object as? UIWindowScene {
            guard scene === window?.windowScene else { return }
            paused = note.name == UIScene.willDeactivateNotification
        }
        update()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !transferring else { return }
        // A detached host misses didActivate. The new window's scene state
        // now determines visibility, even when the same host is reattached.
        paused = false
        update()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        update()
    }

    private func update() {
        let process = ProcessInfo.processInfo
        var attached = true
        var ancestor = superview
        while let view = ancestor {
            if view.isHidden || view.alpha <= 0.001 { attached = false; break }
            ancestor = view.superview
        }
        let scene = window?.windowScene?.activationState
        // Resigning active is also how iOS snapshots an app for the switcher.
        // Keep the existing particles until foreground exit or a real detach.
        ready = false
        if window != nil, process.thermalState != .critical,
           suspended || paused || scene == .foregroundInactive ||
           (layer.speed == 0 && (!attached || bounds.isEmpty)) {
            freeze(true)
            return
        }
        freeze(false)
        let visible = attached && scene == .foregroundActive && !bounds.isEmpty && process.thermalState != .critical
        ready = visible || process.thermalState == .critical
        if visible && multiplier > 0 {
            let field = snow ?? AmbientSnowSurface()
            if snow == nil {
                snow = field
                insertSubview(field.view, at: 0)
            }
            field.view.alpha = isChat ? 1 : 0.56
            field.layout(size: bounds.size, multiplier: multiplier)
        } else {
            snow?.stop()
            snow?.view.removeFromSuperview()
            snow = nil
        }
        // Retain 209's accessibility opt-out. Low Power Mode uses SGNY's divisor.
        let rate = FlightPolicy.rate(base: flightRate, visible: visible, reduceMotion: UIAccessibility.isReduceMotionEnabled,
                                     lowPower: process.isLowPowerModeEnabled, serious: process.thermalState == .serious)
        if installedRate != rate {
            emitter?.removeFromSuperlayer()
            emitter = nil
            installedRate = 0
        }
        guard rate > 0 else { return }
        if emitter == nil {
            guard let texture = Self.plane else {
                return
            }
            // Swiftgram SGNY lightning, 04e310c425b89525d6b21afd64ce3045c21fb98e.
            let particles = CAEmitterLayer()
            particles.backgroundColor = UIColor.clear.cgColor
            particles.emitterShape = .circle
            particles.emitterMode = .surface
            particles.renderMode = .oldestLast
            let cell = CAEmitterCell()
            cell.contents = texture
            cell.name = "lightning"
            cell.scale = 0.15
            cell.scaleRange = 0.25
            cell.birthRate = rate
            cell.lifetime = 55.0
            cell.velocity = 1.0
            cell.velocityRange = -1.5
            cell.xAcceleration = 0.33
            cell.yAcceleration = 1.0
            cell.emissionRange = .pi
            cell.spin = -28.6 * (.pi / 180.0)
            cell.spinRange = 57.2 * (.pi / 180.0)
            cell.color = UIColor.white.withAlphaComponent(0.58).cgColor
            particles.emitterCells = [cell]
            layer.addSublayer(particles)
            emitter = particles
            installedRate = rate
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitter?.emitterPosition = CGPoint(x: 0.0, y: -bounds.height / 8.0)
        emitter?.emitterSize = CGSize(width: bounds.width * 1.5, height: bounds.height)
        emitter?.frame = bounds
        CATransaction.commit()
    }

    // The reference mask has a 24 pt canvas, 889/1024 visible height.
    // AboutPlane's icon artboard has built-in padding. Fit its 413 x 371 ink
    // uniformly, centred on the same canvas. No change to the bundled vector.
    private static let plane: CGImage? = {
        guard let source = UIImage(bundleImageName: "Jerkgram/Settings/AboutPlane") else { return nil }
        let unit: CGFloat = 24 * 889 / (1024 * 413)
        let destination = CGRect(x: 12 - 512.5 * unit, y: 12 - 530.5 * unit,
                                 width: 1024 * unit, height: 1024 * unit)
        return UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
            source.withTintColor(.white, renderingMode: .alwaysOriginal).draw(in: destination)
        }.cgImage
    }()
}

enum FlightPolicy {
    static func rate(base: Float, visible: Bool, reduceMotion: Bool, lowPower: Bool, serious: Bool) -> Float {
        guard visible && !reduceMotion else { return 0 }
        if lowPower { return base / 3 }
        return serious ? base / 2 : base
    }
}

extension SharedAccountContextImpl: WinterPreviewProvider {
    public func winterRenderer(context: AccountContext) -> WinterPreviewRendering {
        return WinterRenderer(context: context)
    }
}

private final class WinterRenderer: WinterPreviewRendering {
    private let context: AccountContext
    private weak var host: UIView?
    private weak var messages: UIView?
    private var surface: AmbientSurface?
    private var trio: WinterTrioView?
    private let previewPair: WinterSettings.Decoration = Bool.random() ? .cross : .wired
    private var selection: WinterSettings.Decoration?
    private var subject: Int64?
    private var frame = CGRect.zero
    private var settings: WinterSettings?
    private var visible = false
    private var focused = false
    private var active = false
    private let lifetime = MetaDisposable()

    init(context: AccountContext) {
        self.context = context
        lifetime.set((combineLatest(context.sharedContext.activeAccountContexts, context.sharedContext.applicationBindings.applicationInForeground,
                                    context.sharedContext.appLockContext.isPasscodeLocked)
        |> deliverOnMainQueue).start(next: { [weak self] accounts, foreground, locked in
            guard let self else { return }
            self.active = foreground && !locked && accounts.primary === self.context
            self.refresh()
        }))
    }

    deinit { lifetime.dispose() }

    func focus(_ value: Bool) {
        focused = value
        refresh()
    }

    func updateEffects(_ settings: WinterSettings) {
        guard self.settings != settings else { return }
        self.settings = settings
        refresh()
    }

    func chat(_ parent: UIView, below bubbles: UIView, visible: Bool) {
        if !visible && host !== parent { return }
        host = parent
        messages = bubbles
        self.visible = visible
        refresh()
    }

    func posterFrame(avatar: CGRect, choice: WinterSettings.Decoration) -> CGRect {
        return WinterTrioView.previewPosterFrame(avatar: avatar, choice: choice)
    }

    func profile(_ parent: UIView, avatar: CGRect, subject: Int64?, viewport: CGRect, choice: WinterSettings.Decoration?) {
        if viewport.isNull && host !== parent { return }
        // The visibility test and player share one concrete draw for this preview.
        let choice = choice == .pair ? self.previewPair : choice
        let visible = choice.map { WinterTrioView.previewVisible(avatar: avatar, viewport: viewport, choice: $0) } ?? false
        if host === parent, subject == self.subject, choice == selection, frame == avatar, self.visible == visible {
            if visible { trio?.previewScrolled() }
            return
        }
        if subject != self.subject || choice != selection || host !== parent {
            trio?.setFocused(false)
            trio?.removeFromSuperview()
            trio = nil
        }
        host = parent
        self.subject = subject
        frame = avatar
        self.visible = visible
        selection = choice
        refresh()
    }

    private func refresh() {
        guard let host, active, visible, focused || host.window != nil else {
            surface?.removeFromSuperview()
            surface = nil
            trio?.setFocused(false)
            return
        }
        if let settings, let messages, messages.superview === host {
            guard settings.mode != .off else {
                surface?.removeFromSuperview()
                surface = nil
                return
            }
            let field = surface ?? AmbientSurface(frame: .zero)
            surface = field
            field.attach(to: .below(messages), snow: settings.snowRate(in: .chats), flight: settings.flightRate(in: .chats), preview: true)
        } else if let selection, frame.width > 0 {
            let view = trio ?? WinterTrioView(context: context, peer: context.account.peerId.toInt64(), preview: .single(selection))
            if trio == nil {
                trio = view
                host.addSubview(view)
            }
            view.update(center: frame.center, diameter: frame.width, visibility: 1, expansion: 0,
                        transitioning: false, ring: false, available: true)
            view.setFocused(focused, visibleBehindOverlay: !focused)
        }
    }
}
