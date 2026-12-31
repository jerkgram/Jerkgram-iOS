import AccountContext
import Dispatch
import PeerMessagesMediaPlaylist
import UIKit
import TelegramUIPreferences

/// A route from Telegram's tapAction. The panel remains entirely Telegram's,
/// including its scroll node, accessibility, scrubber and rate control.
@MainActor
public final class TideHeader {
    private static let retryObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
    ) { _ in
        Task { @MainActor in LyricDesk.retryDenials() }
    }
    private static let peers = NSHashTable<TideHeader>.weakObjects()
    private nonisolated static let coverageChanged = Notification.Name("jerkgram.musicPlayer.coverageChanged")
    let session: TelegramSession
    /// The tab bar borrows this route's transport and verified labels. It
    /// never creates a second player or activates lyrics/field analysis.
    public var panelChanged: (() -> Void)?
    var panelActive: Bool { attached && visible && panelChanged != nil }
    private weak var screen: PlayerScreen? {
        didSet {
            if (oldValue == nil) != (screen == nil) {
                NotificationCenter.default.post(name: Self.coverageChanged, object: session.presenter)
            }
        }
    }

    /// The over-full-screen presentation need not deliver viewDidDisappear
    /// to the profile. Pause its music analysis for exactly this interval.
    /// Registration and all notifications originate on the main queue.
    public static func observeMusicCoverage(context: AccountContext, update: @escaping (Bool) -> Void) -> NSObjectProtocol {
        // Only the account identity crosses the notification boundary. The
        // weak account and UI callback stay confined to the main actor.
        let owner = ObjectIdentifier(context)
        let refresh: @MainActor @Sendable () -> Void = { [weak context] in
            guard let context else { return }
            update(peers.allObjects.contains { $0.session.presenter === context && $0.screen != nil })
        }
        let token = NotificationCenter.default.addObserver(forName: coverageChanged, object: nil, queue: nil) { note in
            guard let subject = note.object as AnyObject?, ObjectIdentifier(subject) == owner else { return }
            MainActor.assumeIsolated { refresh() }
        }
        refresh()
        return token
    }
    private var pending: (item: SharedMediaPlaylistItem, deadline: DispatchTime, retry: () -> Void)?
    private var visible = false
    private var attached = false
    private var direct: (() -> Void)?

    public init(context: AccountContext, presenter: AccountContext? = nil) {
        let presenter = presenter ?? context
        session = Self.peers.allObjects.first(where: {
            $0.session.context === context && $0.session.presenter === presenter
        })?.session ?? TelegramSession(context: context, presenter: presenter)
        Self.peers.add(self)
        session.changed = { [weak session] in
            guard let session else { return }
            session.publishMusic()
            for route in TideHeader.peers.allObjects where route.session === session && route.attached {
                route.update()
            }
        }
        _ = Self.retryObserver
        NotificationCenter.default.addObserver(self, selector: #selector(preferenceChanged), name: JerkgramMusicPlayer.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resign), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(enterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    public func matches(_ context: AccountContext) -> Bool { session.context === context }

    public func setVisible(_ value: Bool) {
        guard visible != value else { return }
        visible = value
        // The global panel can disappear briefly during playlist loading.
        // The presented controller then owns this route until dismissal.
        if visible { resume() } else if screen == nil { suspend() }
    }

    @objc private func preferenceChanged() {
        if JerkgramMusicPlayer.isEnabled {
            resume()
        } else {
            screen?.close(immediate: true)
            suspend()
        }
    }

    @objc private func resume() {
        guard JerkgramMusicPlayer.isEnabled, visible || screen != nil,
              UIApplication.shared.applicationState == .active else { return }
        if attached {
            session.setForeground(true)
            return
        }
        attached = true
        session.attach()
        session.setForeground(true)
        if panelActive {
            session.setPreviewing(true)
            panelChanged?()
        }
    }

    @objc private func resign() {
        pending = nil
        direct = nil
        if screen != nil || panelActive {
            session.interruptPresentation()
        } else {
            suspend()
        }
    }

    @objc private func enterBackground() {
        guard attached else { return }
        if screen != nil { session.setForeground(false) } else { suspend() }
    }

    private func suspend() {
        attached = false
        pending = nil
        direct = nil
        let routes = Self.peers.allObjects.filter { $0.attached && $0.session === session }
        if routes.isEmpty { session.detach() }
        if panelChanged != nil {
            session.setPreviewing(routes.contains { $0.panelActive })
            panelChanged?()
        }
    }

    private func update() {
        panelChanged?()
        if let direct { direct(); return }
        guard let pending else {
            screen?.update()
            return
        }
        guard DispatchTime.now() < pending.deadline else {
            TideProbe.event("RouteExpired")
            self.pending = nil
            return
        }
        switch session.route(for: pending.item, deadline: pending.deadline) {
        case .waiting:
            return
        case .stale:
            self.pending = nil
        case .tide:
            self.pending = nil
            pending.retry()
        }
    }

    private func releaseScreen() {
        screen = nil
        session.setExpanded(false)
        if !visible && attached { suspend() }
    }

    /// Consume repeat taps while a screen owns this session. A cold tap
    /// retries the original panel action once the access decision arrives.
    public func open(item: SharedMediaPlaylistItem, in window: UIWindow?, retry: @escaping () -> Void) -> Bool {
        guard JerkgramMusicPlayer.isEnabled, attached, visible, session.active,
              UIApplication.shared.applicationState == .active else {
            TideProbe.event("RouteInactive")
            return false
        }
        for route in Self.peers.allObjects {
            if route.screen != nil { TideProbe.event("RouteExisting"); return true }
            route.pending = nil
            if route !== self, route.direct != nil { route.setVisible(false) }
        }
        guard let window, let root = window.rootViewController, root.viewIfLoaded?.window === window else {
            TideProbe.event("RouteNoWindow")
            return false
        }
        if root.presentedViewController is PlayerScreen { TideProbe.event("RouteExisting"); return true }
        guard root.presentedViewController == nil else { TideProbe.event("RouteBusy"); return false }
        switch session.route(for: item) {
        case .stale:
            TideProbe.event("RouteChanged")
            return false
        case .waiting:
            // Bound the entire wait, including repeated loading and the first
            // protection snapshot. No delayed fallback after the tap expires.
            TideProbe.event("RouteWaiting")
            let deadline = DispatchTime.now() + .seconds(2)
            pending = (item, deadline, { [weak window, weak root] in
                guard let window, let root, window.rootViewController === root,
                      root.viewIfLoaded?.window === window, root.presentedViewController == nil,
                      UIApplication.shared.applicationState == .active else { return }
                retry()
            })
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                if self?.pending?.deadline == deadline {
                    TideProbe.event("RouteExpired")
                    self?.pending = nil
                }
            }
            return true
        case .tide:
            TideProbe.event("RouteTide")
        }
        let controller = PlayerScreen(session: session)
        screen = controller
        window.endEditing(true)
        guard JerkgramMusicPlayer.isEnabled, attached, visible, session.active, session.route(for: item) == .tide,
              UIApplication.shared.applicationState == .active, window.rootViewController === root,
              root.viewIfLoaded?.window === window, root.presentedViewController == nil else {
            TideProbe.event("RouteCancelled")
            releaseScreen()
            return true
        }
        controller.didDismiss = { [self] in releaseScreen() }
        root.present(controller, animated: false)
        guard controller.presentingViewController != nil else {
            TideProbe.event("RouteFailed")
            controller.didDismiss = nil
            releaseScreen()
            return false
        }
        return true
    }
}

// These Telegram hosts own independent tap actions. They have no Tide
// lifetime until a tap. Own a temporary route only through the handshake,
// then the presented controller owns it exactly like a disappearing panel.
public extension TideHeader {
    // Older untagged documents are launched as .file by OpenChatMessage.
    // They share Telegram's music player, but a document type alone is
    // never enough to authorize a music route.
    nonisolated static func supports(_ kind: MediaManagerPlayerType, item: SharedMediaPlaylistItem) -> Bool {
        guard kind == .music || kind == .file, let data = item.playbackData,
              data.type == .music, case .telegramFile(_, _, false) = data.source else { return false }
        return true
    }

    // Keep Tide's main-queue document comparison local to music presentation.
    nonisolated static func sameMusicItem(_ lhs: SharedMediaPlaylistItem, _ rhs: SharedMediaPlaylistItem) -> Bool {
        guard lhs.id.isEqual(to: rhs.id) else { return false }
        if arePlaylistItemsEqual(lhs, rhs) { return true }
        guard JerkgramMusicPlayer.isEnabled else { return false }
        return MainActor.assumeIsolated {
            guard let a = lhs as? MessageMediaPlaylistItem, let b = rhs as? MessageMediaPlaylistItem else { return false }
            return TelegramSession.renewedReference(a, b)
        }
    }

    nonisolated static var hasPresentedPlayer: Bool {
        MainActor.assumeIsolated { peers.allObjects.contains { $0.screen != nil } }
    }

    nonisolated static func presentMusic(context: AccountContext, item: SharedMediaPlaylistItem? = nil,
                                         profile: PeerMessagesPlaylistLocation? = nil, in window: UIWindow?,
                                         isCurrent: @escaping () -> Bool = { true },
                                         native: @escaping () -> Void) {
        MainActor.assumeIsolated {
            guard !hasPresentedPlayer, isCurrent() else { return }
            guard JerkgramMusicPlayer.isEnabled else {
                native()
                return
            }
            guard UIApplication.shared.applicationState == .active else { return }
            guard let window, window.rootViewController != nil else { return }
            for peer in peers.allObjects {
                peer.pending = nil
                if peer.direct != nil { peer.setVisible(false) }
            }
            let route = TideHeader(context: context)
            route.setVisible(true)
            let deadline = DispatchTime.now() + .seconds(3)
            route.direct = { [weak route, weak window] in
                guard let route, let window, route.attached, route.visible, DispatchTime.now() < deadline,
                      UIApplication.shared.applicationState == .active, !route.session.waitingForPlayback else { return }
                guard isCurrent() else { route.setVisible(false); return }
                guard let target = item ?? route.session.itemForProfile(profile) else { return }
                let decision = route.session.route(for: target, deadline: deadline)
                if decision == .waiting { return }
                route.direct = nil
                defer { route.setVisible(false) }
                if decision == .stale { return }
                _ = route.open(item: target, in: window, retry: {})
            }
            route.update()
            // Deliberately retain this short-lived route through the first
            // transport and access snapshots. An expired tap never navigates.
            DispatchQueue.main.asyncAfter(deadline: deadline) {
                if route.direct != nil { route.setVisible(false) }
            }
        }
    }
}
