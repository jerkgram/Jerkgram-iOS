import CoreImage
import UIKit
import TelegramUIPreferences

extension TideDissolve {
    static func fade(_ layer: CALayer, duration: Double) {
        let effect = CATransition()
        effect.type = .fade
        effect.duration = duration
        // Same smoothstep curve as TidePalette.blend.
        effect.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3.0, 0, 2.0 / 3.0, 1)
        layer.add(effect, forKey: "tide.dissolve")
    }
}

enum TideRaster {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    static let covers = DispatchQueue(label: "Jerkgram.Tide.Album", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private static let software = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    static let queue = DispatchQueue(label: "Jerkgram.Tide.Texture", qos: .userInitiated, autoreleaseFrequency: .workItem)

    /// Only the out-of-focus planes are downsampled. Keep the same point
    /// radius and aspect ratio, with whole-pixel bounds to avoid a halo shift.
    static func soften(_ source: CGImage, radius: Double, density: Double, limit: Double) -> CGImage? {
        let ratio = min(1, limit / density)
        let w = max(1, (Double(source.width) * ratio).rounded())
        let h = max(1, (Double(source.height) * ratio).rounded())
        let transform = CGAffineTransform(scaleX: CGFloat(w) / CGFloat(source.width),
                                          y: CGFloat(h) / CGFloat(source.height))
        let input = CIImage(cgImage: source).transformed(by: transform)
        let plane = input.clampedToExtent().applyingGaussianBlur(sigma: radius * min(limit, density))
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        return context.createCGImage(plane, from: bounds) ?? software.createCGImage(plane, from: bounds)
    }

    static func palette(_ source: CGImage) -> TidePalette {
        var bytes = [UInt8](repeating: 0, count: 56 * 56 * 4)
        bytes.withUnsafeMutableBytes { pixels in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: pixels.baseAddress, width: 56, height: 56, bitsPerComponent: 8, bytesPerRow: 224,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return }
            ctx.interpolationQuality = .high
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: 56, height: 56))
        }
        return TidePalette.sample(bytes)
    }

    static func fallback(_ source: CGImage) -> CGImage? {
        let input = CIImage(cgImage: source)
        let ratio = min(1, 240 / max(input.extent.width, input.extent.height))
        let resized = input.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
        let sigma = 0.045 * Double(max(resized.extent.width, resized.extent.height))
        let blurred = resized.clampedToExtent().applyingGaussianBlur(sigma: sigma)
        return context.createCGImage(blurred, from: resized.extent)
            ?? software.createCGImage(blurred, from: resized.extent)
    }
}

@MainActor
final class TideBackdrop: UIView {
    private let sheet = CALayer()
    private var hasSheet = false
    private var mode = TidePlayerBackgroundMode.dynamic
    private let preparation = TideRenderSlot()
    private let retry = TideRenderSlot()
    private var recovery = TideFieldRecovery()
    private var recoveryAllowed = true
    private var preparing = false
    var failed: Bool { recovery.failure != .none }
    var profileID = 0
    var failureCode: Int { recovery.failure.rawValue }
    var retryCount: Int { recovery.retries }
    var qualityTier: Int { surface?.qualityTier ?? 0 }
    var fieldVisible: Bool { surface?.layer.opacity == 1 }
    private var dirty = true
    private var hasPalette = false
    var dynamic: Bool { running && hasPalette && surface != nil && mode == .dynamic && !failed }
    var fieldLimit: Int { surface?.fieldLimit ?? 0 }
    private let tint = CAGradientLayer()
    private var fallbackLight: CAGradientLayer?
    private var waitingSince: Double?
    var usingFallbackLight: Bool { fallbackLight != nil }
    private let raster = TideRenderSlot()
    private var surface: TideSurface?
    private var phase = 0.0
    private var phaseClock = TidePhaseClock()
    private var lastDraw: Double?
    private var release = TideLightRelease()
    private var dissolve = TideDissolve()
    private var running = false
    private var wasPlaying = false
    var reading = 0.0 {
        didSet {
            guard reading != oldValue else { return }
            // With a still field only the final reading pose needs a redraw.
            if lastBudget?.fieldFPS != 0 || reading == 0 || reading == 1 { dirty = true }
        }
    }
    var requestFrame: (() -> Void)?
    var settling: Bool { dynamic && (dirty || dissolve.active) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.2, green: 0.31, blue: 0.42, alpha: 1)
        isUserInteractionEnabled = false
        clipsToBounds = true
        sheet.contentsGravity = .resizeAspectFill
        for item in [sheet, tint] { layer.addSublayer(item) }
        tint.locations = [0, 0.45, 1]
        setTint()
    }

    func select(_ preference: TidePlayerBackgroundMode, budget: TideBudget) {
        let value: TidePlayerBackgroundMode = budget.useBlurredCover ? .blurredCover : preference
        let recoveryAllowed = budget.fieldFPS > 0
        guard mode != value || self.recoveryAllowed != recoveryAllowed else { return }
        let changedMode = mode != value
        mode = value
        self.recoveryAllowed = recoveryAllowed
        if !recoveryAllowed || changedMode { stopFallbackLight() }
        if !recoveryAllowed || changedMode { sheet.removeAnimation(forKey: "tide.dissolve") }
        surface?.recoveryAllowed = recoveryAllowed
        retry.cancel()
        if changedMode || recoveryAllowed { recovery = TideFieldRecovery() }
        // Restart the field from its last phase, with no accumulated delta.
        phaseClock = TidePhaseClock()
        dirty = true
        if mode == .dynamic { prepareSurface() }
        else { detachSurface() }
    }

    private func detachSurface() {
        preparation.cancel()
        preparing = false
        surface?.stop()
        surface?.layer.removeFromSuperlayer()
        surface = nil
        dissolve.finish()
        lastDraw = nil
        cadence = TideCadence()
        phaseClock = TidePhaseClock()
        release = TideLightRelease()
        dirty = true
    }

    private func fallback(_ cause: TideFieldFailure) {
        detachSurface()
        let delay = recovery.failed(cause, at: CACurrentMediaTime())
        requestFrame?()
        guard recoveryAllowed, let delay else { return }
        retry.submit(on: .main, delay: delay) { [weak self] ticket in
            DispatchQueue.main.async { [weak self] in
                guard ticket.current, let self, self.running, self.mode == .dynamic,
                      self.recoveryAllowed, self.failed else { return }
                self.recovery.retry()
                self.prepareSurface()
                self.requestFrame?()
            }
        }
    }

    // Keep motion while Metal recovers, without another timer or audio stream.
    // The full-resolution surface fades in over this layer on its first frame.
    private func updateFallbackLight(at time: Double, playing: Bool, budget: TideBudget) {
        guard playing, recoveryAllowed, budget.fieldFPS > 0, !bounds.isEmpty, window != nil else {
            if fallbackLight != nil || waitingSince != nil { stopFallbackLight() }
            return
        }
        if fieldVisible {
            // The model opacity reaches one at the start of the Metal fade.
            if fallbackLight != nil, let opacity = surface?.layer.presentation()?.opacity, opacity < 1 { return }
            if fallbackLight != nil || waitingSince != nil { stopFallbackLight() }
            return
        }
        if waitingSince == nil { waitingSince = time }
        guard fallbackLight == nil, failed || time - (waitingSince ?? time) >= 0.6 else { return }
        let light = CAGradientLayer()
        light.frame = bounds
        light.type = .radial
        light.startPoint = CGPoint(x: 0.2, y: 0.25)
        light.endPoint = CGPoint(x: 1.1, y: 1.05)
        light.colors = Self.fallbackColors(dissolve.palette)
        layer.insertSublayer(light, below: tint)
        let drift = CABasicAnimation(keyPath: "startPoint")
        drift.fromValue = NSValue(cgPoint: light.startPoint)
        drift.toValue = NSValue(cgPoint: CGPoint(x: 0.8, y: 0.7))
        drift.autoreverses = true
        drift.repeatCount = .infinity
        drift.duration = 4.5
        drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        light.add(drift, forKey: "tide.light")
        fallbackLight = light
    }

    private static func fallbackColors(_ palette: TidePalette) -> [CGColor] {
        palette.colors.prefix(3).enumerated().map { index, color in
            UIColor(red: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z),
                    alpha: index == 2 ? 0 : 0.8).cgColor
        }
    }

    private func stopFallbackLight() {
        waitingSince = nil
        fallbackLight?.removeFromSuperlayer()
        fallbackLight = nil
    }

    private func prepareSurface() {
        guard running, mode == .dynamic, surface == nil, !preparing, !failed else { return }
        preparing = true
        TideSurface.prepare(in: preparation) { [weak self] surface in
            guard let self else { return }
            self.preparing = false
            guard self.running, self.mode == .dynamic else { return }
            guard let surface else {
                self.fallback(.pipeline)
                return
            }
            self.surface = surface
            surface.profileID = self.profileID
            surface.recoveryAllowed = self.recoveryAllowed
            surface.onFailure = { [weak self, weak surface] cause in
                guard let self, self.surface === surface else { return }
                self.fallback(cause)
            }
            surface.onFirstFrame = { [weak self, weak surface] in
                guard let self, self.surface === surface else { return }
                self.recovery.delivered(at: CACurrentMediaTime())
                self.requestFrame?()
            }
            surface.onTier = { [weak self] in self?.requestFrame?() }
            self.layer.addSublayer(surface.layer)
            self.dirty = true
            self.setNeedsLayout()
            self.requestFrame?()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        setTint()
        dirty = true
        if running { requestFrame?() }
    }

    private func setTint() {
        let paper: UIColor = traitCollection.userInterfaceStyle == .dark ? .black : .white
        tint.colors = [0.56, 0.54, 0.84].map { paper.withAlphaComponent(CGFloat($0)).cgColor }
    }

    func pauseMotion() {
        stopFallbackLight()
        wasPlaying = false
        phaseClock = TidePhaseClock()
        cadence = TideCadence()
    }

    func stopRendering(keepBackdrop: Bool = false) {
        running = false
        pauseMotion()
        raster.cancel()
        retry.cancel()
        let last = dissolve.palette
        detachSurface()
        recovery = TideFieldRecovery()
        lastBudget = nil
        sheet.removeAllAnimations()
        // During validation the opaque wait view covers the player. Keep only
        // the last rendered colours and the small blurred sheet, never Metal.
        if keepBackdrop && hasPalette {
            dissolve.change(to: last, at: 0, animated: false)
            return
        }
        hasPalette = false
        hasSheet = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheet.contents = nil
        CATransaction.commit()
        dissolve = TideDissolve()
    }

    func change(to image: UIImage?) {
        running = true
        prepareSurface()
        let input = image?.cgImage
        // Keep the original cold-open grace. Only an existing cover needs
        // to survive the longer local lookup during a track change.
        let delay = input == nil ? (hasPalette ? TideDissolve.coverGrace : 0.18) : 0
        raster.submit(on: TideRaster.covers, delay: delay) { [weak self] ticket in
            let interval = TideProbe.begin("Album")
            defer { TideProbe.end("Album", interval) }
            let colors = input.map { TideRaster.palette($0) } ?? .idle
            guard ticket.current else { return }
            // The first field belongs to the first resolved artwork, whichever
            // queue finished first. Only changes to an existing field dissolve.
            DispatchQueue.main.async { [weak self] in
                guard ticket.current, let self, self.running else { return }
                let animate = self.hasPalette && self.mode == .dynamic && self.recoveryAllowed && !self.failed
                self.dissolve.change(to: colors, at: CACurrentMediaTime(), animated: animate)
                self.fallbackLight?.colors = Self.fallbackColors(colors)
                // A frozen field retains its last illumination, but a new
                // cover must not inherit the previous song's audio accent.
                if !self.recoveryAllowed { self.release = TideLightRelease() }
                self.hasPalette = true
                self.dirty = true
                if self.dynamic { self.requestFrame?() }
            }
            // Keep the fallback ready for an immediate mode change or failure.
            // Core Image must not hold up the first Metal frame.
            guard ticket.current else { return }
            let result = input.flatMap { TideRaster.fallback($0) }
            DispatchQueue.main.async { [weak self] in
                guard ticket.current, let self, self.running else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let target = self.sheet
                let covered = self.surface?.layer.presentation()?.opacity == 1
                if !covered && self.hasSheet && self.recoveryAllowed && !UIAccessibility.isReduceMotionEnabled {
                    TideDissolve.fade(target, duration: TideDissolve.background)
                } else {
                    target.removeAnimation(forKey: "tide.dissolve")
                }
                target.contents = result
                self.hasSheet = true
                CATransaction.commit()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let changed = tint.frame != bounds || (surface.map { $0.layer.frame != bounds } ?? false)
        sheet.frame = bounds.insetBy(dx: -bounds.width * 0.03, dy: -bounds.height * 0.03)
        tint.frame = bounds
        fallbackLight?.frame = bounds
        surface?.layer.frame = bounds
        CATransaction.commit()
        guard changed else { return }
        lastDraw = nil
        if running { requestFrame?() }
    }

    private var lastBudget: TideBudget?
    private var cadence = TideCadence()

    func update(at time: Double, motion: () -> LabMotion, playing: Bool, budget: TideBudget) {
        guard running, !isHidden, mode == .dynamic else { return }
        updateFallbackLight(at: time, playing: playing, budget: budget)
        let resumed = playing && !wasPlaying
        wasPlaying = playing
        if failed, playing, recoveryAllowed, budget.fieldFPS > 0, recovery.resumeIfDue(at: time, resumed: resumed) {
            let probe = TideProbe.begin("MetalRecheck")
            prepareSurface()
            TideProbe.end("MetalRecheck", probe)
            requestFrame?()
        }
        guard dynamic, let surface else { return }
        let fps = min(budget.fieldFPS, surface.fieldLimit)
        let moving = playing && fps > 0
        let live = moving || (settling && fps > 0)
        // UI-only cadence changes (e.g. opening lyrics) need not redraw a
        // still field. Reading endpoints, size or palette changes set dirty.
        let invalid = dirty || lastDraw == nil || lastBudget?.renderScale != budget.renderScale
            || lastBudget?.fieldFPS != budget.fieldFPS
        if !moving { phaseClock = TidePhaseClock() }
        guard invalid || live else { return }
        guard fps == 0 || cadence.due(time, fps: fps) else {
            if invalid { dirty = true }
            return
        }
        lastBudget = budget
        dirty = false
        let level = moving && budget.reactiveField ? motion() : LabMotion()
        let dt = phaseClock.advance(at: time, running: moving)
        phase += dt * (1 + 0.36 * level.level)
        if fps == 0 { dissolve.finish() }
        else { dissolve.advance(at: time, visible: fieldVisible) }
        if fps == 0 { cadence = TideCadence() }
        let shown = release.sample(level, dt: dt, live: moving)
        lastDraw = time
        let input = TideFieldPose(phase: phase, motion: shown, light: traitCollection.userInterfaceStyle == .light,
                                  reading: reading, palette: dissolve.palette)
        surface.draw(input, size: bounds.size, scale: budget.renderScale, animated: fps > 0)
    }
}

@MainActor
final class ArtworkStage: UIView {
    private let sleeve = UIView()
    private var generation: Int?
    private var pendingNote: DispatchWorkItem?
    private let picture = UIImageView()
    private let note = UIImageView(image: UIImage(systemName: "music.note",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 64, weight: .medium)))
    private let paper = CAGradientLayer()
    var skip: ((Bool) -> Void)?
    var toggle: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        picture.contentMode = .scaleAspectFill
        sleeve.clipsToBounds = true
        sleeve.layer.cornerCurve = .continuous
        sleeve.layer.borderWidth = 0.5
        sleeve.layer.borderColor = UIColor.white.withAlphaComponent(0.13).cgColor
        sleeve.isUserInteractionEnabled = false
        picture.layer.cornerCurve = .continuous
        paper.colors = [UIColor(red: 0.42, green: 0.54, blue: 0.64, alpha: 1).cgColor,
                        UIColor(red: 0.13, green: 0.19, blue: 0.3, alpha: 1).cgColor]
        paper.cornerCurve = .continuous
        layer.addSublayer(paper)
        note.tintColor = .white.withAlphaComponent(0.72)
        note.contentMode = .scaleAspectFit
        layer.shadowOpacity = 0.34
        layer.shadowRadius = 19
        layer.shadowOffset = CGSize(width: 0, height: 9)
        addSubview(sleeve)
        sleeve.addSubview(picture)
        sleeve.addSubview(note)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(changeTrack(_:)))
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(open)))
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func changeTrack(_ gesture: UISwipeGestureRecognizer) { skip?(gesture.direction == .left) }
    @objc private func open() { toggle?() }
    override func accessibilityActivate() -> Bool { open(); return true }

    override func layoutSubviews() {
        super.layoutSubviews()
        sleeve.frame = bounds
        picture.frame = sleeve.bounds
        sleeve.layer.cornerRadius = min(19, bounds.width * 0.175)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paper.frame = bounds
        paper.cornerRadius = sleeve.layer.cornerRadius
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: paper.cornerRadius).cgPath
        CATransaction.commit()
        note.frame = sleeve.bounds.insetBy(dx: bounds.width * 0.34, dy: bounds.height * 0.34)
    }

    func configure(title: String, image: UIImage?, version: Int, labels: TideLanguage = TideLanguage("en")) {
        accessibilityLabel = title.isEmpty ? labels.artwork : title
        pendingNote?.cancel()
        pendingNote = nil
        let initial = generation == nil
        let changed = generation != version
        generation = version
        guard picture.image !== image else { return }
        if changed, image == nil, window != nil, !UIAccessibility.isReduceMotionEnabled {
            // Embedded art may arrive just after the track metadata.
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.generation == version else { return }
                self.pendingNote = nil
                self.install(nil, animated: true)
            }
            pendingNote = work
            DispatchQueue.main.asyncAfter(deadline: .now() + TideDissolve.coverGrace, execute: work)
            return
        }
        install(image, animated: !initial)
    }

    private func install(_ image: UIImage?, animated: Bool) {
        // Animate the pixels that change. Only the placeholder path also
        // changes visibility of the note, requiring a sleeve transition.
        let target = picture.image != nil && image != nil ? picture.layer : sleeve.layer
        let other = target === picture.layer ? sleeve.layer : picture.layer
        other.removeAnimation(forKey: "tide.dissolve")
        if animated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            TideDissolve.fade(target, duration: TideDissolve.foreground)
        } else {
            target.removeAnimation(forKey: "tide.dissolve")
        }
        note.isHidden = image != nil
        picture.image = image
    }
}
