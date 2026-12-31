import Foundation
import UIKit
import AppBundle
import TelegramCore
import AccountContext
import SettingsUI
import SwiftSignalKit
import TelegramPresentationData
import TelegramUIPreferences

// A display link exists only across an actual legacy bounds transition or a clean-frame fence.
private final class TrioFrames {
    private var link: CADisplayLink?
    private let tick: () -> Bool

    init(_ tick: @escaping () -> Bool) {
        self.tick = tick
        let link = CADisplayLink(target: self, selector: #selector(step))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func step() {
        if !tick() { invalidate() }
    }

    func invalidate() {
        link?.invalidate()
        link = nil
    }
}

private final class TrioDoubleTap: UITapGestureRecognizer {
    var began: (() -> Void)?
    var ended: (() -> Void)?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        began?()
        super.touchesBegan(touches, with: event)
    }
    override func reset() {
        super.reset()
        ended?()
    }
}

/// Mounted once in an open profile's header. Settings never installs one.
public final class WinterTrioView: UIView {
    private let poster = UIImageView()
    private let selection = MetaDisposable()
    private let environment = MetaDisposable()
    private var environmentToken: NSObject?
    private weak var context: AccountContext?
    private let isPreview: Bool
    private var choice: TrioSelection?
    private var art: TrioArt?
    private var playback = TrioPlayback()
    private var photoCursor = TrioPhotoCursor()
    private var photoRenderer: TrioPhotoRenderer?
    private var showingPhotoFrame = false
    private var player: TrioPlayer?
    private var pending: DispatchWorkItem?
    private var schedule = 0
    private var fence: TrioFrames?
    private var tracking: TrioFrames?
    private var expanded = false
    private var progress: CGFloat = 0 { didSet { photoCursor.observe(progress) } }
    private var transitionActive = false
    private var hit = CGRect.zero
    private var polygon: UIBezierPath?
    private var safeAlpha: CGFloat = 0
    private var available = false
    private var profileFocused = false
    private var visibleBehindOverlay = false
    private var appearing = false
    private weak var expansionHome: UIView?
    private var expansionIndex: Int?
    private var active = false
    private var primary = false
    private var saving = true
    private var pressure = false
    private var mounted = false
    private var scenePaused = false
    private var touching = false
    private var idleFailed = false
    private var fallback: DispatchWorkItem?
    private var generation = 0
    private var avatarCenter = CGPoint.zero
    private var diameter: CGFloat = 0
    private var visibility: CGFloat = 0
    private var ring = false
    private var fullyVisible = false
    public var gallery = false { didSet { reconcile() } }
    var story = false { didSet { reconcile() } }
    public var suspended = false {
        didSet {
            if expansionIndex == nil || window != nil { reconcile() }
        }
    }
    public var occupied: ((CGPoint) -> Bool)?
    private lazy var single = UITapGestureRecognizer(target: self, action: #selector(tap))
    private lazy var double = TrioDoubleTap(target: self, action: #selector(hideDecoration))

    public init(context: AccountContext, peer: Int64, user: Int64? = nil, preview: Signal<WinterSettings.Decoration?, NoError>? = nil) {
        self.context = context
        self.isPreview = preview != nil
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        addSubview(poster)
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        double.began = { [weak self] in self?.touchDown() }
        double.ended = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.touching = false
                self?.reconcile()
            }
        }
        accessibilityTraits = .button
        // One draw per presentation, including "same as mine" and previews.
        let visit = TrioVisit()
        if let preview {
            selection.set((preview |> distinctUntilChanged |> deliverOnMainQueue).start(next: { [weak self] choice in
                self?.select(visit.resolve(enabled: true, choice: choice))
            }))
            return
        }
        let account = context.account.id.int64
        let own = context.account.peerId.toInt64()
        selection.set((WinterPreferences.shared.changes(profileId: context.account.jerkgramPreferenceId)
        |> map { settings -> TrioSelection? in
            return visit.resolve(enabled: settings.decorationsEnabled,
                choice: settings.resolve(account: account, own: own, peer: peer))
        }
        |> distinctUntilChanged
        |> deliverOnMainQueue).start(next: { [weak self] in self?.select($0) }))
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        recovery?.cancel()
        fallback?.cancel()
        selection.dispose()
        environment.dispose()
        NotificationCenter.default.removeObserver(self)
        pending?.cancel()
        tracking?.invalidate()
        fence?.invalidate()
        player?.cancel()
    }

    private func select(_ value: TrioSelection?) {
        guard choice != value else { return }
        if environmentToken != nil { stopEnvironment() } else { releaseGraphics() }
        idleFailed = false
        choice = value
        art = value?.art
        playback.selectionChanged(art: art, ordered: value?.personal == true)
        active = false
        primary = false
        guard value != nil, let context else { return }
        scenePaused = window?.windowScene?.activationState != .foregroundActive
        let ru = context.sharedContext.currentPresentationData.with { $0.strings.baseLanguageCode.hasPrefix("ru") }
        accessibilityLabel = ru ? "Украшение профиля" : "Profile decoration"
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: ru ? "Скрыть на 5 секунд" : "Hide for 5 seconds") { [weak self] _ in
            self?.hideDecoration()
            return true
        }]
        place()
        updateEnvironment()
    }

    private func stopEnvironment() {
        guard environmentToken != nil else { return }
        environmentToken = nil
        environment.set(nil)
        NotificationCenter.default.removeObserver(self)
        recovery?.cancel()
        recovery = nil
        pressure = false
        primary = false
        active = false
        releaseGraphics()
    }

    // Keep the per-visit selection while offscreen. The navigation opening
    // owns the initial frames until the visible page takes focus.
    private func updateEnvironment() {
        guard profileFocused || appearing || visibleBehindOverlay, window != nil, let value = choice, let context else {
            stopEnvironment()
            return
        }
        guard environmentToken == nil else { return }
        let token = NSObject()
        environmentToken = token
        scenePaused = window?.windowScene?.activationState != .foregroundActive
        for name: Notification.Name in [.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification, UIAccessibility.reduceMotionStatusDidChangeNotification, UIApplication.didReceiveMemoryWarningNotification, UIScene.didActivateNotification, UIScene.willDeactivateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(systemChanged(_:)), name: name, object: nil)
        }
        let shared = context.sharedContext
        let current = shared.activeAccountContexts
        |> map { [weak context] accounts in
            guard let context else { return false }
            return accounts.primary === context
        }
        |> distinctUntilChanged
        let conserve = shared.automaticMediaDownloadSettings
        |> mapToSignal { settings in
            automaticEnergyUsageShouldBeOn(settings: settings) |> map { $0 || !settings.energyUsageSettings.loopEmoji }
        }
        // A delayed battery sample must never gate the first frame.
        environment.set((combineLatest(current, shared.applicationBindings.applicationInForeground, shared.appLockContext.isPasscodeLocked,
                                       Signal<Bool, NoError>.single(false) |> then(conserve))
        |> deliverOnMainQueue).start(next: { [weak self] primary, foreground, locked, saving in
            guard let self, self.environmentToken === token, self.choice == value else { return }
            if self.primary && !primary {
                self.releaseGraphics()
            }
            self.primary = primary
            self.active = foreground && !locked
            if self.saving != saving && self.playback.phase == .idle { self.cancelTimer() }
            self.saving = saving
            self.reconcile()
        }))
    }

    @objc private func systemChanged(_ notification: Notification) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.systemChanged(notification) }
            return
        }
        guard environmentToken != nil else { return }
        if notification.name == UIApplication.didReceiveMemoryWarningNotification {
            pauseForPressure()
            return
        }
        if notification.name == .NSProcessInfoPowerStateDidChange && playback.phase == .idle { cancelTimer() }
        if notification.name == UIScene.willDeactivateNotification, notification.object as? UIWindowScene === window?.windowScene {
            scenePaused = true
            reconcile()
            return
        }
        if notification.name == UIScene.didActivateNotification, notification.object as? UIWindowScene === window?.windowScene {
            scenePaused = false
        }
        reconcile()
    }

    private var recovery: DispatchWorkItem?
    private func pauseForPressure() {
        pressure = true
        releaseGraphics()
        recovery?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pressure else { return }
            self.pressure = false
            self.reconcile()
        }
        recovery = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if expansionIndex != nil && window == nil {
            // Moving to the navigation host briefly detaches the same player.
            // A real detach must still tear down its observers and timers.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window == nil else { return }
                self.stopEnvironment()
            }
            return
        }
        updateEnvironment()
        scenePaused = window?.windowScene?.activationState != .foregroundActive
        place()
        reconcile()
    }

    public func setAppearing(_ value: Bool) {
        guard appearing != value else { return }
        appearing = value
        updateEnvironment()
        reconcile()
    }

    // Keep the actual per-visit artwork outside the photograph's circular
    // mask. Its original coordinates are the temporary host's bounds.
    public func lendDecoration(avatar: CGRect, in screen: UIView) -> UIView? {
        guard !isPreview, choice != nil, available, !gallery, !story, !suspended,
              !transitionActive, progress == 0, visibility > 0.01, !avatar.isEmpty,
              expansionIndex == nil, let home = superview, let index = home.subviews.firstIndex(of: self) else {
            return nil
        }
        let host = UIView(frame: avatar)
        host.isUserInteractionEnabled = false
        host.bounds = home.convert(avatar, from: screen)
        expansionHome = home
        expansionIndex = index
        input(false)
        if playback.phase == .idle { cancelTimer() }
        host.addSubview(self)
        return host
    }

    public func returnDecoration() {
        guard let index = expansionIndex else { return }
        if let home = expansionHome {
            home.insertSubview(self, at: min(index, home.subviews.count))
        } else {
            removeFromSuperview()
        }
        expansionHome = nil
        expansionIndex = nil
        updateEnvironment()
        place()
        reconcile()
    }

    private static let previewArt = Dictionary(uniqueKeysWithValues:
        (WinterSettings.Decoration.allCases + [.cross, .wired, .kasumi, .argent2, .pair]).map { ($0, TrioArt.art($0)) })

    // Called only by the list preview. Use the same motion envelope as place().
    public static func previewVisible(avatar: CGRect, viewport: CGRect, choice: WinterSettings.Decoration) -> Bool {
        guard avatar.width > 0, !viewport.isEmpty, !avatar.intersection(viewport).isEmpty else { return false }
        guard let art = previewArt[choice] else { return false }
        let scale = art.side * (avatar.width / 120) / 512
        let box = CGRect(x: avatar.midX + (art.motion.minX - art.anchor.x) * scale,
                         y: avatar.midY + (art.motion.minY - art.anchor.y) * scale,
                         width: art.motion.width * scale, height: art.motion.height * scale)
        return !box.intersection(viewport).isEmpty
    }

    // A thumbnail uses the same canvas and pivot as the animated decoration.
    // No extra animation players or gesture recognizers are created for a tile.
    public static func previewPosterFrame(avatar: CGRect, choice: WinterSettings.Decoration) -> CGRect {
        guard let art = previewArt[choice] else { return .zero }
        let side = art.side * (avatar.width / 120)
        return CGRect(x: avatar.midX - art.anchor.x * side / 512, y: avatar.midY - art.anchor.y * side / 512,
                      width: side, height: side)
    }

    public func previewScrolled() {
        guard isPreview, profileFocused, let art else { return }
        let previous = safeAlpha
        refreshWindowGeometry(art)
        if previous != safeAlpha { reconcile() }
    }

    public func setFocused(_ value: Bool, visibleBehindOverlay: Bool = false) {
        self.visibleBehindOverlay = !value && visibleBehindOverlay
        if value && !profileFocused {
            pressure = false
            place()
        }
        profileFocused = value
        updateEnvironment()
        reconcile()
    }

    public func update(center: CGPoint, diameter: CGFloat, visibility: CGFloat, expansion: CGFloat, transitioning: Bool, ring: Bool, available: Bool) {
        self.avatarCenter = center
        self.diameter = diameter
        self.visibility = min(1, max(0, visibility))
        self.available = available
        self.ring = ring
        self.progress = min(1, max(0, expansion))
        self.transitionActive = transitioning
        place()
        reconcile()
    }

    // Legacy has no continuous expand scalar. Read the actual presentation width, including
    // interrupted springs. Never synthesize progress from elapsed time.
    func trackLegacy(_ layer: CALayer, round: CGFloat, full: CGFloat, expanded: Bool, animated: Bool) {
        let changed = self.expanded != expanded
        self.expanded = expanded
        guard changed else { return }
        tracking?.invalidate()
        tracking = nil
        guard animated, art != nil, window != nil, profileFocused, active, primary, full > round else {
            progress = expanded ? 1 : 0
            transitionActive = expanded
            return
        }
        transitionActive = true
        let limit = trioNow() + 1.5
        tracking = TrioFrames { [weak self, weak layer] in
            guard let self, let layer else { return false }
            let width = layer.presentation()?.bounds.width ?? layer.bounds.width
            let running = layer.animationKeys()?.contains(where: { $0.contains("bounds") }) == true || abs(width - layer.bounds.width) > 0.25
            let keep = running && trioNow() < limit && self.window != nil
            self.progress = keep ? min(1, max(0, (width - round) / (full - round))) : (expanded ? 1 : 0)
            self.transitionActive = keep || expanded
            if !keep { self.tracking = nil }
            self.reconcile()
            return keep
        }
    }

    func legacyLayout(center: CGPoint, diameter: CGFloat, visibility: CGFloat, ring: Bool, available: Bool) {
        update(center: center, diameter: diameter, visibility: visibility, expansion: progress, transitioning: transitionActive, ring: ring, available: available)
    }

    private func place() {
        guard let art, diameter > 0, superview != nil else { safeAlpha = 0; return }
        let scale = diameter / 120
        let side = art.side * scale
        let origin = CGPoint(x: avatarCenter.x - art.anchor.x * side / 512, y: avatarCenter.y - art.anchor.y * side / 512)
        frame = CGRect(origin: origin, size: CGSize(width: side, height: side))
        poster.frame = bounds
        hit = art.hit.applying(CGAffineTransform(scaleX: scale, y: scale)).offsetBy(dx: avatarCenter.x - origin.x, dy: avatarCenter.y - origin.y)
        if !art.polygon.isEmpty {
            let path = UIBezierPath()
            for (index, point) in art.polygon.enumerated() {
                let p = CGPoint(x: hit.minX + point.x * hit.width, y: hit.minY + point.y * hit.height)
                if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.close()
            polygon = path
        } else { polygon = nil }
        refreshWindowGeometry(art)
    }

    private func refreshWindowGeometry(_ art: TrioArt) {
        let side = bounds.width
        accessibilityFrame = UIAccessibility.convertToScreenCoordinates(hit, in: self)
        guard let window else { fullyVisible = false; safeAlpha = 0; return }
        let motion = art.motion.applying(CGAffineTransform(scaleX: side / 512, y: side / 512))
        let visible = convert(motion, to: window)
        let safe = window.bounds.inset(by: window.safeAreaInsets)
        let clearance = min(visible.minX - safe.minX, safe.maxX - visible.maxX,
                            visible.minY - safe.minY, safe.maxY - visible.maxY)
        // An animation may sweep above the safe area while the actual
        // target is fully visible (in particular Argent II at the left).
        fullyVisible = safe.contains(convert(hit, to: window))
        if isPreview {
            safeAlpha = CGFloat(TrioPlayback.safeOpacity(clearance: Double(clearance)))
        } else {
            // A corner of the motion envelope crossing the safe area does not
            // mean the avatar has left the screen. Follow the visible portion.
            let portion = visible.intersection(safe)
            safeAlpha = portion.isEmpty ? 0 : min(1, min(portion.width, portion.height) / 3)
        }
    }

    // The center of Argent II's manifest target is on the story ring.
    // In the overlap, only visible artwork may take a tap from the ring.
    private func coversRing(_ point: CGPoint) -> Bool {
        guard choice == .exclusive(.argent2), !poster.isHidden,
              let image = poster.image?.cgImage, bounds.width > 0, bounds.height > 0,
              bounds.contains(point) else { return false }
        let x = floor((point.x - bounds.minX) * CGFloat(image.width) / bounds.width)
        let y = floor((point.y - bounds.minY) * CGFloat(image.height) / bounds.height)
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return false }
        var rgba: UInt32 = 0
        return withUnsafeMutableBytes(of: &rgba) { bytes -> Bool in
            guard let bitmap = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            bitmap.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return bytes[3] >= 128
        }
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard fullyVisible, isUserInteractionEnabled, hit.contains(point), polygon?.contains(point) != false, occupied?(point) != true else { return false }
        if ring {
            let radius = hypot(point.x + frame.minX - avatarCenter.x, point.y + frame.minY - avatarCenter.y)
            if abs(radius - diameter / 2 + 2) < 5 && !coversRing(point) { return false }
        }
        return true
    }

    private var permitted: Bool {
        guard let state = window?.windowScene?.activationState, state == .foregroundActive || state == .foregroundInactive else { return false }
        return choice != nil && !gallery && !story && (!suspended || expansionIndex != nil) && (profileFocused || appearing || visibleBehindOverlay) && primary && active && !pressure && available && safeAlpha > 0 && visibility > 0.01
            && ProcessInfo.processInfo.thermalState != .critical
    }
    private var motion: Bool {
        !scenePaused && !visibleBehindOverlay && TrioPlayback.allowsMotion(reduceMotion: UIAccessibility.isReduceMotionEnabled, serious: ProcessInfo.processInfo.thermalState == .serious)
    }
    private var ambientInterval: Double {
        let conserve = saving || ProcessInfo.processInfo.isLowPowerModeEnabled
        if choice?.personal == true { return conserve ? 30 : 6.6 }
        return TrioPlayback.interval(telegramSaving: saving, lowPower: conserve)
    }

    // Allow subpixel header settling. Photo progress always has priority.
    private var moving: Bool { safeAlpha < 0.99 || transitionActive || progress > 0 || visibility < 0.99 }

    private func input(_ requested: Bool) {
        let enabled = requested && profileFocused && !scenePaused && !appearing && !suspended && expansionIndex == nil
        isAccessibilityElement = enabled && fullyVisible
        guard enabled != isUserInteractionEnabled else { return }
        isUserInteractionEnabled = enabled
        if enabled {
            addGestureRecognizer(double)
            addGestureRecognizer(single)
        } else {
            removeGestureRecognizer(single)
            removeGestureRecognizer(double)
            touching = false
        }
    }

    private func cancelTimer() {
        schedule &+= 1
        pending?.cancel()
        pending = nil
    }

    private func after(_ delay: Double, _ action: @escaping (WinterTrioView) -> Void) {
        cancelTimer()
        let id = schedule
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.schedule == id else { return }
            self.pending = nil
            action(self)
        }
        pending = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func stopPlayer() {
        let old = player
        player = nil
        old?.cancel()
        poster.isHidden = false
    }

    private func releaseGraphics() {
        photoRenderer = nil
        showingPhotoFrame = false
        if let tracking {
            tracking.invalidate()
            self.tracking = nil
            progress = expanded ? 1 : 0
            transitionActive = expanded
        }
        generation &+= 1
        fallback?.cancel()
        fallback = nil
        input(false)
        cancelTimer()
        stopPlayer()
        fence?.invalidate()
        fence = nil
        if mounted { playback.stop() }
        mounted = false
        idleFailed = false
        poster.image = nil
        alpha = 0
    }

    private func reconcile() {
        guard let art, permitted else {
            if mounted { releaseGraphics() }
            return
        }
        mounted = true
        // Header scrolling/safe-area visibility stays independent of the photo clip.
        alpha = safeAlpha * visibility
        let sample = photoCursor.sample(progress, art: art)
        if !isPreview && profileFocused && !suspended && motion && photoRenderer == nil {
            photoRenderer = TrioPhotoRenderer(art: art) { [weak self] in
                guard let self, self.progress > 0, self.progress < 1 else { return }
                self.reconcile()
            }
        } else if !motion {
            photoRenderer = nil
        }
        let looping = art.idle.frames > 1
        if moving || !motion {
            if playback.phase != .hidden && playback.phase != .clearing {
                if player != nil && (playback.phase != .idle || looping) { stopPlayer() }
                playback.stop()
                cancelTimer()
            }
        }
        if playback.phase == .clearing {
            alpha = 0
            clearBeforeHidden()
            return
        }
        if playback.phase == .hidden {
            guard let deadline = playback.deadline else { return }
            let left = deadline - trioNow()
            if left > 0 {
                if pending == nil { after(left) { $0.reconcile() } }
                return
            }
            guard !moving || progress > 0 else { return }
            cancelTimer()
            playback.expire(at: trioNow(), animated: motion && progress == 0)
            if playback.phase == .restore { play(art.restore); return }
        }
        if progress > 0 {
            input(false)
            if player != nil { stopPlayer() }
            if fallback != nil {
                generation &+= 1
                fallback?.cancel()
                fallback = nil
            }
            if looping { playback.photoTookOver() }
            if progress >= 1 || !motion {
                alpha = 0
                return
            }
            playback.photoTookOver()
            if let image = photoRenderer?.frame(sample) {
                poster.image = image
                showingPhotoFrame = true
            } else if sample.restore {
                // A cold close cannot display the visible round pose ahead of readiness.
                alpha = 0
            }
            return
        }
        if showingPhotoFrame {
            showingPhotoFrame = false
            poster.image = photoRenderer?.frame(sample)
        }
        if player == nil && poster.image == nil {
            if idleFailed || looping {
                if fallback == nil { loadFallback() }
            } else {
                play(art.idle)
            }
            return
        }
        if !moving && motion && player == nil && poster.image != nil && playback.start(.entry) {
            play(art.entry)
            return
        }
        if playback.phase != .entry {
            input(!moving && playback.acceptsTouch && poster.image != nil)
        }
        if profileFocused && !suspended && !moving && motion && playback.phase == .idle && !touching && player == nil && poster.image != nil && pending == nil {
            if looping {
                if !idleFailed { play(art.idle) }
                return
            }
            guard playback.canAmbient else { return }
            after(ambientInterval) { owner in
                guard owner.permitted, owner.profileFocused, !owner.suspended, owner.motion, !owner.moving, !owner.touching, let art = owner.art, owner.playback.start(.ambient) else { return }
                owner.play(art.ambient[owner.playback.variant(tap: false)])
            }
        }
    }

    // If even the single-frame TGS fails, use the matching packaged still for this mount.
    private func loadFallback() {
        guard let art else { return }
        let posterName = String(art.idle.name.dropLast("Idle".count)) + "Poster"
        let token = generation
        let job = DispatchWorkItem { [weak self] in
            guard let url = getAppBundle().url(forResource: posterName, withExtension: "png"),
                  let image = UIImage(contentsOfFile: url.path),
                  image.cgImage?.width == 512, image.cgImage?.height == 512 else { return }
            let prepared = image.preparingForDisplay() ?? image
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, self.permitted else { return }
                self.fallback = nil
                self.poster.image = prepared
                self.reconcile()
            }
        }
        fallback = job
        DispatchQueue.global(qos: .userInitiated).async(execute: job)
    }

    private func play(_ clip: TrioClip) {
        cancelTimer()
        stopPlayer()
        let request = TrioPlayer(clip)
        player = request
        let idle = clip.name == art?.idle.name
        let cycle = idle && clip.frames > 1
        if cycle {
            request.repeatCycle = { [weak self, weak request] in
                guard let self, self.player === request, !self.touching else { return false }
                return !self.playback.finishedCycle(saving: self.ambientInterval >= 30)
            }
        }
        if playback.phase == .entry || playback.phase == .restore { poster.isHidden = true }
        input((!idle || cycle) && playback.acceptsTouch && !moving && !poster.isHidden)
        request.mount(in: self, allowed: { [weak self, weak request] in
            guard let self, self.player === request, self.permitted else { return false }
            return (idle && !cycle) || (self.motion && !self.moving)
        }, onStart: { [weak self, weak request] in
            guard let self, self.player === request else { return }
            self.playback.didStart()
            self.poster.isHidden = true
            self.input(self.playback.acceptsTouch && !self.moving)
        }, completion: { [weak self, weak request] outcome in
            guard let self, self.player === request else { return }
            self.player = nil
            self.poster.isHidden = false
            switch outcome {
            case .cancelled: return
            case let .completed(image):
                if cycle {
                    if self.playback.phase == .ambient, let art = self.art {
                        self.play(art.ambient[self.playback.variant(tap: false)])
                        return
                    }
                } else if (self.art?.idle.frames == 1 || self.playback.phase == .restore) && (idle || self.playback.phase != .hide) {
                    self.poster.image = image
                }
                if !idle { self.playback.stop() }
            case .failed, .invalid:
                if idle {
                    self.idleFailed = true
                } else {
                    if case .invalid = outcome {
                        self.playback.stop(failure: true, invalid: true)
                    } else {
                        self.playback.stop(failure: true)
                    }
                }
            }
            self.reconcile()
        })
    }

    private func clearBeforeHidden() {
        guard fence == nil else { return }
        input(false)
        cancelTimer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fallback?.cancel()
        fallback = nil
        generation &+= 1
        poster.image = nil
        poster.layer.contents = nil
        alpha = 0
        CATransaction.commit()
        var observed = false
        let limit = trioNow() + 1
        fence = TrioFrames { [weak self] in
            guard let self, self.playback.phase == .clearing else { return false }
            // Cross a commit and an output opportunity even if called inside the header's transaction.
            if !observed { observed = true; return true }
            guard self.poster.layer.presentation()?.contents == nil, self.player == nil else {
                if trioNow() >= limit {
                    // Fail closed rather than spin if the render server never catches up.
                    self.pauseForPressure()
                    return false
                }
                return true
            }
            self.fence = nil
            self.playback.confirmed(at: trioNow())
            self.reconcile()
            return false
        }
    }

    private func touchDown() {
        touching = true
        cancelTimer()
        if playback.phase == .ambient || (playback.phase == .idle && art?.idle.frames != 1) {
            stopPlayer()
            playback.stop()
        }
    }

    public override func accessibilityActivate() -> Bool {
        return performTap()
    }

    @objc private func tap() {
        _ = performTap()
    }

    private func performTap() -> Bool {
        guard permitted, !moving, motion, let art, playback.start(.tap) else {
            return false
        }
        let clip = art.tap[playback.variant(tap: true)]
        play(clip)
        return true
    }

    @objc private func hideDecoration() {
        guard permitted, !moving, let art, playback.start(.hide) else { return }
        if motion && !playback.failed.contains(.hide) {
            play(art.hide)
        } else {
            stopPlayer()
            playback.stop()
            reconcile()
        }
    }
}
