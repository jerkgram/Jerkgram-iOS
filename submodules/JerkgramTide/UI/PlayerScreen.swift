import AVFoundation
import AVKit
import Display
import AccountContext
import MediaPlayer
import TelegramUIPreferences
import UIKit

@MainActor
private final class FrameTarget: NSObject {
    weak var owner: PlayerScreen?
    var targetFPS = 0
    var profileID = 0
    var last: Double?
    @objc func step(_ link: CADisplayLink) {
        if TideProbe.enabled {
            if let last { TideProbe.tick(link.targetTimestamp - last, target: targetFPS, screen: profileID) }
            last = link.targetTimestamp
        }
        owner?.display(at: link.targetTimestamp, fps: targetFPS)
    }
}

@MainActor
final class PlayerScreen: UIViewController, UIGestureRecognizerDelegate, AVRoutePickerViewDelegate {
    var didDismiss: (() -> Void)?
    private let session: TelegramSession
    private let profileID = TideProbe.allocate()
    private let sessionID: Int
    private var pressure = TideTextPressure()
    private let art = ArtworkStage()
    private let pane: LyricsPane
    private let queue: TideQueue
    private let showQueue = symbol("list.bullet", "", 18)
    private let credit = UIButton(type: .system)
    private var queueOpen = false
    private var smallHeader: Bool { session.reading || queueOpen }
    private var offered = false
    private var showingWarning = false
    private var presentingOptions = false
    private var pausedForSheet = false
    private weak var playerNavigation: UINavigationController?
    private let background = TideBackdrop()
    private var mode = TidePlayerBackgroundMode.current
    private var labels: TideLanguage
    private let dock = UIView()
    private let modes = UIView()
    private let volume = TideVolumeStrip(frame: .zero)
    private var chrome = TideChrome()
    private weak var heldTouch: UITouch?
    private var keepControls = false
    private var compactBylineSize: CGFloat { view.bounds.width >= 410 ? 14 : 13 }
    private let memory = TideMemory()
    // Keep the presentation controller's bounds and safe area fixed while the
    // entire player (including its opaque access gate) moves as a single unit.
    private let sheet = UIView()
    private var sheetAnimator: UIViewPropertyAnimator?
    private var skipSlide: Bool { reduce || UIAccessibility.isVoiceOverRunning }
    private var dismissStarted = false
    private var lastOrder: MusicPlaybackSettingsOrder?
    private var lastLoop: MusicPlaybackSettingsLooping?
    private let route = AVRoutePickerView()
    private let options = symbol("ellipsis.circle", "")
    private let grip = UIView()
    private let header = UIView()
    private let collapse = symbol("chevron.down", "", 17)
    private let viewport = UIView()
    private let sides = CAGradientLayer()
    private let pages = UIView()
    private let foot = CAGradientLayer()
    private let pagePan = UIPanGestureRecognizer()
    private let dockPan = UIPanGestureRecognizer()
    private var stage: TideStage?
    private var position = TideStage.Position.zero
    private var velocity = TideStage.Position.zero
    private var flight: TideStage.Flight?
    private var lastStep = 0.0
    private var pendingPresentation: Double?
    private struct Turn {
        let pages: Bool
        let origin: TideStage.Position
        let span: CGFloat
    }
    private var turn: Turn?
    private var moving: Bool { flight != nil || turn != nil }
    private var hasWords: Bool { session.reading || turn?.pages == true || (moving && position.queue < 1) }
    private var hasList: Bool { queueOpen || turn?.pages == true || (moving && position.queue > 0) }
    private var indicators: [ObjectIdentifier: UIView] = [:]
    private var displayedCredit: LyricProvider?
    private var displayedJacketCredit = false
    private var displayedAdditionalSource = false
    private var lastPlaying: Bool?
    private let titleLabel = UILabel()
    private let byline = UILabel()
    private let slider = TideScrubber(frame: .zero)
    private let current = UILabel()
    private let remaining = UILabel()
    private let play = symbol("play.fill", "", 27)
    private let back = symbol("backward.fill", "", 28)
    private let forward = symbol("forward.fill", "", 28)
    private let lyrics = symbol("quote.bubble", "", 16)
    private let order = symbol("arrow.up.arrow.down", "")
    private let loop = symbol("repeat", "")
    private let share = TideShare()
    private weak var coverPicker: TideCoverPicker?
    private let automaticArtwork = TideAutomaticArtwork()
    private var fontRevision = Font.jerkgramRevision
    private var suspended = false
    private var lastProgressPixel = -1
    private var lastProgressWidth: CGFloat = 0
    private var lastProgressValue: Float = 0
    private let waitView = UIView()
    private let waitLight = CAGradientLayer()
    private let waitSleeve = CAGradientLayer()
    private let waitRail = CALayer()
    private var arrived = false
    private var pullStart: CGFloat = 0
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let cancelLoading = symbol("chevron.down", "")
    private let target = FrameTarget()
    private var displayLink: CADisplayLink?
    private var profiledMode: TideProbe.Mode?
    private var visible = false
    private var needsBackdrop = true
    private var closing = false
    private var version = -1
    private var artwork: UIImage?
    private var preview: Double?
    private var seekVersion: Int?
    private var lastSecond = -1
    private var lastDuration = 0.0
    private var reduce: Bool { UIAccessibility.isReduceMotionEnabled }
    private var budget = TideBudget(display: 60, lyrics: false, power: false, warm: false, hot: false, reduce: false, opaque: false)
    private var pendingSeek: TideSeek?
    private var trackingSeek: Bool { pendingSeek?.buffering == false }


    init(session: TelegramSession) {
        self.session = session
        labels = session.language
        sessionID = session.profileID
        pane = LyricsPane(session: session)
        queue = TideQueue(session: session)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        overrideUserInterfaceStyle = session.style
        target.owner = self
        pane.profileID = profileID
        background.profileID = profileID
        target.profileID = profileID
        TideProbe.lifecycle("Created", session: sessionID, screen: profileID)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyLanguage() {
        pane.labels = labels
        queue.setLanguage(labels)
        art.accessibilityHint = labels("Переключить обложку и текст", "Switch between artwork and lyrics")
        if titleLabel.text?.isEmpty != false { art.accessibilityLabel = labels.artwork }
        spinner.accessibilityLabel = labels("Загрузка трека", "Loading track")
        credit.accessibilityHint = labels.sourceHint
        options.accessibilityLabel = labels("Меню плеера", "Player menu")
        slider.accessibilityLabel = labels("Позиция", "Playback position")
        showQueue.accessibilityLabel = labels.queue
        collapse.accessibilityLabel = labels("Свернуть", "Minimize")
        cancelLoading.accessibilityLabel = collapse.accessibilityLabel
        back.accessibilityLabel = labels("Назад", "Previous track")
        forward.accessibilityLabel = labels("Дальше", "Next track")
        lyrics.accessibilityLabel = labels.lyrics
        order.accessibilityLabel = labels("Порядок", "Playback order")
        loop.accessibilityLabel = labels("Повтор", "Repeat")
        play.accessibilityLabel = lastPlaying == true ? labels("Пауза", "Pause") : labels("Воспроизвести", "Play")
        displayedCredit = nil
        lastOrder = nil
        lastLoop = nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyLanguage()
        view.isOpaque = false
        view.backgroundColor = .clear
        sheet.isHidden = true
        sheet.clipsToBounds = true
        sheet.backgroundColor = .systemBackground
        view.addSubview(sheet)
        for item in [background, header, viewport, art, titleLabel, byline, dock] as [UIView] { sheet.addSubview(item) }
        for item in [slider, current, remaining, volume, back, play, forward, modes] as [UIView] { dock.addSubview(item) }
        share.changed = { [weak self] in self?.update() }
        for item in [lyrics, order, route, loop] as [UIView] { modes.addSubview(item) }
        for item in [collapse, grip, options, showQueue, credit] as [UIView] { header.addSubview(item) }
        header.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        viewport.clipsToBounds = true
        viewport.addSubview(pages)
        sides.startPoint = CGPoint(x: 0, y: 0.5)
        sides.endPoint = CGPoint(x: 1, y: 0.5)
        sides.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        pages.clipsToBounds = true
        pages.addSubview(pane)
        pages.addSubview(queue)
        foot.locations = [0, 0.915, 1]
        foot.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        for gesture in [dockPan, pagePan] {
            gesture.maximumNumberOfTouches = 1
            gesture.delegate = self
            gesture.addTarget(self, action: #selector(scrubStage(_:)))
        }
        pages.addGestureRecognizer(pagePan)
        sheet.addGestureRecognizer(dockPan)
        session.setExpanded(true)
        waitView.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(red: 0.11, green: 0.16, blue: 0.23, alpha: 1)
                : UIColor(red: 0.86, green: 0.9, blue: 0.94, alpha: 1)
        }
        // An opaque, account-independent wash covers the entire player
        // synchronously while a new message awaits its protection snapshot.
        waitLight.type = .radial
        waitLight.startPoint = CGPoint(x: 0.26, y: 0.36)
        waitLight.endPoint = CGPoint(x: 1.05, y: 1.05)
        waitLight.colors = [UIColor(red: 0.28, green: 0.60, blue: 0.75, alpha: 0.44).cgColor,
                            UIColor(red: 0.42, green: 0.29, blue: 0.55, alpha: 0.21).cgColor,
                            UIColor.clear.cgColor]
        waitView.layer.addSublayer(waitLight)
        // Keep the stage's geometry through a cold playlist switch without
        // carrying a photo, title, playback time or lyrics across the gate.
        waitSleeve.startPoint = CGPoint(x: 0.12, y: 0)
        waitSleeve.endPoint = CGPoint(x: 0.88, y: 1)
        waitSleeve.cornerCurve = .continuous
        waitView.layer.addSublayer(waitSleeve)
        waitRail.cornerRadius = 2
        waitView.layer.addSublayer(waitRail)
        waitView.accessibilityViewIsModal = true
        waitView.isHidden = true
        waitView.addSubview(spinner)
        waitView.addSubview(cancelLoading)
        cancelLoading.addAction(UIAction { [weak self] _ in self?.close() }, for: .touchUpInside)
        sheet.addSubview(waitView)
        sheet.addSubview(memory)
        grip.backgroundColor = UIColor.label.withAlphaComponent(0.30)
        grip.layer.cornerRadius = 2
        let secondary = UIColor.label.withAlphaComponent(0.72)
        volume.restyle()
        back.setImage(TideControls.previous, for: .normal)
        forward.setImage(TideControls.next, for: .normal)
        route.tintColor = secondary
        route.activeTintColor = .label
        route.delegate = self
        options.showsMenuAsPrimaryAction = true
        credit.titleLabel?.font = Font.jerkgram(ofSize: 11, weight: .semibold)
        credit.tintColor = secondary
        credit.showsMenuAsPrimaryAction = true
        for button in [showQueue, lyrics, order, loop] {
            let indicator = UIView(frame: CGRect(x: 2, y: 2, width: 40, height: 40))
            indicator.layer.cornerRadius = 20
            indicator.backgroundColor = UIColor.label.withAlphaComponent(0.19)
            indicator.isUserInteractionEnabled = false
            indicator.alpha = 0
            button.insertSubview(indicator, at: 0)
            indicators[ObjectIdentifier(button)] = indicator
        }
        for button in [showQueue, lyrics, order, loop, options, back, play, forward, collapse, credit] {
            button.addAction(UIAction { [weak button] _ in
                guard let button, !UIAccessibility.isReduceMotionEnabled else { return }
                UIView.animate(withDuration: 0.12, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]) {
                    button.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
                }
            }, for: [.touchDown, .touchDragEnter])
            button.addAction(UIAction { [weak button] _ in
                guard let button else { return }
                UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.34, delay: 0,
                               usingSpringWithDamping: 0.72, initialSpringVelocity: 0.2,
                               options: [.allowUserInteraction, .beginFromCurrentState]) {
                    button.transform = .identity
                }
            }, for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit, .menuActionTriggered])
        }
        options.setImage(TideControls.more, for: .normal)
        showQueue.setImage(TideControls.list, for: .normal)
        collapse.setImage(TideControls.down, for: .normal)
        cancelLoading.setImage(TideControls.down, for: .normal)
        showQueue.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.queueOpen.toggle()
            self.session.reading = false
            self.transition()
        }, for: .touchUpInside)
        titleLabel.font = Font.jerkgram(ofSize: 25, weight: .bold)
        byline.font = Font.jerkgram(ofSize: 17, weight: .medium)
        byline.textColor = secondary
        for label in [titleLabel, byline] { label.layer.anchorPoint = CGPoint(x: 0, y: 0.5) }
        titleLabel.accessibilityTraits = .header
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.84
        for label in [current, remaining] {
            label.font = Font.with(size: 12, weight: .medium, traits: .monospacedNumbers)
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.8
            label.textColor = UIColor.label.withAlphaComponent(0.68)
        }
        remaining.textAlignment = .right
        slider.tintColor = .label
        slider.onExpand = { [weak self] expanded in
            guard let self else { return }
            UIView.animate(withDuration: self.reduce ? 0 : 0.18, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.current.textColor = expanded ? .label : UIColor.label.withAlphaComponent(0.68)
                self.remaining.textColor = self.current.textColor
                let move = CGAffineTransform(translationX: 0, y: expanded ? 4 : 0)
                self.current.transform = move
                self.remaining.transform = move
            }
        }
        slider.addTarget(self, action: #selector(slide), for: .valueChanged)
        slider.onBegin = { [weak self] in self?.beginSeek() }
        slider.onRelease = { [weak self] in self?.commit() }
        slider.onCancel = { [weak self] in self?.cancelSeek() }
        slider.onSettle = { [weak self] in self?.settleSeek() }
        collapse.addAction(UIAction { [weak self] _ in self?.close() }, for: .touchUpInside)
        play.addAction(UIAction { [weak self] _ in self?.send(.playback(.togglePlayPause)) }, for: .touchUpInside)
        for button in [back, forward] {
            button.addAction(UIAction { [weak self] _ in self?.prepareSkip(true) }, for: [.touchDown, .touchDragEnter])
            button.addAction(UIAction { [weak self] _ in self?.prepareSkip(false) },
                             for: [.touchCancel, .touchDragExit, .touchUpOutside, .touchUpInside])
        }
        back.addAction(UIAction { [weak self] _ in self?.send(.previous) }, for: .touchUpInside)
        forward.addAction(UIAction { [weak self] _ in self?.send(.next) }, for: .touchUpInside)
        loop.addAction(UIAction { [weak self] _ in self?.changeLoop() }, for: .touchUpInside)
        order.addAction(UIAction { [weak self] _ in self?.changeOrder() }, for: .touchUpInside)
        lyrics.addAction(UIAction { [weak self] _ in self?.toggleReading() }, for: .touchUpInside)
        art.skip = { [weak self] next in self?.send(next ? .next : .previous) }
        art.toggle = { [weak self] in self?.toggleReading() }
        pane.onLookup = { [weak self] in self?.lookup() }
        pane.onSeek = { [weak self] value, stamp in
            self?.seek(to: value, version: stamp)
        }
        pane.requestFrame = { [weak self] in self?.updateClock(wake: true) }
        background.requestFrame = { [weak self] in self?.updateClock(wake: true) }
        NotificationCenter.default.addObserver(self, selector: #selector(coverPermissionChanged),
                                               name: JerkgramMusicPlayer.automaticCoversChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(fontChanged), name: Font.jerkgramDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgroundChanged), name: TidePlayerBackgroundMode.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        for name in [AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification,
                     UIApplication.didBecomeActiveNotification, ProcessInfo.thermalStateDidChangeNotification,
                     UIAccessibility.voiceOverStatusDidChangeNotification, UIAccessibility.reduceMotionStatusDidChangeNotification, UIAccessibility.reduceTransparencyStatusDidChangeNotification,
                     UIAccessibility.switchControlStatusDidChangeNotification, UIAccessibility.assistiveTouchStatusDidChangeNotification,
                     Notification.Name.NSProcessInfoPowerStateDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: name, object: nil)
        }
        update()
    }

    @objc private func fontChanged() {
        guard isViewLoaded, !closing else { return }
        pane.refreshFont()
        let current = Font.jerkgramRevision
        guard current != fontRevision else { return }
        fontRevision = current
        for label in [self.current, remaining] {
            label.font = Font.with(size: 12, weight: .medium, traits: .monospacedNumbers)
        }
        titleLabel.font = Font.jerkgram(ofSize: 25, weight: .bold)
        byline.font = Font.jerkgram(ofSize: 17, weight: .medium)
        credit.titleLabel?.font = Font.jerkgram(ofSize: 11, weight: .semibold)
        queue.refreshFont()
        view.setNeedsLayout()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        TideProbe.lifecycle("Presented", session: sessionID, screen: profileID)
        if session.mayReadLyrics { TideProbe.lyrics(session.desk, session: sessionID, generation: session.version) }
        guard !closing, !isBeingDismissed else { return }
        visible = true
        fontChanged()
        memory.setSource(session.context as? TideMemoryProviding)
        session.setExpanded(true)
        update()
        guard !arrived, !closing else { return }
        arrived = true
        // UIKit may already have committed a frame before viewDidAppear.
        // Reveal only once the initial pose is ready, including on cold open.
        UIView.performWithoutAnimation {
            self.view.layoutIfNeeded()
            self.placeSheet(self.skipSlide ? 0 : self.view.bounds.height)
            self.sheet.isHidden = false
        }
        slideSheet(to: 0, opening: true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        automaticArtwork.stop()
        visible = false
        memory.setSource(nil)
        if !closing { settleSheet() }
        if closing || isBeingDismissed || presentingViewController == nil {
            stopRendering()
            session.setExpanded(false)
        } else {
            // A full-screen system or search sheet can cover us temporarily.
            resetDrag()
            stopClock()
            session.desk.setRefreshActive(false)
            pane.suspend()
            queue.suspend()
            background.stopRendering()
            needsBackdrop = true
            suspended = true
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        TideProbe.lifecycle("Disappeared", session: sessionID, screen: profileID)
        if closing || isBeingDismissed || presentingViewController == nil {
            didDismiss?()
            didDismiss = nil
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if isViewLoaded && traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            volume.restyle()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        sheet.bounds = view.bounds
        sheet.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let safe = view.bounds.inset(by: view.safeAreaInsets)
        guard safe.width > 0, safe.height > 0 else { return }
        let stage = TideStage(safe: safe, playing: session.showsPause || reduce)
        if self.stage?.page != stage.page {
            chrome = TideChrome()
        }
        self.stage = stage
        let w = stage.header.width
        memory.place(in: safe)
        header.frame = stage.header
        func seat(_ item: UIView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 44, _ height: CGFloat = 44) {
            item.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            item.center = CGPoint(x: x, y: y)
        }
        seat(collapse, 22, 26)
        seat(options, w - 22, 26)
        seat(showQueue, w - 74, 26)
        seat(grip, w / 2, 3, 38, 4)
        seat(credit, w / 2, 26, min(112, max(1, w - 194)))
        waitView.frame = view.bounds
        cancelLoading.frame = CGRect(x: stage.header.minX, y: stage.header.minY + 4, width: 44, height: 44)
        background.frame = view.bounds
        let data = stage.data
        for (i, button) in ([lyrics, order, route, loop] as [UIView]).enumerated() {
            seat(button, stage.modeCenter(i), stage.modeY)
        }
        share.resize()
        volume.isHidden = !stage.showsVolume
        seat(volume, data.midX, stage.volumeY, data.width, 44)
        for (i, button) in [back, play, forward].enumerated() {
            let frame = stage.transportFrame(i)
            seat(button, frame.midX, frame.midY, frame.width, frame.height)
        }
        seat(slider, data.midX, stage.scrubY, data.width, 44)
        seat(current, data.minX + 44, stage.scrubY + 20, 88, 18)
        seat(remaining, data.maxX - 44, stage.scrubY + 20, 88, 18)
        // The labels keep their natural layout and anchor to the leading
        // edge. Only their uniform layer transform and position change.
        titleLabel.bounds = CGRect(x: 0, y: 0, width: data.width, height: stage.titleHeight)
        let compactLeft = stage.frame(compact: 1, queue: 0).title.x
        let artistWidth = stage.wide ? data.width : min(data.width, max(1, data.maxX - compactLeft) * 17 / compactBylineSize)
        byline.bounds = CGRect(x: 0, y: 0, width: artistWidth, height: stage.artistHeight)
        let layout = chrome.layout(stage)
        // The clipped drawing area borrows only the gap outside the text
        // column. Page translations and the queue retain their old geometry.
        pane.glow = TideGlow(stage: stage, safe: safe)
        pages.frame = CGRect(origin: .zero, size: pane.glow.expanded(layout.pages).size)
        dock.bounds = layout.dock
        modes.bounds = CGRect(x: data.minX, y: stage.modeY - 22, width: data.width, height: 44)
        pane.anchorHeight = stage.page.height
        pane.bounds = pages.bounds
        queue.bounds = CGRect(origin: .zero, size: stage.page.size)
        placeChrome(layout)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        waitLight.frame = waitView.bounds
        layoutWaitStage(stage)
        CATransaction.commit()
        placeStage()
    }

    private func placeChrome(_ layout: TideChrome.Layout) {
        viewport.frame = pane.glow.expanded(layout.viewport)
        pane.dockOcclusion = layout.occlusion
        dock.center = CGPoint(x: layout.dock.midX, y: layout.dock.midY + layout.offset)
        modes.center = CGPoint(x: modes.bounds.midX, y: modes.bounds.midY + layout.modesLag)
        if let stage {
            let y = stage.transportY + layout.transportLag
            back.center.y = y
            play.center.y = y
            forward.center.y = y
            volume.center.y = stage.volumeY + layout.volumeLag
        }
        dock.alpha = layout.opacity
        dock.isUserInteractionEnabled = layout.opacity > 0.8
        dock.accessibilityElementsHidden = !dock.isUserInteractionEnabled
    }

    private func resetChrome() {
        let shifted = chrome.progress != 0
        chrome = TideChrome()
        heldTouch = nil
        if let stage, shifted { placeChrome(chrome.layout(stage)) }
    }

    private func advanceChrome(at time: Double) {
        guard let stage, !stage.wide, !keepControls, session.reading || chrome.progress > 0 || chrome.settling else { return }
        if let touch = heldTouch, touch.phase == .ended || touch.phase == .cancelled {
            heldTouch = nil
        }
        let reading = session.reading && !queueOpen && !moving
        let eligible = reading && session.clock.playing && pane.canExpand && heldTouch == nil
            && !pane.browsingLyrics && !slider.hasTrackingTouch && preview == nil && pendingSeek == nil
            && !session.fetching && !session.desk.restoring && !presentingOptions && !share.presenting && presentedViewController == nil
        let holdingRow = reading && session.clock.playing && (heldTouch?.view as? TideLineCell)?.isTracking == true
        if chrome.step(at: time, eligible: eligible, holdingRow: holdingRow) {
            placeChrome(chrome.layout(stage))
        }
    }

    private func layoutWaitStage(_ stage: TideStage) {
        let frame = stage.frame(compact: stage.wide ? 0 : position.compact, queue: 0)
        let ink = UIColor.label.resolvedColor(with: traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        waitSleeve.frame = frame.cover
        waitSleeve.cornerRadius = min(19, frame.cover.width * 0.175)
        waitSleeve.colors = [ink.withAlphaComponent(0.16).cgColor, ink.withAlphaComponent(0.035).cgColor]
        waitRail.frame = CGRect(x: stage.data.minX, y: stage.scrubY - 2, width: stage.data.width, height: 4)
        waitRail.backgroundColor = ink.withAlphaComponent(0.22).cgColor
        spinner.center = CGPoint(x: frame.cover.midX, y: frame.cover.midY)
        CATransaction.commit()
    }

    func update() {
        guard isViewLoaded else { return }
        let currentLanguage = session.language
        if currentLanguage != labels {
            labels = currentLanguage
            applyLanguage()
        }
        let updateInterval = TideProbe.begin("PlayerUpdate")
        defer { TideProbe.end("PlayerUpdate", updateInterval) }
        if closing {
            if !session.mayControlPlayback || session.state == nil { close(immediate: true) }
            return
        }
        if visible && coverPicker == nil && !playerSheetPresented && session.mayReadLyrics {
            automaticArtwork.schedule(session)
        } else {
            automaticArtwork.stop()
        }
        // A system file picker can cover the entire screen. Revoke the
        // old workflow before the suspended-view early return below.
        if playerSheetPresented && (session.version != version || !session.mayReadLyrics || session.loading) {
            share.cancel()
            dismissSearch()
        }
        if visible, !suspended, session.interrupted, session.mayDisplayPlayback, version == session.version {
            queue.pauseCovers()
            // A system overlay can cancel a drag without a final control
            // event. A stale preview would freeze both the field and lyrics.
            pendingSeek = nil
            pauseForPlayerSheet()
            session.routePositionChanged?()
            return
        }
        if session.loading || (session.state != nil && !session.mayControlPlayback) {
            // Access may change while a full-screen sheet already owns suspension.
            if !suspended || share.presenting { share.cancel() }
            if presentingOptions || presentedViewController?.isBeingDismissed == false { dismissSearch() }
            if !suspended {
                suspended = true
                // Keep the reading and queue surfaces behind the opaque
                // access gate. An interruption is not a track change.
                session.desk.setRefreshActive(false)
                stopClock()
                pane.suspend()
                queue.suspend()
                snapStage()
                heldTouch = nil
                pendingSeek = nil
                resetDrag()
                background.stopRendering(keepBackdrop: visible && session.checkingPanel && !reduce)
                needsBackdrop = true
                TideProbe.lifecycle("Suspended", session: sessionID, screen: profileID)
            }
            if let stage { layoutWaitStage(stage) }
            if waitView.alpha != 1 { waitView.layer.removeAllAnimations() }
            waitView.alpha = 1
            waitView.isHidden = false
            if UIApplication.shared.applicationState == .active { spinner.startAnimating() }
            else { spinner.stopAnimating() }
            return
        }
        guard let state = session.state else { close(immediate: true); return }
        let detailed = session.mayPresentMusic
        for button in [lyrics, showQueue, order, loop] { button.isEnabled = detailed }
        if !detailed && (smallHeader || moving) {
            session.reading = false
            queueOpen = false
            snapStage()
        }
        // Access revocation and track changes must run even while the
        // controls are covered. Defer the rest until the sheet is gone.
        if waitForPlayerSheet() { return }
        if suspended {
            guard visible else { return }
            suspended = false
            pane.continueReading()
            TideProbe.lifecycle("Resumed", session: sessionID, screen: profileID)
        }
        if !waitView.isHidden && waitView.alpha > 0 {
            spinner.stopAnimating()
            // A local access check may finish before the first composite.
            // Never introduce a loading flash over an already verified track.
            let painted = waitView.layer.presentation()?.isHidden == false
            UIView.animate(withDuration: !reduce && painted ? 0.14 : 0, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.waitView.alpha = 0
            } completion: { [weak self] _ in
                guard let self, self.waitView.alpha == 0 else { return }
                self.waitView.isHidden = true
            }
        }
        if moving && (reduce || UIAccessibility.isVoiceOverRunning) { snapStage() }
        let process = ProcessInfo.processInfo
        let thermal = process.thermalState
        let opaque = UIAccessibility.isReduceTransparencyEnabled
        session.desk.holdRefreshPresentation(visible && (session.reading || moving))
        session.desk.setRefreshActive(visible && session.active && session.mayReadLyrics && !share.presenting && presentedViewController == nil &&
            UIApplication.shared.applicationState == .active && !process.isLowPowerModeEnabled &&
            thermal != .serious && thermal != .critical)
        keepControls = reduce || UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
            || UIAccessibility.isAssistiveTouchRunning || thermal == .critical
        if keepControls { resetChrome() }
        budget = TideBudget(display: view.window?.screen.maximumFramesPerSecond ?? 60, lyrics: session.reading || moving,
                            power: process.isLowPowerModeEnabled, warm: thermal == .fair,
                            hot: thermal == .serious, reduce: reduce, opaque: opaque,
                            critical: thermal == .critical, voiceOver: UIAccessibility.isVoiceOverRunning)
        background.select(mode, budget: budget)
        if background.isHidden != opaque {
            background.isHidden = opaque
            if opaque { background.stopRendering() }
            needsBackdrop = true
        }
        let change = version != session.version
        let animateTrack = version >= 0 && !reduce && visible && view.window != nil
        if change {
            resetChrome()
            for label in [titleLabel, byline] { label.layer.removeAnimation(forKey: "tide.skip") }
            share.cancel()
            dismissSearch()
            queue.hide()
            version = session.version
            snapStage()
            pendingSeek = nil
            resetDrag()
            lastSecond = -1
        }
        if change || artwork !== session.image {
            artwork = session.image
            needsBackdrop = true
            art.configure(title: session.displayTitle, image: artwork, version: version, labels: labels)
            view.setNeedsLayout()
        }
        // Tags can arrive after the fallback cover, or without any cover.
        if titleLabel.text != session.displayTitle {
            if animateTrack { TideDissolve.fade(titleLabel.layer, duration: TideDissolve.foreground) }
            titleLabel.text = session.displayTitle
            art.accessibilityLabel = session.displayTitle.isEmpty ? labels.artwork : session.displayTitle
            view.setNeedsLayout()
        }
        if byline.text != session.displayArtist {
            if animateTrack { TideDissolve.fade(byline.layer, duration: TideDissolve.foreground) }
            byline.text = session.displayArtist
            view.setNeedsLayout()
        }
        let jacketCredit = session.metadata.redCover && (!hasWords || session.provider == nil)
        let visibleProvider: LyricProvider? = jacketCredit ? .red : session.provider
        credit.isHidden = visibleProvider == nil || (!hasWords && !jacketCredit)
        let additional = session.metadata.redCover && !jacketCredit
        if change || displayedCredit != visibleProvider || displayedJacketCredit != jacketCredit || displayedAdditionalSource != additional {
            displayedAdditionalSource = additional
            displayedCredit = visibleProvider
            displayedJacketCredit = jacketCredit
            credit.setTitle(visibleProvider.map { $0.rawValue + " ⓘ" }, for: .normal)
            credit.accessibilityLabel = visibleProvider.map { provider in
                let kind = jacketCredit ? labels("Обложка", "Cover art") :
                    (additional ? labels("Текст и обложка", "Lyrics and cover art") : labels.lyrics)
                return kind + ", " + provider.rawValue + (additional && provider != .red ? ", LRC.RED" : "")
            }
            let stamp = version
            credit.menu = visibleProvider.map { provider in
                tideSourceMenu(provider, labels: labels, cover: jacketCredit, redArtwork: additional) { [weak self] in
                    guard let self else { return false }
                    return self.visible && !self.closing && self.session.mayReadLyrics && self.session.version == stamp
                        && (!additional || self.session.metadata.redCover)
                        && (jacketCredit ? self.session.metadata.redCover : self.session.reading && self.session.provider == provider)
                }
            }
        }
        mark(showQueue, selected: queueOpen)
        showQueue.accessibilityValue = queueOpen ? labels("Открыта", "Open") : labels("Скрыта", "Hidden")
        if hasList && visible { queue.show() } else { queue.hide() }
        let canShare = TideShare.available(session)
        let flags = [String(canShare), String(session.sourceMessageId != nil), String(state.status.baseRate), mode.rawValue, String(labels.russian), String(session.style.rawValue), String(session.desk.editVersion), session.desk.permission.rawValue, String(session.desk.changing), String(session.desk.restoring),
                     String(session.desk.track != nil), String(session.provider != nil),
                     String(session.metadata.canEditCover), String(describing: session.metadata.coverOrigin), String(artwork != nil)]
        if menuFlags != flags || menuVersion != version || menuShift != session.shift || menuBusy != session.fetching || menuTimed != (session.score != nil) {
            menuFlags = flags
            menuVersion = version
            menuShift = session.shift
            menuBusy = session.fetching
            menuTimed = session.score != nil
            refreshMenu()
        }
        let playing = session.showsPause
        if playing != lastPlaying {
            lastPlaying = playing
            view.setNeedsLayout()
            if !change && !reduce && !smallHeader && !moving {
                UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                               options: [.beginFromCurrentState, .allowUserInteraction]) { self.view.layoutIfNeeded() }
            }
            if !reduce && !change {
                let dissolve = CATransition()
                dissolve.type = .fade
                dissolve.duration = 0.16
                play.layer.add(dissolve, forKey: "tide.transport")
            }
            play.setImage(playing ? TideControls.pause : TideControls.play, for: .normal)
            play.tintColor = .label
            play.accessibilityLabel = playing ? labels("Пауза", "Pause") : labels("Воспроизвести", "Play")
        }
        if lastOrder != state.order {
            lastOrder = state.order
            order.setImage(UIImage(systemName: state.order == .random ? "shuffle" : (state.order == .regular ? "arrow.down" : "arrow.up")), for: .normal)
            order.accessibilityValue = state.order == .random ? labels("Случайный", "Shuffle") : (state.order == .regular ? labels("Обычный", "Normal") : labels("Обратный", "Reverse"))
            mark(order, selected: state.order != .regular)
        }
        if lastLoop != state.looping {
            lastLoop = state.looping
            loop.setImage(UIImage(systemName: state.looping == .item ? "repeat.1" : "repeat"), for: .normal)
            mark(loop, selected: state.looping != .none)
            loop.accessibilityValue = state.looping == .none ? labels("Выключен", "Off") : (state.looping == .item ? labels("Одного", "One track") : labels("Всех", "All tracks"))
        }
        slider.isEnabled = session.clock.duration.isFinite && session.clock.duration > 0
        if !slider.isEnabled && slider.hasTrackingTouch { resetDrag() }
        mark(lyrics, selected: session.reading)
        lyrics.accessibilityValue = session.reading ? labels("Открыт", "Open") : labels("Скрыт", "Hidden")
        pane.isHidden = !hasWords
        viewport.isHidden = !smallHeader && !moving
        if visible && !opaque && needsBackdrop {
            background.change(to: artwork)
            needsBackdrop = false
        }
        if visible && hasWords {
            pane.quality = max(budget.textQuality, pressure.quality)
            pane.update(soften: budget.soften)
        } else {
            pressure = TideTextPressure()
            pane.stopRendering()
        }
        placeStage()
        if visible && session.reading && session.desk.choices != nil,
           let alert = presentedViewController as? UIAlertController, alert.isBeingDismissed {
            alert.transitionCoordinator?.animate(alongsideTransition: nil, completion: { [weak self] _ in
                DispatchQueue.main.async { self?.update() }
            })
        }
        if session.desk.warning == nil { showingWarning = false }
        if visible, !showingWarning, presentedViewController == nil, let warning = session.desk.warning {
            showingWarning = true
            let alert = UIAlertController(title: labels("Отказ не сохранён", "Couldn’t Save Your Choice"), message: warning.text(labels), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: labels("Понятно", "OK"), style: .default))
            present(alert, animated: true)
        } else if visible && !moving && session.reading && !share.presenting && presentedViewController == nil {
            if session.desk.choices != nil { presentResults() }
            else if session.desk.track != nil && session.desk.permission == .undecided && !offered &&
                    !session.desk.restoring && !session.desk.changing && !session.fetching {
                offered = true
                askPermission()
            }
        }
        // Periodic transport callbacks often fall between display ticks.
        // Never run the whole view tree a second time on that same frame.
        let wasTicking = displayLink != nil
        updateClock()
        if !wasTicking || displayLink == nil || change { render(at: CACurrentMediaTime()) }
    }

    private func mark(_ button: UIButton, selected: Bool) {
        if button !== lyrics && button !== showQueue {
            indicators[ObjectIdentifier(button)]?.alpha = selected ? 1 : 0
        }
        button.tintColor = selected || button === showQueue ? .label : UIColor.label.withAlphaComponent(0.72)
        if selected { button.accessibilityTraits.insert(.selected) } else { button.accessibilityTraits.remove(.selected) }
    }

    private var menuFlags: [String] = []
    private var menuVersion = -1
    private var menuShift = 0.0
    private var menuBusy = false
    private var menuTimed = false

    private func refreshMenu() {
        let labels = self.labels
        let stamp = version
        var entries: [UIMenuElement] = [
            UIAction(title: session.fetching ? labels.stopSearch : labels("Найти или исправить текст", "Find or Correct Lyrics"),
                     image: UIImage(systemName: session.fetching ? "stop.circle" : "magnifyingglass"), attributes: session.desk.restoring || session.desk.track == nil ? .disabled : []) { [weak self] _ in
                guard let self, self.version == stamp else { return }
                self.lookup()
            }
        ]
        let enabled = session.desk.permission.automated
        let stop = session.desk.permission == .enabledWithISRC ? labels("Выключить автопоиск с ISRC", "Turn Off Automatic Search with ISRC") : labels("Выключить автопоиск", "Turn Off Automatic Search")
        let consent = session.desk.restoring ? labels("Проверка автопоиска…", "Checking automatic search…")
            : session.desk.changing ? labels("Сохранение выбора…", "Saving your choice…") : enabled ? stop : labels("Разрешить автопоиск", "Allow Automatic Search")
        entries.append(UIAction(title: consent,
                                image: UIImage(systemName: enabled ? "hand.raised" : "text.magnifyingglass"),
                                attributes: session.desk.changing || session.desk.restoring || session.desk.track == nil ? .disabled : []) { [weak self] _ in
            guard let self, self.version == stamp else { return }
            if enabled { self.session.desk.allow(false) } else { self.askPermission() }
        })
        if session.desk.permission == .enabled {
            entries.append(UIAction(title: labels("Добавить поиск по ISRC…", "Include ISRC in Searches…"), image: UIImage(systemName: "barcode"),
                attributes: session.desk.changing || session.desk.restoring || session.desk.track == nil ? .disabled : []) { [weak self] _ in
                guard let self, self.version == stamp else { return }
                self.askPermission()
            })
        }
        let edit = session.desk.editVersion
        let editable = !session.desk.restoring && !session.fetching
        if session.provider != nil {
            entries.append(UIAction(title: labels("Удалить сохранённый текст", "Remove Saved Lyrics"), image: UIImage(systemName: "trash"), attributes: editable ? .destructive : [.destructive, .disabled]) { [weak self] _ in
                guard let self, self.version == stamp, self.session.desk.editVersion == edit else { return }
                self.session.desk.forget()
            })
        }
        if session.score != nil {
            var offsets: [UIMenuElement] = []
            for delta in [-0.5, 0.0, 0.5] {
                let name = delta == 0 ? labels.number(labels("Сбросить сдвиг (%+.1f с)", "Reset Offset (%+.1f s)"), session.shift) :
                    (delta > 0 ? labels("На 0,5 с раньше", "0.5 s Earlier") : labels("На 0,5 с позже", "0.5 s Later"))
                let image = UIImage(systemName: delta == 0 ? "arrow.counterclockwise" : (delta > 0 ? "minus" : "plus"))
                offsets.append(UIAction(title: name, image: image, attributes: editable ? [] : .disabled) { [weak self] _ in
                    guard let self, self.version == stamp, self.session.desk.editVersion == edit else { return }
                    self.session.desk.adjust(delta == 0 ? -self.session.shift : delta)
                })
            }
            entries.insert(UIMenu(title: labels("Синхронизация", "Lyric Timing"), image: UIImage(systemName: "timer"), children: offsets), at: 1)
        }
        let appearance = UIAction(title: session.style == .dark ? labels("Светлый плеер", "Light Player") : labels("Тёмный плеер", "Dark Player"),
                                  image: UIImage(systemName: "circle.lefthalf.filled")) { [weak self] _ in self?.toggleTheme() }
        let ru = labels.russian
        // The renderer may have recovered without any transport or menu
        // change. Sample it on opening, never rebuild the menu per frame.
        let choices = UIDeferredMenuElement.uncached { [weak self] complete in
            guard let self else { complete([]); return }
            let note = self.background.usingFallbackLight ? labels("Облегчённая анимация до восстановления фона", "Lightweight animation while the background recovers") : self.budget.fieldNote(labels, playing: self.session.clock.playing,
                buffering: self.session.showsPause && !self.session.clock.playing,
                seeking: self.preview != nil || self.pendingSeek != nil,
                failed: self.background.failed, visible: self.background.fieldVisible)
            complete(TidePlayerBackgroundMode.allCases.map { choice -> UIMenuElement in
                let action = UIAction(title: choice.title(russian: ru), state: self.mode == choice ? .on : .off) { _ in
                    TidePlayerBackgroundMode.current = choice
                }
                if self.mode == .dynamic, choice == .dynamic, let note {
                    if #available(iOS 16.0, *) {
                        action.subtitle = note
                    } else {
                        return UIMenu(title: note, options: .displayInline, children: [action])
                    }
                }
                return action
            })
        }
        let backdrop = UIMenu(title: TidePlayerBackgroundMode.heading(russian: ru),
                              image: UIImage(systemName: "photo"), children: [choices])
        let rates: [Double] = [0.75, 1, 1.25, 1.5, 2]
        let current = session.clock.rate
        let speed = rates.map { value in
            UIAction(title: labels.number("%.3g×", value), state: abs(value - current) < 0.001 ? .on : .off) { [weak self] _ in
                guard let self, self.version == stamp, self.session.version == stamp, self.session.mayControlPlayback else { return }
                self.send(.setBaseRate(AudioPlaybackRate(value)))
            }
        }
        var playback: [UIMenuElement] = [
            UIMenu(title: labels.number(labels("Скорость · %.3g×", "Speed · %.3g×"), current), image: UIImage(systemName: "speedometer"), children: speed)
        ]
        if !session.mayPresentMusic {
            options.menu = UIMenu(children: playback + [backdrop, appearance])
            return
        }
        if TideShare.available(session) {
            playback.insert(UIAction(title: labels("Поделиться", "Share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                guard let self, self.visible, !self.closing, self.version == stamp, self.session.version == stamp,
                      self.presentedViewController == nil else { return }
                self.share.open(self.session, from: self.view)
            }, at: 0)
        }
        if let id = session.sourceMessageId {
            playback.insert(UIAction(title: labels("Перейти к сообщению", "Go to Message"), image: UIImage(systemName: "arrowshape.turn.up.left")) { [weak self] _ in
                guard let self, self.visible, !self.closing, self.version == stamp, self.session.version == stamp,
                      self.presentedViewController == nil, !self.share.presenting, self.session.sourceMessageId == id,
                      let state = self.session.state, self.session.controls(state) else { return }
                // Finish presentation before asking Telegram to switch accounts.
                // Validate again before the route releases the last active session.
                self.didDismiss = { [session = self.session, release = self.didDismiss] in
                    session.openSourceMessage(id, version: stamp)
                    release?()
                }
                self.close(immediate: true)
            }, at: 0)
        }
        let label: String
        switch session.metadata.coverOrigin {
        case .manual: label = labels("Моя обложка", "My Cover Art")
        case .automatic: label = labels("Автообложка", "Automatic Cover Art")
        case .original, nil: label = artwork == nil ? labels("Добавить обложку", "Add Cover Art") : labels("Изменить обложку", "Change Cover Art")
        }
        playback.append(UIAction(title: label, image: UIImage(systemName: "photo.on.rectangle"),
            attributes: session.coverKey != nil && session.metadata.canEditCover ? [] : .disabled) { [weak self] _ in
            guard let self, self.visible, !self.closing, self.version == stamp, self.session.version == stamp,
                  self.presentedViewController == nil, !self.share.presenting, let key = self.session.coverKey,
                  self.session.metadata.canEditCover else { return }
            self.session.desk.setRefreshActive(false)
            let picker = TideCoverPicker(session: self.session, key: key) { [weak self] in
                self?.coverPicker = nil
                self?.afterSheet()
            }
            self.automaticArtwork.stop()
            self.coverPicker = picker
            self.presentPlayerSheet(picker)
        })
        options.menu = UIMenu(children: [UIMenu(title: "", options: .displayInline, children: playback),
            UIMenu(title: labels.lyrics, options: .displayInline, children: entries), backdrop, appearance])
    }

    // Begin the hand-off on touch-down. Do not retain snapshots of a
    // prior song or defer a Telegram transport command for an animation.
    private func prepareSkip(_ down: Bool) {
        guard !reduce, !closing, session.mayControlPlayback, !session.loading else { return }
        for label in [titleLabel, byline] {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = label.layer.presentation()?.opacity ?? label.layer.opacity
            fade.toValue = down ? 0.28 : 1.0
            fade.duration = down ? 0.13 : 0.20
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = !down
            label.layer.add(fade, forKey: "tide.skip")
        }
    }

    private func send(_ command: SharedMediaPlayerControlAction) {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        session.send(command, version: version)
    }

    @objc private func keyboardChanged(_ event: Notification) {
        if let frame = event.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect { share.keyboardFrame(frame) }
    }

    private func changeLoop() {
        guard let state = session.state else { return }
        send(.setLooping(state.looping == .none ? .item : (state.looping == .item ? .all : .none)))
    }

    private func changeOrder() {
        guard let state = session.state else { return }
        send(.setOrder(state.order == .regular ? .reversed : (state.order == .reversed ? .random : .regular)))
    }

    private func toggleTheme() {
        session.style = traitCollection.userInterfaceStyle == .dark ? .light : .dark
        overrideUserInterfaceStyle = session.style
        session.changed?()
    }

    private func toggleReading() {
        guard session.mayReadLyrics else { return }
        queueOpen = false
        session.reading.toggle()
        pane.resume()
        transition()
    }

    /// Keep both views live through a turn, including a change of direction.
    /// No detached copy of artwork, lyrics or queue survives a revocation.
    private var destination: TideStage.Position {
        TideStage.Position(compact: smallHeader ? 1 : 0,
                           queue: smallHeader ? (queueOpen ? 1 : 0) : position.queue)
    }

    private func transition(feedback: Bool = true) {
        turn = nil
        let end = destination
        pendingPresentation = TideProbe.enabled ? CACurrentMediaTime() : nil
        if feedback { UISelectionFeedbackGenerator().selectionChanged() }
        if position.compact == 0 {
            // While the album fills the stage no page is visible.
            position.queue = end.queue
            velocity.queue = 0
        }
        if reduce || UIAccessibility.isVoiceOverRunning || position == end {
            snapStage()
        } else {
            lastStep = CACurrentMediaTime()
            flight = TideStage.Flight(start: lastStep, from: position, to: end, velocity: velocity)
        }
        update()
    }

    private func snapStage() {
        flight = nil
        turn = nil
        velocity = .zero
        position = destination.settled
    }

    private func advanceFlight(at time: Double) {
        guard let flight else { return }
        lastStep = max(time, lastStep)
        let step = flight.sample(at: lastStep)
        position = step.position
        velocity = step.velocity
        if step.finished || reduce {
            snapStage()
            // Defer refreshing search, permissions and queue subscriptions
            // until the final frame has been installed.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.visible, !self.closing else { return }
                self.update()
            }
        }
        placeStage()
    }

    private func placeStage() {
        guard let stage else { return }
        let f = stage.frame(compact: position.compact, queue: position.queue)
        background.reading = position.compact
        let travel = min(position.queue, 1 - position.queue)
        if travel > 0 && position.compact > 0 {
            let taper = min(0.33, 18 / max(1, Double(pages.bounds.width))) * min(1, travel * 14)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sides.frame = viewport.bounds
            sides.locations = [0, NSNumber(value: taper), NSNumber(value: 1 - taper), 1]
            if viewport.layer.mask == nil { viewport.layer.mask = sides }
            CATransaction.commit()
        } else if viewport.layer.mask != nil {
            viewport.layer.mask = nil
        }
        if art.frame != f.cover { art.frame = f.cover }
        art.isHidden = stage.wide && position.compact == 1
        art.alpha = stage.wide ? CGFloat(1 - position.compact) : 1
        titleLabel.layer.position = f.title
        byline.layer.position = f.artist
        let titleScale = 1 - CGFloat(f.small) * (1 - 15.5 / 25)
        let artistScale = 1 - CGFloat(f.small) * (1 - compactBylineSize / 17)
        titleLabel.transform = CGAffineTransform(scaleX: titleScale, y: titleScale)
        byline.transform = CGAffineTransform(scaleX: artistScale, y: artistScale)
        pane.center = CGPoint(x: pages.bounds.midX + f.lyricsX, y: pages.bounds.midY + f.pageY)
        queue.center = CGPoint(x: pages.bounds.midX + f.queueX, y: queue.bounds.midY + f.pageY)
        // Each page owns a fade at rest. Only the moving vertical fold needs
        // a second clipping edge while its content is displaced downward.
        let folding = f.pageY > 0 && position.compact > 0
        if folding || pages.layer.mask != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            var rect = viewport.bounds
            // Move the extra fade beyond the clip before detaching the mask.
            rect.size.height += max(0, rect.height * 0.095 - f.pageY)
            foot.frame = rect
            if folding != (pages.layer.mask != nil) { pages.layer.mask = folding ? foot : nil }
            CATransaction.commit()
        }
        credit.alpha = displayedJacketCredit ? 1 : CGFloat(f.lyrics)
        indicators[ObjectIdentifier(lyrics)]?.alpha = CGFloat(f.lyrics)
        indicators[ObjectIdentifier(showQueue)]?.alpha = CGFloat(f.queue)
        pane.setEntrance(pane.isHidden ? 1 : f.lyrics)
        queue.setReveal(queue.isHidden ? 1 : f.queue)
        pane.isUserInteractionEnabled = f.lyrics == 1
        pane.accessibilityElementsHidden = f.lyrics != 1
    }

    // Observe the existing root pan before it decides whether to begin. A
    // background tap, a row press and a volume drag all reset the same clock.
    // No additional recognizer competes with the scroll view or controls.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if share.presenting { return false }
        if touch.view?.isDescendant(of: slider) == true { return false }
        if gestureRecognizer === dockPan {
            heldTouch = touch
            chrome.interaction()
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard !share.presenting, let stage, let pan = gestureRecognizer as? UIPanGestureRecognizer,
              turn == nil, !reduce, !UIAccessibility.isVoiceOverRunning, visible, !closing,
              session.mayReadLyrics, !session.loading, presentedViewController == nil else { return false }
        let speed = pan.velocity(in: view)
        if pan === pagePan {
            guard position.compact == 1, abs(speed.x) > abs(speed.y) * 1.3 else { return false }
            return speed.x < 0 ? position.queue < 1 : position.queue > 0
        }
        guard !stage.wide, abs(speed.y) > abs(speed.x) * 1.25 else { return false }
        let hit = pan.location(in: view)
        let delta = pan.translation(in: view)
        let start = CGPoint(x: hit.x - delta.x, y: hit.y - delta.y)
        let f = stage.frame(compact: position.compact, queue: position.queue)
        guard f.cover.contains(start) || (start.y >= f.title.y - 17 && start.y <= f.artist.y + 17) else { return false }
        return speed.y < 0 ? position.compact < 1 : position.compact > 0
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pagePan, let scroll = otherGestureRecognizer.view as? UIScrollView else { return false }
        return scroll.panGestureRecognizer === otherGestureRecognizer
    }

    @objc private func scrubStage(_ gesture: UIPanGestureRecognizer) {
        guard let stage, visible, !closing, session.mayReadLyrics, !session.loading else { return }
        if gesture.state == .began {
            let horizontal = gesture === pagePan
            flight = nil
            velocity = .zero
            // A vertical lift reopens the last page. An explicit button can still choose either.
            turn = Turn(pages: horizontal, origin: position,
                        span: horizontal ? stage.page.width + 18 : max(174, stage.page.height * 0.66))
            update()
        }
        guard let turn, turn.pages == (gesture === pagePan) else { return }
        // UIKit may already have reset translation on cancellation. Return
        // from the last presented pose, retaining the release velocity.
        if gesture.state == .cancelled || gesture.state == .failed {
            transition(feedback: false)
            return
        }
        let distance = gesture.translation(in: view)
        let speed = gesture.velocity(in: view)
        let v = -Double((turn.pages ? speed.x : speed.y) / turn.span)
        let delta = Double((turn.pages ? distance.x : distance.y) / turn.span)
        let amount = min(1, max(0, (turn.pages ? turn.origin.queue : turn.origin.compact) - delta))
        if turn.pages {
            position.queue = amount
            velocity.queue = v
        } else {
            position.compact = amount
            velocity.compact = v
        }
        placeStage()
        if displayLink == nil { render(at: CACurrentMediaTime()) }
        if gesture.state == .ended {
            let complete = amount + min(0.42, max(-0.42, v * 0.13)) >= 0.5
            let wasOpen = turn.pages ? queueOpen : smallHeader
            let showDetail = turn.pages || complete
            queueOpen = showDetail && (turn.pages ? complete : position.queue >= 0.5)
            let reading = showDetail && !queueOpen
            if reading && !session.reading { pane.resume() }
            session.reading = reading
            transition(feedback: wasOpen != complete)
        }
    }

    private func lookup() {
        let labels = self.labels
        if session.fetching {
            session.desk.cancel()
            session.changed?()
            return
        }
        guard presentedViewController == nil, version == session.version, session.state != nil else { return }
        session.desk.setRefreshActive(false)
        let snapshot = version
        var disclosure = labels(
            "Разовый поиск. LRC.RED и LRCLIB увидят ваш IP-адрес и варианты названия и исполнителя из полей, тегов или музыкального имени файла. Выбор сохраняется на устройстве.",
            "For this search, LRC.RED and LRCLIB can see your IP address and variations of the title and artist from these fields, the tags or the audio filename. Your selection is saved on this device."
        )
        if session.provider == .lib, let query = session.desk.track?.query, query.terms.artists.count > 1 {
            disclosure += labels("\n\nРазметка вокальных партий может быть доступна в версии TTML от LRC.RED.", "\n\nThe TTML version from LRC.RED may identify individual vocal parts.")
        }
        let code = session.desk.suggestedISRC
        disclosure += labels(
            "\n\n«По коду записи» отправит в LRC.RED только ISRC из третьего поля. Сервис увидит ваш IP-адрес. Проверьте найденную запись перед выбором.",
            "\n\n“By ISRC” sends only the ISRC in the third field to LRC.RED. The service can see your IP address. Check the recording before you select it."
        )
        let alert = UIAlertController(title: labels.findLyrics, message: disclosure, preferredStyle: .alert)
        let suggested = session.desk.suggestedQuery
        alert.addTextField { [session] field in
            field.placeholder = labels.title
            field.text = suggested?.title ?? session.title
            field.clearButtonMode = .whileEditing
            field.autocorrectionType = .no
            field.adjustsFontSizeToFitWidth = true
            field.minimumFontSize = 14
            // UIKit may start a long field scrolled to its trailing end.
            // Keep the full query editable and expose it to VoiceOver.
            field.accessibilityLabel = labels.title
        }
        alert.addTextField { [session] field in
            field.placeholder = labels.artist
            field.text = suggested?.artist ?? session.artist
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: labels.cancel, style: .cancel) { [weak self] _ in
            self?.afterSheet()
        })
        alert.addTextField { field in
            field.placeholder = labels("Код записи ISRC", "Recording code (ISRC)")
            field.text = code
            field.accessibilityLabel = labels("Код записи ISRC", "Recording code (ISRC)")
            field.clearButtonMode = .whileEditing
            field.autocorrectionType = .no
            field.autocapitalizationType = .allCharacters
            field.keyboardType = .asciiCapable
        }
        func addSearch(_ label: String, byCode: Bool) {
            alert.addAction(UIAlertAction(title: label, style: .default) { [weak self, weak alert] _ in
                guard let self, let fields = alert?.textFields, fields.count == 3,
                      self.session.version == snapshot, self.session.mayReadLyrics else { return }
                self.offered = true
                let query = (title: fields[0].text, artist: fields[1].text)
                if byCode {
                    self.session.desk.manualRecording(fields[2].text, title: query.title, artist: query.artist)
                } else {
                    self.session.desk.manual(query.title, query.artist)
                }
                if !self.session.reading { self.toggleReading() }
            })
        }
        addSearch(labels("По названию", "By Title"), byCode: false)
        addSearch(labels.searchByCode, byCode: true)
        present(alert, animated: true) { [weak alert] in
            guard let field = alert?.textFields?.first, field.isFirstResponder else { return }
            field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.beginningOfDocument)
        }
    }

    // A pageSheet normally leaves the presenter visible. Freeze its last
    // composite in place without detaching Metal or hiding the lyrics.
    private var playerSheetPresented: Bool {
        // A system picker can present its own navigation controller.
        // Only a sheet opened by Tide owns the player's suspension.
        presentingOptions || coverPicker != nil || share.presenting ||
            (playerNavigation != nil && presentedViewController === playerNavigation)
    }

    func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        guard routePickerView === route, visible, !closing, version == session.version else { return }
        let stamp = version
        session.routePositionChanged = { [weak self] in
            guard let self, self.visible, !self.closing, !self.suspended, !self.playerSheetPresented,
                  self.session.interrupted, self.session.mayDisplayPlayback, self.session.version == stamp,
                  self.version == stamp, self.session.reading, self.session.score != nil,
                  UIApplication.shared.applicationState != .background else { return }
            // Keep the display link, Metal, audio analysis and downloads off.
            // Use transport reports even if iOS stops scheduling display ticks.
            self.pane.continueReading()
            let now = CACurrentMediaTime()
            self.pane.render(at: self.session.audiblePosition(at: now), host: now, animated: false)
        }
        // The delegate may arrive on either side of willResignActive.
        session.routePositionChanged?()
    }

    func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        guard routePickerView === route, !closing else { return }
        session.routePositionChanged = nil
        if session.interrupted { pane.suspend() }
        session.refreshRoute()
        afterSheet()
    }

    private func pauseForPlayerSheet() {
        if slider.hasTrackingTouch { resetDrag() }
        guard !pausedForSheet else { return }
        pausedForSheet = true
        stopClock()
        pane.suspend()
        session.desk.setRefreshActive(false)
    }

    private func waitForPlayerSheet() -> Bool {
        if playerSheetPresented {
            pauseForPlayerSheet()
            return true
        }
        if pausedForSheet {
            guard visible else { return true }
            pausedForSheet = false
            lastProgressPixel = -1
            pane.continueReading()
        }
        return false
    }

    private func presentPlayerSheet(_ root: UIViewController) {
        let navigation = UINavigationController(rootViewController: root)
        playerNavigation = navigation
        navigation.modalPresentationStyle = .pageSheet
        navigation.overrideUserInterfaceStyle = session.style
        presentingOptions = true
        pauseForPlayerSheet()
        present(navigation, animated: true) { [weak self] in self?.presentingOptions = false }
        if presentedViewController !== navigation {
            presentingOptions = false
            afterSheet()
        }
    }

    private func afterSheet() {
        let resume = { [weak self] in
            guard let self, self.visible, !self.closing else { return }
            self.update()
        }
        DispatchQueue.main.async { [weak self] in
            if let transition = self?.presentedViewController?.transitionCoordinator,
               transition.animate(alongsideTransition: nil, completion: { _ in
                   // UIKit can still expose the outgoing controller here.
                   // Recheck on the next turn, including a cancelled drag.
                   DispatchQueue.main.async { resume() }
               }) { return }
            resume()
        }
    }

    private func dismissSearch() {
        coverPicker?.invalidate()
        coverPicker = nil
        presentingOptions = false
        guard let shown = presentedViewController else { return }
        shown.viewIfLoaded?.isHidden = true
        if !shown.isBeingDismissed {
            dismiss(animated: false) { [weak self] in self?.afterSheet() }
        } else if shown is UINavigationController {
            // Access or track identity changed during an interactive swipe.
            // A cancellation cannot leave an invisible modal over the player.
            shown.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self, weak shown] context in
                guard context.isCancelled else { return }
                DispatchQueue.main.async {
                    guard let self, let shown, self.presentedViewController === shown else { return }
                    self.dismissSearch()
                }
            }
        }
    }

    private func askPermission() {
        let labels = self.labels
        guard presentedViewController == nil else { return }
        let stamp = version
        let extending = session.desk.permission == .enabled
        let alert = UIAlertController(title: extending ? labels("Искать также по коду записи?", "Also Search by ISRC?") : labels("Автоматически искать тексты?", "Find Lyrics Automatically?"),
            message: labels(
                "LRC.RED и при необходимости LRCLIB увидят ваш IP-адрес, название и исполнителя из тегов или музыкального имени файла. " +
                    "В режиме с ISRC Jerkgram сначала отправит в LRC.RED код записи из тегов, если он доступен. " +
                    "Аудио и данные чата не отправляются. " +
                    "Тексты сохраняются на устройстве. " +
                    "Автоматический текст может обновляться. " +
                    "Ручной выбор и сдвиг сохраняются. " +
                    "Отключить автопоиск для этого аккаунта можно в меню плеера.",
                "LRC.RED and, if needed, LRCLIB can see your IP address and the title and artist from the tags or audio filename. " +
                    "If you allow ISRC, Jerkgram first sends the ISRC from the tags to LRC.RED when available. " +
                    "No audio or chat data is sent. " +
                    "Lyrics are saved on this device. " +
                    "Automatic results may update. " +
                    "Your manual choices and timing adjustments are kept. " +
                    "You can turn off automatic search for this account in the player menu."
            ),
            preferredStyle: .alert)
        func add(_ title: String, enabled: Bool, includeISRC: Bool = false) {
            alert.addAction(UIAlertAction(title: title, style: enabled ? .default : .cancel) { [weak self] _ in
                guard let self, self.session.version == stamp, self.session.mayReadLyrics else { return }
                self.session.desk.allow(enabled, includeISRC: includeISRC)
            })
        }
        if extending {
            alert.addAction(UIAlertAction(title: labels.cancel, style: .cancel))
        } else {
            add(labels("Не разрешать", "Don’t Allow"), enabled: false)
            add(labels("Разрешить без ISRC", "Allow Without ISRC"), enabled: true)
        }
        add(labels("Разрешить с ISRC", "Allow with ISRC"), enabled: true, includeISRC: true)
        present(alert, animated: true)
    }

    private func presentResults() {
        guard !presentingOptions, let (options, query) = session.desk.choices else { return }
        presentingOptions = true
        let stamp = version
        session.desk.dismissChoices()
        let list = TideResults(options: options, query: query, labels: labels) { [weak self] index in
            guard let self, self.visible, !self.closing, self.session.version == stamp, self.session.mayReadLyrics else { return }
            self.session.desk.choose(index, in: options, query: query)
        }
        list.didClose = { [weak self] in self?.afterSheet() }
        presentPlayerSheet(list)
    }

    private func resetDrag() {
        slider.resetTracking()
        lastProgressPixel = -1
        seekVersion = nil
        preview = nil
    }

    private func beginSeek() {
        lastProgressPixel = -1
        seekVersion = version
        guard slider.jumpedOnTouch else { return }
        pendingSeek = nil
        pane.resume()
        preview = Double(slider.value) * session.clock.duration
        session.setReactive(false)
        render(at: CACurrentMediaTime())
    }

    @objc private func slide() {
        let position = Double(slider.value) * session.clock.duration
        if !slider.hasTrackingTouch {
            // VoiceOver can adjust a released slider while UIKit still
            // reports tracking. Ignore a late echo of the rendered value.
            guard slider.value != lastProgressValue else { return }
            if seekVersion == nil && slider.isEnabled && !pausedForSheet && !suspended && !session.interrupted {
                pane.resume()
                seek(to: position, version: version)
            }
            // A rejected command may not have produced a new frame.
            if slider.value != lastProgressValue { slider.value = lastProgressValue }
            return
        }
        guard seekVersion == version else { return }
        if preview == nil {
            pane.resume()
            pendingSeek = nil
            session.setReactive(false)
        }
        preview = position
        render(at: CACurrentMediaTime())
    }

    private func settleSeek() {
        guard let value = preview, let token = seekVersion, token == version,
              !pausedForSheet, !suspended, !session.interrupted else { return }
        // Keep the gesture's version for subsequent movement, but release
        // the preview so the audible clock can advance under a resting finger.
        preview = nil
        seek(to: value, version: token)
    }

    private func cancelSeek() {
        resetDrag()
        updateClock()
        render(at: CACurrentMediaTime())
    }

    private func commit() {
        let value = preview
        let token = seekVersion
        resetDrag()
        if let value, let token {
            pane.resume()
            seek(to: value, version: token)
        }
    }

    private func seek(to value: Double, version stamp: Int) {
        guard visible, !closing, session.active, !session.loading, session.mayControlPlayback,
              UIApplication.shared.applicationState == .active, stamp == version, stamp == session.version,
              let state = session.state, value.isFinite, session.clock.duration > 0 else { return }
        let now = CACurrentMediaTime()
        let position = min(max(0, value), session.clock.duration)
        pendingSeek = TideSeek(position: position, id: state.status.seekId, began: now,
                               routeLatency: AVAudioSession.sharedInstance().outputLatency)
        if !session.seek(position, version: stamp) { pendingSeek = nil }
        updateClock()
        render(at: now)
    }

    @objc private func coverPermissionChanged() {
        automaticArtwork.stop()
        update()
    }

    @objc private func backgroundChanged() {
        mode = TidePlayerBackgroundMode.current
        update()
    }

    @objc private func environmentChanged() {
        DispatchQueue.main.async { [weak self] in
            if let self, self.skipSlide, !self.closing { self.settleSheet() }
            self?.volume.invalidateAxis()
            self?.session.refreshRoute()
            self?.update()
        }
    }

    private func updateClock(wake: Bool = false) {
        guard !pausedForSheet else { return }
        guard visible, session.active, !closing, session.mayControlPlayback, !session.loading,
              UIApplication.shared.applicationState == .active else {
            stopClock()
            return
        }
        let field = min(budget.fieldFPS, background.fieldLimit)
        if TideProbe.enabled {
            let process = ProcessInfo.processInfo
            let current = TideProbe.Mode(screen: profileID, thermal: process.thermalState.rawValue, lowPower: process.isLowPowerModeEnabled,
                                         reduce: reduce, opaque: background.isHidden, wantsMetal: mode == .dynamic,
                                         ready: background.dynamic, failed: background.failed,
                                         field: background.dynamic ? field : 0, visible: background.fieldVisible,
                                         failure: background.failureCode, retries: background.retryCount,
                                         tier: background.qualityTier, quality: max(budget.textQuality, pressure.quality).rawValue,
                                         voice: UIAccessibility.isVoiceOverRunning, reading: hasWords)
            if current != profiledMode {
                profiledMode = current
                current.record()
            }
        }
        // Observe fallback and thermal changes on a paused track as well.
        // Profiling must never keep the screen clock or the audio tap alive.
        guard wake || flight != nil || session.clock.playing || pane.settling || background.settling || chrome.settling || trackingSeek else {
            stopClock()
            return
        }
        session.setReactive(budget.reactiveField && background.dynamic && background.fieldVisible &&
                            field > 0 && !share.presenting && presentedViewController == nil &&
                            preview == nil && pendingSeek == nil)
        let link = displayLink ?? CADisplayLink(target: target, selector: #selector(FrameTarget.step(_:)))
        updateRate(link)
        if displayLink == nil {
            TideProbe.lifecycle("ClockStart", session: sessionID, screen: profileID)
            link.add(to: .main, forMode: .common)
            displayLink = link
            slider.hasDisplayLink = true
        }
    }

    private func stopRendering() {
        session.desk.setRefreshActive(false)
        pendingPresentation = nil
        resetChrome()
        snapStage()
        pendingSeek = nil
        resetDrag()
        stopClock()
        pane.stopRendering()
        session.desk.holdRefreshPresentation(false)
        queue.hide()
        background.stopRendering()
        needsBackdrop = true
    }

    private func updateRate(_ link: CADisplayLink) {
        let visibleField = background.dynamic ? min(budget.fieldFPS, background.fieldLimit) : 0
        let hz = budget.displayRate(field: visibleField, animating: moving || chrome.settling ||
                                    trackingSeek || (hasWords && pane.animatesText))
        if displayLink == nil || target.targetFPS != hz {
            target.last = nil
            target.targetFPS = hz
            let fps = Float(hz)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(48, fps), maximum: fps, preferred: fps)
        }
    }

    private func stopClock() {
        if displayLink != nil {
            TideProbe.lifecycle("ClockStop", session: sessionID, screen: profileID)
            background.pauseMotion()
        }
        displayLink?.invalidate()
        displayLink = nil
        slider.hasDisplayLink = false
        target.last = nil
        pressure = TideTextPressure()
        session.setReactive(false)
    }

    fileprivate func display(at time: Double, fps: Int) {
        slider.reconcileTracking()
        guard hasWords && pane.animatesText && !moving && visible && !closing else {
            render(at: time)
            return
        }
        let start = CACurrentMediaTime()
        render(at: time)
        guard displayLink != nil else { return }
        let previous = pressure.quality
        pressure.record(cost: CACurrentMediaTime() - start, fps: fps)
        if TideProbe.enabled && pressure.quality != previous { updateClock() }
    }

    private func render(at time: Double) {
        // Transport updates may call this directly when the clock is off.
        guard !pausedForSheet, visible, !closing, !session.loading, session.mayControlPlayback else { return }
        guard UIApplication.shared.applicationState == .active else { stopClock(); return }
        let interval = TideProbe.begin("Render")
        let begin = TideProbe.enabled ? CACurrentMediaTime() : 0
        defer {
            TideProbe.end("Render", interval)
            if TideProbe.enabled { TideProbe.render(CACurrentMediaTime() - begin, screen: profileID) }
        }
        if let began = pendingPresentation {
            TideProbe.response(at: CACurrentMediaTime(), began: began, target: time, screen: profileID)
            pendingPresentation = nil
        }
        advanceFlight(at: time)
        advanceChrome(at: time)
        let clock = session.clock
        if var seek = pendingSeek {
            let status = session.state?.status
            var bufferingAt: Double?
            if case .buffering? = status?.status { bufferingAt = status?.timestamp }
            let waiting = seek.waiting(at: time, id: status?.seekId, audible: session.audiblePosition(at: time),
                                       rate: clock.rate, bufferingAt: bufferingAt)
            pendingSeek = waiting ? seek : nil
            if !waiting { updateClock() }
        }
        let override = preview ?? pendingSeek?.position
        let position = override ?? clock.position(at: time)
        let fraction = clock.duration > 0 ? min(1, max(0, position / clock.duration)) : 0
        // The rail and both labels share one position, even while UIKit
        // still reports isTracking after a release. Skip subpixel updates.
        let width = slider.bounds.width
        let pixel = TideTransportGeometry.pixel(fraction: fraction, width: width, scale: traitCollection.displayScale)
        if pixel != lastProgressPixel || width != lastProgressWidth || preview != nil || pendingSeek != nil {
            lastProgressPixel = pixel
            lastProgressWidth = width
            lastProgressValue = Float(fraction)
            if slider.value != lastProgressValue { slider.value = lastProgressValue }
        }
        let second = Int(min(864000, position))
        if lastSecond != second || lastDuration != clock.duration {
            lastDuration = clock.duration
            current.text = slider.isEnabled ? minuteText(position) : "–:––"
            remaining.text = slider.isEnabled ? "−" + minuteText(clock.duration - position) : nil
            slider.accessibilityValue = current.text
            lastSecond = second
        }
        let live = clock.playing && override == nil
        background.update(at: time, motion: { self.session.sample(at: time) },
                          playing: live, budget: budget)
        if hasWords {
            pane.quality = max(budget.textQuality, pressure.quality)
            pane.render(at: override ?? session.audiblePosition(at: time), host: time, animated: preview == nil && !reduce)
        }
        if !clock.playing && displayLink != nil && !background.settling && !pane.settling && !chrome.settling && flight == nil && !trackingSeek {
            stopClock()
        } else if displayLink == nil && (background.settling || pane.settling || chrome.settling || flight != nil || trackingSeek) {
            updateClock()
        } else if let displayLink {
            // A word or a transition can begin or end with no new player
            // status. Only write the link range when its target changes.
            updateRate(displayLink)
        }
    }

    private func placeSheet(_ y: CGFloat) {
        sheet.transform = CGAffineTransform(translationX: 0, y: y)
        // The clipped label meets its counterpart under the clock, instead
        // of crossing the screen as a second copy of the memory readout.
        memory.transform = CGAffineTransform(translationX: 0, y: -y)
    }

    private func catchSheet() {
        guard let sheetAnimator else { return }
        let y = sheet.layer.presentation()?.affineTransform().ty ?? sheet.transform.ty
        self.sheetAnimator = nil
        if sheetAnimator.state == .active { sheetAnimator.stopAnimation(true) }
        placeSheet(max(0, min(view.bounds.height, y)))
    }

    private func settleSheet() {
        catchSheet()
        pullStart = 0
        placeSheet(0)
    }

    private func slideSheet(to end: CGFloat, speed: CGFloat = 0, opening: Bool = false,
                            completion: (() -> Void)? = nil) {
        catchSheet()
        let remaining = end - sheet.transform.ty
        guard !skipSlide, abs(remaining) > 1, UIView.areAnimationsEnabled else {
            placeSheet(end)
            completion?()
            return
        }
        // Ease out from the tap. On release keep the finger's velocity,
        // with a bounded first handle and a stationary landing.
        let travel = min(1, abs(remaining) / max(1, view.bounds.height))
        let duration = opening ? 0.46 : max(0.16, 0.36 * sqrt(Double(travel)))
        let rate = TideStage.releaseSpeed(speed, remaining: remaining)
        let lead = opening ? 0.64 : min(0.94, max(0, 0.26 * rate * CGFloat(duration)))
        let animator = UIViewPropertyAnimator(duration: duration, controlPoint1: CGPoint(x: 0.26, y: lead),
                                              controlPoint2: CGPoint(x: opening ? 0.32 : 0.48, y: 1)) { [weak self] in
            self?.placeSheet(end)
        }
        sheetAnimator = animator
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, let animator, self.sheetAnimator === animator else { return }
            self.sheetAnimator = nil
            completion?()
        }
        animator.startAnimation()
    }

    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        guard !closing, visible else { return }
        if gesture.state == .began {
            catchSheet()
            pullStart = sheet.transform.ty
            gesture.setTranslation(.zero, in: view)
        }
        let distance = min(view.bounds.height, max(0, pullStart + gesture.translation(in: view).y))
        let speed = gesture.velocity(in: view).y
        switch gesture.state {
        case .began, .changed:
            if !skipSlide { placeSheet(distance) }
        case .ended where TideStage.dismiss(distance: distance, speed: speed, height: view.bounds.height):
            close(speed: speed)
        case .ended, .cancelled, .failed:
            slideSheet(to: 0, speed: gesture.state == .ended ? speed : 0)
        default: break
        }
    }

    override func accessibilityPerformEscape() -> Bool { close(); return true }

    func close(immediate: Bool = false, speed: CGFloat = 0) {
        guard !closing || immediate else { return }
        closing = true
        automaticArtwork.stop()
        coverPicker?.invalidate()
        share.cancel()
        session.desk.setRefreshActive(false)
        memory.setSource(nil)
        stopClock()
        session.setExpanded(false)
        // Freeze the visible frame through the ordinary slide. viewWillDisappear
        // clears it after the flight. Revocation and background hide immediately.
        let finish = { [weak self] in
            guard let self, !self.dismissStarted else { return }
            self.dismissStarted = true
            self.presentingViewController?.dismiss(animated: false)
        }
        if immediate || skipSlide || !arrived || !visible {
            catchSheet()
            stopRendering()
            presentedViewController?.viewIfLoaded?.isHidden = true
            viewIfLoaded?.isHidden = true
            finish()
        } else {
            slideSheet(to: view.bounds.height, speed: speed, completion: finish)
        }
    }

    deinit {
        TideProbe.lifecycle("Released", session: sessionID, screen: profileID)
        displayLink?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }
}
