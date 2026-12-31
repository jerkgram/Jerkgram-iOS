import AVFoundation
import UIKit
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import AvatarNode
import WallpaperBackgroundNode
import AsyncDisplayKit
import Display

/// One typed, unclipped avatar for the visible profile and overlapping
/// settings pages. A completed load has no ongoing MediaBox subscription.
final class ProfileCompactPhoto {
    // Keep only the last completed, unclipped still between the round and
    // expanded layouts and a quick return. Never retain a subscription or
    // its account, and let the system discard the still under pressure.
    private final class LastStill {
        weak var context: AccountContext?
        let peerId: EnginePeer.Id
        let resourceId: String
        let image: UIImage

        init(_ photo: ProfileCompactPhoto, image: UIImage) {
            self.context = photo.context
            self.peerId = photo.peerId
            self.resourceId = photo.resourceId
            self.image = image
        }
    }

    private static let recent = NSCache<NSString, LastStill>()
    private weak var context: AccountContext?
    private let peerId: EnginePeer.Id
    private let resourceId: String
    private(set) var image: UIImage?
    private var observation: Disposable?
    private let observers = Bag<() -> Void>()

    init(context: AccountContext, peer: EnginePeer, representation: TelegramMediaImageRepresentation) {
        self.context = context
        self.peerId = peer.id
        self.resourceId = representation.resource.id.stringRepresentation
        if let still = Self.recent.object(forKey: "last"), still.context === context,
           still.peerId == self.peerId, still.resourceId == self.resourceId {
            self.image = still.image
            return
        }
        let account = context.account
        let signal = deferred { () -> Signal<(UIImage, UIImage)?, NoError> in
            return peerAvatarImage(account: account, peerReference: PeerReference(peer), authorOfMessage: nil,
                representation: representation, displayDimensions: CGSize(width: 360.0, height: 360.0),
                clipStyle: .none, completeOnly: true) ?? .complete()
        }
        self.observation = (signal
        |> runOn(Queue.concurrentDefaultQueue())
        |> take(1)
        |> deliverOnMainQueue).startStrict(next: { [weak self] images in
            guard let self, let images else { return }
            self.image = images.0
            Self.recent.setObject(LastStill(self, image: images.0), forKey: "last")
            for update in self.observers.copyItems() {
                update()
            }
        })
    }

    func matches(context: AccountContext, peer: EnginePeer, resourceId: String) -> Bool {
        return self.context === context && self.peerId == peer.id && self.resourceId == resourceId
    }

    func observe(_ update: @escaping () -> Void) -> Disposable {
        let index = self.observers.add(update)
        return ActionDisposable { [weak self] in
            self?.observers.remove(index)
        }
    }

    deinit {
        self.observation?.dispose()
    }
}

/// A visible primary profile's contribution behind its native scroll content.
/// Expanded photos come from their current page. Video stays on the native
/// player. A personal wallpaper keeps one backdrop while its still is loaded.
public final class ProfilePrimaryMaterial {
    private typealias Style = JerkgramGlassPreference.Style

    private let context: AccountContext
    private let settings: Bool
    private let settingsChild: Bool
    private weak var videoOwner: AnyObject?
    private var videoUse: Disposable?
    private var requestedOwner = false

    private func releaseVideoOwner() {
        self.videoOwner = nil
        let use = self.videoUse
        self.videoUse = nil
        use?.dispose()
    }

    public func useSettingsVideo(owner: AnyObject, acquire: () -> Disposable) {
        guard self.settingsChild, self.active, let style = self.style,
              style.animated, !style.reduced, !UIAccessibility.isReduceMotionEnabled,
              !UIAccessibility.isReduceTransparencyEnabled, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        self.requestedOwner = true
        if self.videoOwner !== owner {
            self.releaseVideoOwner()
            self.videoOwner = owner
            self.videoUse = acquire()
        }
    }
    private let sourcePeerId: EnginePeer.Id?

    // Ordinary settings belong to the current account. A decoration or
    // export sheet borrows exactly the profile which opened it, even when
    // the reusable underlying page later changes its displayed peer.
    private func acceptsSource(_ peerId: EnginePeer.Id?) -> Bool {
        guard let peerId else { return false }
        return !self.settings || peerId == (self.sourcePeerId ?? self.context.account.peerId)
    }

    private weak var settingsImages: ProfileSettingsImageSource?
    private var settingsObservation: Disposable?
    private let refresh: (ProfilePrimaryMaterial) -> Void
    private var master: Disposable?
    private var observers: [NSObjectProtocol] = []
    private var style: Style?
    private var mountedPeerId: EnginePeer.Id?
    private var surface: ProfileMaterialSurface?
    private var wallpaperTheme: ProfileWallpaperTheme?
    private var wallpaperStill: ProfileWallpaperStill?
    private var wallpaperSurface: ProfileWallpaperSurface?
    public var onMountedChanged: (() -> Void)?
    public private(set) var allowsPaneBlur = false
    public var isMounted: Bool { self.surface != nil || self.wallpaperSurface != nil }
    public private(set) var mountedView: UIView?
    // A visible page keeps its static backdrop while the app is suspended.
    // A pending wallpaper already has a themed fill.
    public var mountedStyle: JerkgramGlassPreference.Style? {
        return self.isMounted ? self.style : nil
    }
    private var foreground: Disposable?
    private var active = false
    private var pageRefreshQueued = false
    private weak var watchedPage: TransformImageNode?
    private var posterObservation: Disposable?
    private var requestedPage = false
    private var requestedCompact = false
    private var compactPhoto: ProfileCompactPhoto?
    private var compactObservation: Disposable?
    private weak var avatarVideo: UniversalVideoNode?
    private var compactVideo: ProfileAvatarVideoView?

    /// Build203 mirrors the first page in the collapsed circle even when
    /// the backdrop uses a palette or a wallpaper. This is separate from
    /// the switch for animating the background itself.
    public func updateCompactVideo(in host: UIView?, peer: EnginePeer?, source: @autoclosure () -> UniversalVideoNode?) {
        let eligible = self.active && self.style != nil && host != nil && self.acceptsSource(peer?.id)
            && !UIAccessibility.isReduceTransparencyEnabled && !UIAccessibility.isReduceMotionEnabled
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
        self.compactVideo = ProfileAvatarVideoView.mount(
            self.compactVideo, in: host, source: eligible ? source() : nil, context: self.context, peer: peer, circular: true
        )
    }

    public func offerAvatarVideo(_ source: @autoclosure () -> UniversalVideoNode?) {
        guard let style = self.style, style.animated, !style.reduced, !UIAccessibility.isReduceMotionEnabled,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        self.avatarVideo = source()
    }

    public init(context: AccountContext, settings: Bool = false, settingsChild: Bool = false, settingsImages: ProfileSettingsImageSource? = nil, sourcePeerId: EnginePeer.Id? = nil, refresh: @escaping (ProfilePrimaryMaterial) -> Void) {
        self.context = context
        self.refresh = refresh
        self.settings = settings
        self.settingsChild = settingsChild
        self.sourcePeerId = sourcePeerId
        self.settingsImages = settingsImages
        let styles = settings ? context.jerkgramGlass.settingsStyles : context.jerkgramGlass.styles
        self.master = (styles
        |> deliverOnMainQueue).startStrict(next: { [weak self] style in
            self?.setStyle(style)
        })
    }

    deinit {
        self.master?.dispose()
        self.setStyle(nil)
    }

    private func setStyle(_ style: Style?) {
        if let style {
            let previous = self.style
            let wasMounted = self.isMounted
            self.style = style
            if let previous {
                if !self.active && previous != style {
                    self.suspend()
                    return
                }
                self.refreshIfNeeded()
                if previous.avatar != style.avatar, wasMounted, self.isMounted {
                    self.onMountedChanged?()
                }
                return
            }
            let center = NotificationCenter.default
            for name in [UIAccessibility.reduceTransparencyStatusDidChangeNotification, UIAccessibility.reduceMotionStatusDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
                self.observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.refreshIfNeeded()
                })
            }
            self.foreground = (self.context.sharedContext.applicationBindings.applicationInForeground
            |> distinctUntilChanged
            |> deliverOnMainQueue).startStrict(next: { [weak self] visible in
                guard let self else { return }
                self.active = visible
                if visible {
                    self.refreshIfNeeded()
                } else {
                    self.suspend(keepingBackdrop: true)
                }
            })
        } else {
            self.foreground?.dispose()
            self.foreground = nil
            self.active = false
            for observer in self.observers {
                NotificationCenter.default.removeObserver(observer)
            }
            self.observers.removeAll()
            self.style = nil
            self.suspend()
        }
    }

    private func suspend(keepingBackdrop: Bool = false) {
        self.releaseVideoOwner()
        self.avatarVideo = nil
        self.compactVideo?.removeFromSuperview()
        self.compactVideo = nil
        self.settingsObservation?.dispose()
        self.settingsObservation = nil
        guard keepingBackdrop, self.isMounted, self.style != nil, !UIAccessibility.isReduceTransparencyEnabled else {
            self.clear()
            return
        }
        // The list and cover are still translucent in the app switcher.
        // Keep their host and static colors, never a live output or request.
        self.stopWatchingPage()
        self.stopWatchingCompact()
        self.wallpaperTheme = nil
        if self.wallpaperStill?.image == nil { self.wallpaperStill = nil }
        self.mountedView?.layer.removeAnimation(forKey: "profile.dissolve")
        self.surface?.suspend()
        self.wallpaperSurface?.suspend()
    }

    public func refreshIfNeeded() {
        guard self.style != nil else { return }
        guard !UIAccessibility.isReduceTransparencyEnabled else {
            self.suspend()
            return
        }
        guard self.active else { return }
        // Keep this alive while the peer is still loading, even if there
        // is not yet a surface to mount. Re-read the current source once.
        if self.settingsObservation == nil, let settingsImages = self.settingsImages {
            self.settingsObservation = settingsImages.observe { [weak self] in
                self?.pageChanged()
            }
        }
        self.requestedPage = false
        self.requestedCompact = false
        let mounted = self.isMounted
        let previousBlur = self.allowsPaneBlur
        self.allowsPaneBlur = !ProcessInfo.processInfo.isLowPowerModeEnabled
        self.refresh(self)
        if self.isMounted && (!mounted || previousBlur != self.allowsPaneBlur) {
            self.onMountedChanged?()
        }
        if !self.requestedPage {
            self.stopWatchingPage()
        }
        if !self.requestedCompact {
            self.stopWatchingCompact()
        }
    }

    public func compactStill(for peer: EnginePeer, sharing source: ProfileSettingsImageSource?) -> UIImage? {
        guard self.active, !peer.isDeleted, !peer.isCopyProtectionEnabled,
              let representation = peer.profileImageRepresentations.last else { return nil }
        self.requestedCompact = true
        let id = representation.resource.id.stringRepresentation
        if let current = self.compactPhoto, current.matches(context: self.context, peer: peer, resourceId: id) {
            source?.compactPhoto = current
            return current.image
        }
        self.stopWatchingCompact()
        let current: ProfileCompactPhoto
        if let shared = source?.compactPhoto, shared.matches(context: self.context, peer: peer, resourceId: id) {
            current = shared
        } else {
            current = ProfileCompactPhoto(context: self.context, peer: peer, representation: representation)
            source?.compactPhoto = current
        }
        self.compactPhoto = current
        self.compactObservation = current.observe { [weak self] in
            self?.pageChanged()
        }
        return current.image
    }

    private func stopWatchingCompact() {
        self.compactObservation?.dispose()
        self.compactObservation = nil
        self.compactPhoto = nil
    }

    /// The native pager reports an index before installing its new item.
    /// Resolve the selected node once the pager has finished that turn, never
    /// retain a page (or its image) in a queued callback.
    public func pageChanged() {
        guard self.active, !self.pageRefreshQueued else { return }
        self.pageRefreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pageRefreshQueued = false
            self.refreshIfNeeded()
        }
    }

    public func selectedStill(_ node: TransformImageNode, poster: @autoclosure () -> UIImage?, observe: (@escaping () -> Void) -> Disposable) -> UIImage? {
        guard self.observePage(node, observe: observe) else { return nil }
        return poster()
    }

    public func observePage(_ node: TransformImageNode, observe: (@escaping () -> Void) -> Disposable) -> Bool {
        guard self.active, !node.captureProtected else { return false }
        self.requestedPage = true
        if self.watchedPage !== node {
            self.stopWatchingPage()
            self.watchedPage = node
            self.posterObservation = observe { [weak self, weak node] in
                guard let self, let node, self.watchedPage === node else { return }
                self.pageChanged()
            }
        }
        return true
    }

    private func stopWatchingPage() {
        self.posterObservation?.dispose()
        self.posterObservation = nil
        self.watchedPage = nil
    }

    private func clear() {
        self.wallpaperTheme = nil
        self.wallpaperStill = nil
        self.unmount()
    }

    private func unmount() {
        self.releaseVideoOwner()
        let mounted = self.isMounted
        self.mountedPeerId = nil
        self.mountedView?.removeFromSuperview()
        self.mountedView = nil
        self.stopWatchingCompact()
        self.stopWatchingPage()
        self.surface?.removeFromSuperview()
        self.surface = nil
        self.wallpaperSurface?.removeFromSuperview()
        self.wallpaperSurface = nil
        if mounted { self.onMountedChanged?() }
    }

    // A reused list or profile can replace its native background host or
    // reorder the scroll view without replacing the underlying media.
    static func mount(_ view: UIView, in host: UIView, below anchor: UIView?) {
        if view.superview !== host {
            view.frame = host.bounds
        } else if let anchor {
            let children = host.subviews
            if let i = children.firstIndex(of: view), let j = children.firstIndex(of: anchor), i < j {
                return
            }
        } else {
            return
        }
        if let anchor {
            host.insertSubview(view, belowSubview: anchor)
            // The classic profile and ambient effects share the scroll anchor.
            JerkgramAmbientPlane.invalidate()
        } else {
            host.addSubview(view)
        }
    }

    public func update(host: UIView, below: UIView? = nil, peer: EnginePeer?, cachedData: EngineCachedPeerData?, theme: PresentationTheme, avatar: @autoclosure () -> UIImage?) {
        guard self.active, !UIAccessibility.isReduceTransparencyEnabled, let style = self.style, let peer,
              self.acceptsSource(peer.id),
              below == nil || below?.superview === host else {
            self.clear()
            return
        }
        let samePeer = self.mountedPeerId == peer.id
        self.mountedPeerId = peer.id
        let reduced = style.reduced || ProcessInfo.processInfo.isLowPowerModeEnabled
        // Only the material changes. The header, scrolling content and
        // decorations stay outside the transition, including on expansion.
        let backdrop: UIView
        if let current = self.mountedView {
            backdrop = current
        } else {
            backdrop = UIView(frame: host.bounds)
            backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            backdrop.isUserInteractionEnabled = false
            self.mountedView = backdrop
        }
        Self.mount(backdrop, in: host, below: below)
        let animate = samePeer && !peer.isDeleted && !peer.isCopyProtectionEnabled && !reduced
            && !UIAccessibility.isReduceMotionEnabled && backdrop.window != nil
        if !animate { backdrop.layer.removeAnimation(forKey: "profile.dissolve") }
        // A supplied personal wallpaper takes precedence over the avatar.
        // Never show a previous peer's still while the next file is pending.
        var wallpaper = self.settings ? nil : ((cachedData as? CachedUserData)?.wallpaper ?? (cachedData as? CachedChannelData)?.wallpaper)
        let personal = wallpaper != nil
        if case let .emoticon(symbol)? = wallpaper {
            let base = theme.referenceTheme.baseTheme
            if self.wallpaperTheme?.peerId != peer.id || self.wallpaperTheme?.base != base || self.wallpaperTheme?.emoticon != symbol {
                self.wallpaperTheme = ProfileWallpaperTheme(context: self.context, peerId: peer.id, emoticon: symbol, base: base, refresh: { [weak self] in
                    self?.pageChanged()
                })
            }
            wallpaper = self.wallpaperTheme?.wallpaper
        } else {
            self.wallpaperTheme = nil
        }
        if let wallpaper, let resource = ProfileWallpaperStill.resource(wallpaper) {
            // A document id omits its slug and size. Invalidate a deferred
            // download if the server updates eligibility for the same id.
            if self.wallpaperStill?.peerId != peer.id || self.wallpaperStill?.resourceId != resource.id.stringRepresentation ||
               self.wallpaperStill?.download != ProfileWallpaperStill.downloadKey(wallpaper) {
                self.wallpaperStill = ProfileWallpaperStill(context: self.context, peerId: peer.id, resource: resource, wallpaper: wallpaper, refresh: { [weak self] in
                    self?.refreshIfNeeded()
                })
            }
            self.wallpaperStill?.setFetchAllowed(!reduced)
        } else {
            self.wallpaperStill = nil
        }
        if let wallpaper, self.wallpaperStill == nil,
           let value = ProfileWallpaperSurface.generated(wallpaper, staticOnly: !style.animated || reduced || UIAccessibility.isReduceMotionEnabled) {
            if animate && self.surface != nil { ProfileMaterialSurface.dissolve(backdrop.layer) }
            self.surface?.removeFromSuperview()
            self.surface = nil
            let view: ProfileWallpaperSurface
            if samePeer, let current = self.wallpaperSurface {
                view = current
            } else {
                self.wallpaperSurface?.removeFromSuperview()
                view = ProfileWallpaperSurface(frame: backdrop.bounds, context: self.context)
                self.wallpaperSurface = view
            }
            let pattern: TelegramWallpaper.File?
            if case let .file(file) = wallpaper, file.isPattern, ProfilePatternOverlay.intensity(file.settings) != 0 {
                pattern = file
            } else {
                pattern = nil
            }
            Self.mount(view, in: backdrop, below: nil)
            view.update(context: self.context, wallpaper: value, pattern: pattern, theme: theme, tint: style.tint, animated: animate)
            return
        }
        if animate && self.wallpaperSurface != nil { ProfileMaterialSurface.dissolve(backdrop.layer) }
        self.wallpaperSurface?.removeFromSuperview()
        self.wallpaperSurface = nil
        let dark = theme.overallDarkAppearance
        let palette: (UIColor, UIColor)?
        if let status = peer.emojiStatus, case let .starGift(_, _, _, _, _, inner, outer, _, _) = status.content {
            palette = (UIColor(rgb: UInt32(bitPattern: inner)), UIColor(rgb: UInt32(bitPattern: outer)))
        } else if let color = peer.effectiveProfileColor {
            let colors = self.context.peerNameColors.getProfile(color, dark: dark)
            palette = (colors.main, colors.secondary ?? colors.main)
        } else {
            palette = nil
        }

        self.avatarVideo = nil
        self.requestedOwner = false
        let photo = personal ? self.wallpaperStill?.image : (style.avatar || palette == nil ? avatar() : nil)
        let colors: (UIColor, UIColor)
        if photo != nil {
            // Profile / initials palettes belong to the placeholder only.
            let base = theme.list.blocksBackgroundColor
            colors = (base, base)
        } else if personal {
            // Mount immediately, without falling through to initials or an
            // unrelated portrait. The same view receives the decoded image.
            let values: [UInt32]
            switch wallpaper {
            case let .image(_, settings)?: values = settings.colors
            case let .file(file)?: values = file.settings.colors
            default: values = []
            }
            let first = values.first.map { UIColor(argb: $0) } ?? theme.list.itemBlocksBackgroundColor
            colors = (first, values.last.map { UIColor(argb: $0) } ?? first)
        } else if (style.avatar || palette == nil), !peer.isDeleted, !peer.isCopyProtectionEnabled,
                  !peer.profileImageRepresentations.isEmpty {
            // A pending photo must not flash the initials or Premium colour.
            let base = theme.list.itemBlocksBackgroundColor
            colors = (base, base)
        } else if let palette {
            colors = palette
        } else {
            let placeholder = calculateAvatarColors(context: self.context, explicitColorIndex: nil, peerId: peer.id, nameColor: peer.nameColor, icon: .none, theme: theme)
            let fallback = theme.list.blocksBackgroundColor
            colors = (placeholder.first ?? fallback, placeholder.last ?? fallback)
        }

        let surface: ProfileMaterialSurface
        if let existing = self.surface {
            surface = existing
        } else {
            surface = ProfileMaterialSurface(frame: backdrop.bounds)
            self.surface = surface
        }
        Self.mount(surface, in: backdrop, below: nil)
        surface.update(photo: photo, colors: colors, theme: theme, tint: style.tint, reduced: reduced, animated: animate)
        let animated = ProfileMaterialSurface.allowsAnimation(enabled: style.animated, hasPoster: photo != nil, reduced: reduced, reduceMotion: UIAccessibility.isReduceMotionEnabled)
        if !self.requestedOwner || !animated || peer.isDeleted || peer.isCopyProtectionEnabled {
            self.releaseVideoOwner()
        }
        surface.setVideo(animated ? self.avatarVideo : nil, context: self.context, peer: peer)
        self.avatarVideo = nil
    }
}

final class ProfileWallpaperSurface: UIView {
    private let node: WallpaperBackgroundNode
    private let shade = CALayer()
    private var pattern: ProfilePatternOverlay?
    private var wallpaper: TelegramWallpaper?
    private weak var theme: PresentationTheme?
    private var tint = false

    static func generated(_ wallpaper: TelegramWallpaper, staticOnly: Bool) -> TelegramWallpaper? {
        switch wallpaper {
        case .color:
            return wallpaper
        case let .file(file) where file.isPattern && !file.settings.colors.isEmpty:
            // Pass only the palette to the native node so a decorative
            // profile never initiates a pattern download.
            return self.generated(.gradient(.init(id: nil, colors: file.settings.colors, settings: file.settings)), staticOnly: staticOnly)
        case var .gradient(gradient) where !gradient.colors.isEmpty:
            if staticOnly { gradient.settings.motion = false }
            gradient.settings.blur = false
            return .gradient(gradient)
        default:
            return nil
        }
    }

    init(frame: CGRect, context: AccountContext) {
        self.node = createWallpaperBackgroundNode(context: context, forChatDisplay: false)
        super.init(frame: frame)
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.clipsToBounds = true
        self.isUserInteractionEnabled = false
        self.accessibilityElementsHidden = true
        self.addSubview(self.node.view)
        self.layer.addSublayer(self.shade)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func suspend() {
        if let pattern = self.pattern, pattern.imageView.image == nil {
            pattern.imageView.removeFromSuperview()
            self.pattern = nil
        }
        if let wallpaper = self.wallpaper, let still = Self.generated(wallpaper, staticOnly: true), still != wallpaper {
            self.wallpaper = still
            self.node.update(wallpaper: still, animated: false)
        }
    }

    func update(context: AccountContext, wallpaper: TelegramWallpaper, pattern file: TelegramWallpaper.File?, theme: PresentationTheme, tint: Bool, animated: Bool) {
        let intensity = file.map { ProfilePatternOverlay.intensity($0.settings) } ?? 0
        let inverted = intensity < 0
        let replacePattern = self.pattern?.resourceId != file?.file.resource.id.stringRepresentation || (self.pattern?.inverted ?? false) != inverted
        guard replacePattern || self.wallpaper != wallpaper || self.theme !== theme || self.tint != tint else { return }
        if replacePattern {
            self.pattern?.imageView.removeFromSuperview()
            self.pattern = nil
            if let file {
                let pattern = ProfilePatternOverlay(context: context, file: file, inverted: inverted)
                self.insertSubview(pattern.imageView, aboveSubview: self.node.view)
                self.pattern = pattern
            }
            self.setNeedsLayout()
        }
        self.backgroundColor = inverted ? .black : .clear
        self.node.view.alpha = inverted ? -intensity : 1
        if let file, let pattern = self.pattern, !inverted {
            let brightness = UIColor.average(of: file.settings.colors.map { UIColor(rgb: $0) }).hsb.b
            pattern.imageView.alpha = intensity
            pattern.imageView.tintColor = brightness > 0.3 ? .black : .white
            pattern.imageView.layer.compositingFilter = brightness <= 0.01 ? nil : "softLightBlendMode"
        }
        if self.wallpaper != wallpaper {
            self.wallpaper = wallpaper
            self.node.update(wallpaper: wallpaper, animated: animated)
            self.setNeedsLayout()
        }
        self.theme = theme
        self.tint = tint
        let base = theme.list.blocksBackgroundColor
        var accent = base
        if tint {
            switch wallpaper {
            case let .color(value):
                accent = UIColor(rgb: value)
            case let .gradient(value):
                for (i, color) in value.colors.enumerated() {
                    accent = accent.mixedWith(UIColor(rgb: color), alpha: 1.0 / CGFloat(i + 1))
                }
            default:
                break
            }
        }
        self.shade.backgroundColor = base.mixedWith(accent, alpha: 0.25).withAlphaComponent(0.35).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !self.bounds.isEmpty else { return }
        self.pattern?.imageView.frame = self.bounds
        self.shade.frame = self.bounds
        self.node.frame = self.bounds
        self.node.updateLayout(size: self.bounds.size, displayMode: .aspectFill, transition: .immediate)
    }
}

/// Reuses a playing avatar on one visible surface. Each view owns its
/// output and lifetime, never the source player or another view's layer.
private final class ProfileAvatarVideoView: UIView {
    private weak var video: UniversalVideoNode?
    private weak var videoContext: AccountContext?
    private let videoPeer: PeerReference
    private let circular: Bool
    private var output: AVSampleBufferDisplayLayer?
    private var videoLifetime: Disposable?
    private var sceneObservers: [NSObjectProtocol] = []

    static func mount(_ previous: ProfileAvatarVideoView?, in host: UIView?, source: UniversalVideoNode?, context: AccountContext, peer: EnginePeer?, circular: Bool) -> ProfileAvatarVideoView? {
        guard let host, let source, let peer, !peer.isDeleted, !peer.isCopyProtectionEnabled, let reference = PeerReference(peer) else {
            previous?.removeFromSuperview()
            return nil
        }
        if let previous, previous.superview === host, previous.video === source, previous.videoContext === context,
           previous.videoPeer == reference, previous.circular == circular {
            // A window can acquire its scene after the first attachment.
            if previous.sceneObservers.isEmpty { previous.observeScene() }
            return previous
        }
        previous?.removeFromSuperview()
        let view = ProfileAvatarVideoView(frame: host.bounds, video: source, context: context, peer: reference, circular: circular)
        host.addSubview(view)
        return view
    }

    private init(frame: CGRect, video: UniversalVideoNode, context: AccountContext, peer: PeerReference, circular: Bool) {
        self.video = video
        self.videoContext = context
        self.videoPeer = peer
        self.circular = circular
        super.init(frame: frame)
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.isUserInteractionEnabled = false
        self.accessibilityElementsHidden = true
        self.clipsToBounds = true
        self.updateRadius()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateRadius() {
        if self.circular {
            self.layer.cornerRadius = min(self.bounds.width, self.bounds.height) * 0.5
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.output?.frame = self.bounds
        self.updateRadius()
    }

    private func startVideo() {
        guard self.videoLifetime == nil, let video = self.video, let context = self.videoContext,
              self.window?.windowScene?.activationState == .foregroundActive,
              !ProcessInfo.processInfo.isLowPowerModeEnabled, !UIAccessibility.isReduceMotionEnabled,
              !UIAccessibility.isReduceTransparencyEnabled else { return }
        self.videoLifetime = video.observeAvatarOutput(context: context, peer: self.videoPeer) { [weak self] layer in
            guard let self else { return }
            self.output?.removeFromSuperlayer()
            self.output = layer
            if let layer {
                layer.frame = self.bounds
                self.layer.addSublayer(layer)
            }
        }
    }

    private func detachOutput() {
        self.output?.removeFromSuperlayer()
        self.output = nil
        self.videoLifetime?.dispose()
        self.videoLifetime = nil
    }

    private func observeScene() {
        guard self.video != nil, let scene = self.window?.windowScene else { return }
        let center = NotificationCenter.default
        self.sceneObservers = [
            center.addObserver(forName: UIScene.willDeactivateNotification, object: scene, queue: .main) { [weak self] _ in
                self?.detachOutput()
            },
            center.addObserver(forName: UIScene.didActivateNotification, object: scene, queue: .main) { [weak self] _ in
                self?.startVideo()
            }
        ]
        self.startVideo()
    }

    private func stopVideo() {
        for token in self.sceneObservers { NotificationCenter.default.removeObserver(token) }
        self.sceneObservers.removeAll()
        self.detachOutput()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.stopVideo()
        self.observeScene()
    }

    deinit {
        self.stopVideo()
    }

}

/// Only the decoded poster can supply a photo tint. Keep this value local
/// to the surface, and never write an average or a peer id to preferences.
struct ProfilePhotoTone {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    init?(premultiplied pixel: [UInt8]) {
        guard pixel.count == 4, pixel[3] > 8 else { return nil }
        let alpha = CGFloat(pixel[3])
        self.red = min(1, CGFloat(pixel[0]) / alpha)
        self.green = min(1, CGFloat(pixel[1]) / alpha)
        self.blue = min(1, CGFloat(pixel[2]) / alpha)
    }

    /// Build220 adaptive contrast for the standard (non-reduced) blur.
    /// No chromatic fallback while the poster is pending or unavailable.
    static func overlay(_ tone: Self?, dark: Bool, tint: Bool) -> (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        let neutral: CGFloat = dark ? 0 : 1
        guard let tone else { return (neutral, neutral, neutral, dark ? 0.31 : 0.215) }
        let luminance = tone.red * 0.2126 + tone.green * 0.7152 + tone.blue * 0.0722
        let strength: CGFloat = tint ? (dark ? 0.28 : 0.30) : 0
        let base = neutral * (1 - strength)
        let alpha = dark
            ? 0.14 + max(0, min(1, (luminance - 0.32) / 0.68)) * 0.17
            : 0.075 + max(0, min(1, (0.48 - luminance) / 0.48)) * 0.14
        return (base + strength * tone.red, base + strength * tone.green, base + strength * tone.blue, alpha)
    }

    static let queue = DispatchQueue(label: "Jerkgram.ProfilePhotoTone", qos: .utility)

    static func sample(_ image: CGImage) -> Self? {
        var pixel = [UInt8](repeating: 0, count: 4)
        return pixel.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress, let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: base, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return nil
            }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return Self(premultiplied: Array(bytes))
        }
    }
}

final class ProfileMaterialSurface: UIView {
    static func dissolve(_ layer: CALayer) {
        let effect = CATransition()
        effect.type = .fade
        effect.duration = 0.32
        effect.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(effect, forKey: "profile.dissolve")
    }

    private let gradient = CAGradientLayer()
    private let image = UIImageView()
    private var blur: UIVisualEffectView?
    private weak var source: UIImage?
    private weak var theme: PresentationTheme?
    private var colors: (UIColor, UIColor)?
    private var tint = false
    private var reduced = false
    private var dark: Bool?
    private var videoView: ProfileAvatarVideoView?
    private var tone: ProfilePhotoTone?
    private var sampling: DispatchWorkItem?
    private var sampleID = 0

    deinit {
        self.sampling?.cancel()
    }

    private func requestTone(_ photo: UIImage?) {
        self.sampling?.cancel()
        self.sampling = nil
        self.tone = nil
        self.sampleID &+= 1
        let request = self.sampleID
        guard let photo else { return }
        // Never queue a strong reference to an offscreen profile or image.
        let work = DispatchWorkItem { [weak self, weak photo] in
            guard let image = photo?.cgImage else { return }
            let tone = ProfilePhotoTone.sample(image)
            DispatchQueue.main.async { [weak self, weak photo] in
                guard let self, let photo, self.sampleID == request, self.source === photo, !self.reduced else { return }
                self.sampling = nil
                self.tone = tone
                self.applyTone()
            }
        }
        self.sampling = work
        ProfilePhotoTone.queue.async(execute: work)
    }

    private func applyTone() {
        guard let blur = self.blur, let dark = self.dark else { return }
        let color = ProfilePhotoTone.overlay(self.tone, dark: dark, tint: self.tint)
        blur.contentView.backgroundColor = UIColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }

    private static func colorField(_ photo: UIImage, size: CGSize = CGSize(width: 3.0, height: 3.0)) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            photo.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func suspend() {
        self.videoView?.removeFromSuperview()
        self.videoView = nil
        self.sampling?.cancel()
        self.sampling = nil
        self.sampleID &+= 1
        self.layer.removeAnimation(forKey: "profile.dissolve")
        self.image.layer.removeAnimation(forKey: "profile.dissolve")
        self.gradient.removeAnimation(forKey: "profile.dissolve")
        // The 3×3 low-power field leaves barely one column after aspect fill
        // on a phone. Keep the poster's proportions and local colors under
        // the existing blur without retaining a full portrait in the view.
        if !self.reduced, let photo = self.image.image {
            let scale = 24.0 / max(1.0, photo.size.width, photo.size.height)
            let size = CGSize(width: max(1.0, (photo.size.width * scale).rounded()),
                              height: max(1.0, (photo.size.height * scale).rounded()))
            self.image.image = Self.colorField(photo, size: size)
            self.source = nil
            self.reduced = true
        }
    }

    static func allowsAnimation(enabled: Bool, hasPoster: Bool, reduced: Bool, reduceMotion: Bool) -> Bool {
        return enabled && hasPoster && !reduced && !reduceMotion
    }

    func setVideo(_ source: UniversalVideoNode?, context: AccountContext, peer: EnginePeer) {
        self.videoView = ProfileAvatarVideoView.mount(self.videoView, in: self.image, source: self.blur == nil ? nil : source, context: context, peer: peer, circular: false)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.clipsToBounds = true
        self.isUserInteractionEnabled = false
        self.accessibilityElementsHidden = true
        self.layer.addSublayer(self.gradient)
        self.image.contentMode = .scaleAspectFill
        self.addSubview(self.image)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.gradient.frame = self.bounds
        self.image.frame = self.bounds
        self.blur?.frame = self.bounds
    }

    func update(photo: UIImage?, colors: (UIColor, UIColor), theme: PresentationTheme, tint: Bool, reduced: Bool, animated: Bool = false) {
        let animate = animated && !reduced && !self.reduced
        if !animate {
            self.layer.removeAnimation(forKey: "profile.dissolve")
            self.image.layer.removeAnimation(forKey: "profile.dissolve")
            self.gradient.removeAnimation(forKey: "profile.dissolve")
        }
        if self.theme === theme, self.source === photo, self.tint == tint, self.reduced == reduced,
           self.colors?.0 == colors.0, self.colors?.1 == colors.1, self.gradient.isHidden == (photo != nil) {
            return
        }
        if animate && self.theme === theme, let previous = self.colors {
            if self.gradient.isHidden != (photo != nil) {
                self.image.layer.removeAnimation(forKey: "profile.dissolve")
                self.gradient.removeAnimation(forKey: "profile.dissolve")
                Self.dissolve(self.layer)
            } else if photo != nil && self.source !== photo {
                Self.dissolve(self.image.layer)
            } else if photo == nil && (previous.0 != colors.0 || previous.1 != colors.1) {
                Self.dissolve(self.gradient)
            }
        }
        self.theme = theme
        self.colors = colors
        self.tint = tint
        let dark = theme.overallDarkAppearance
        let base = theme.list.blocksBackgroundColor
        self.backgroundColor = photo != nil && !reduced ? (dark ? .black : .white) : base
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.gradient.isHidden = photo != nil
        if photo == nil {
            self.gradient.colors = [colors.0.mixedWith(base, alpha: tint ? 0.62 : 0.78).cgColor, colors.1.mixedWith(base, alpha: tint ? 0.78 : 0.90).cgColor]
        }
        CATransaction.commit()
        if self.source !== photo || self.reduced != reduced || photo == nil {
            self.source = photo
            self.reduced = reduced
            self.requestTone(reduced ? nil : photo)
            if reduced, let photo {
                // A tiny static colour field instead of a live backdrop effect.
                // Never remove the blur while a sharp portrait is still mounted.
                self.image.image = Self.colorField(photo)
            } else {
                self.image.image = photo
            }
        }
        self.image.alpha = reduced ? (tint ? 0.44 : 0.24) : 1.0
        if photo != nil && !reduced {
            if self.dark != dark || self.blur == nil {
                self.dark = dark
                self.blur?.removeFromSuperview()
                let blur = UIVisualEffectView(effect: UIBlurEffect(style: dark ? .systemUltraThinMaterialDark : .systemUltraThinMaterialLight))
                blur.frame = self.bounds
                self.addSubview(blur)
                self.blur = blur
            }
            self.applyTone()
        } else {
            self.videoView?.removeFromSuperview()
            self.videoView = nil
            self.blur?.removeFromSuperview()
            self.blur = nil
        }
    }
}
