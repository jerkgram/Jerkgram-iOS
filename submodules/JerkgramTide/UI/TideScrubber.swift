import UIKit

/// Retain UISlider accessibility and control events. The whole progress rail
/// expands beneath the finger, without a knob obscuring the current position.
@MainActor
final class TideScrubber: UISlider {
    private let rail = CALayer()
    private let played = CALayer()
    private var touchStart: CGPoint?
    private weak var trackingTouch: UITouch?
    private var initial: Float = 0
    private var lastInput: Float = 0
    private(set) var jumpedOnTouch = false
    private var settleTimer: DispatchSourceTimer?
    private var needsSettle = false
    var hasDisplayLink = false {
        didSet {
            // A paused player can stop producing frames while the finger
            // is still down. Keep the existing seek deadline if one is due.
            if oldValue && !hasDisplayLink && hasTrackingTouch && !needsSettle {
                scheduleCheck(settle: false)
            }
        }
    }
    private var expanded = false
    var onExpand: ((Bool) -> Void)?
    var onBegin: (() -> Void)?
    var onRelease: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSettle: (() -> Void)?
    var hasTrackingTouch: Bool { touchStart != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        maximumTrackTintColor = .clear
        minimumTrackTintColor = .clear
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        for state in [UIControl.State.normal, .highlighted, .disabled] { setThumbImage(image, for: state) }
        rail.masksToBounds = true
        played.cornerRadius = 2
        rail.addSublayer(played)
        layer.addSublayer(rail)
        // UIKit can deliver the control event and the tracking callback
        // separately. Both finish the same touch, in either order.
        addTarget(self, action: #selector(reconcileTracking), for: [.touchUpInside, .touchUpOutside])
        addTarget(self, action: #selector(cancelTouch), for: .touchCancel)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var value: Float {
        didSet {
            guard value != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateFill()
            CATransaction.commit()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateRail(animated: false)
    }

    private func updateRail(animated: Bool) {
        let h: CGFloat = expanded ? 10 : 4
        let w = max(0, bounds.width)
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        CATransaction.setAnimationDuration(0.18)
        let ink = UIColor.label.resolvedColor(with: traitCollection)
        rail.backgroundColor = ink.withAlphaComponent(expanded ? 0.34 : 0.26).cgColor
        rail.cornerRadius = h * 0.5
        rail.frame = CGRect(x: 0, y: bounds.midY - h / 2, width: w, height: h)
        played.backgroundColor = ink.cgColor
        updateFill()
        CATransaction.commit()
    }

    private func updateFill() {
        let w = max(0, bounds.width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let progress = CGFloat(min(1, max(0, value))) * w
        let h = rail.bounds.height
        played.cornerRadius = min(progress, h) * 0.5
        played.frame = CGRect(x: rtl ? w - progress : 0, y: 0, width: progress, height: h)
    }

    private func expand(_ value: Bool) {
        guard expanded != value else { return }
        expanded = value
        updateRail(animated: !UIAccessibility.isReduceMotionEnabled)
        onExpand?(value)
    }

    // Let playback catch up when a finger rests on a new position. While
    // dragging, only the preview moves. Never start a decoder per touch event.
    private func scheduleCheck(settle: Bool) {
        needsSettle = settle
        let deadline = DispatchTime.now() + .milliseconds(150)
        if let settleTimer {
            settleTimer.schedule(deadline: deadline)
        } else {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.checkTouch() }
            }
            timer.schedule(deadline: deadline)
            settleTimer = timer
            timer.activate()
        }
    }

    private func checkTouch() {
        reconcileTracking()
        guard hasTrackingTouch else { return }
        let settle = needsSettle
        needsSettle = false
        // Only a stationary finger without display ticks needs another
        // check. Reuse this one-shot timer and never replay a held seek.
        if !hasDisplayLink { scheduleCheck(settle: false) }
        if settle && lastInput < 1 { onSettle?() }
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled, bounds.width > 0 else { return false }
        cancelTouch()
        let point = touch.location(in: self)
        touchStart = point
        trackingTouch = touch
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let x = CGFloat(rtl ? 1 - value : value) * bounds.width
        jumpedOnTouch = abs(point.x - x) > 14
        if jumpedOnTouch {
            let at = Float(min(1, max(0, point.x / bounds.width)))
            value = rtl ? 1 - at : at
        }
        initial = value
        lastInput = value
        if jumpedOnTouch || !hasDisplayLink { scheduleCheck(settle: jumpedOnTouch) }
        expand(true)
        onBegin?()
        UISelectionFeedbackGenerator().selectionChanged()
        return true
    }

    private func move(to touch: UITouch, final: Bool = false) {
        guard let start = touchStart else { return }
        let point = touch.location(in: self)
        let direction: CGFloat = effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        let delta = direction * (point.x - start.x) / max(1, bounds.width)
        let next = min(1, max(0, initial + Float(delta)))
        // Compare with the last accepted target, not the preceding event:
        // sub-point drift must neither postpone settle nor replay it on lift.
        guard next != lastInput, next == 0 || next == 1 || CGFloat(abs(next - lastInput)) * bounds.width >= 1 else { return }
        lastInput = next
        value = next
        if !final { scheduleCheck(settle: true) }
        sendActions(for: .valueChanged)
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard touch === trackingTouch else { return false }
        move(to: touch)
        return true
    }

    // Track changes and suspension invalidate the old gesture without
    // issuing a transport command or re-entering the screen's renderer.
    func resetTracking() {
        guard hasTrackingTouch else { return }
        settleTimer?.cancel()
        settleTimer = nil
        needsSettle = false
        touchStart = nil
        trackingTouch = nil
        expand(false)
    }

    // A held seek may already have reached the decoder when UIKit loses
    // the terminal callback. Reuse the display tick and settle timer.
    @objc func reconcileTracking() {
        guard hasTrackingTouch else { return }
        guard isEnabled, window != nil, let touch = trackingTouch, touch.phase != .cancelled else {
            cancelTouch()
            return
        }
        if touch.phase == .ended { releaseTouch() }
    }

    private func releaseTouch() {
        guard hasTrackingTouch else { return }
        if let touch = trackingTouch { move(to: touch, final: true) }
        resetTracking()
        onRelease?()
    }

    @objc private func cancelTouch() {
        guard hasTrackingTouch else { return }
        resetTracking()
        onCancel?()
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        guard touch == nil || touch === trackingTouch else { return }
        // A late nil event carries no identity. Only the current touch's
        // own terminal phase can release or cancel this drag.
        reconcileTracking()
    }

    override func cancelTracking(with event: UIEvent?) {
        cancelTouch()
        super.cancelTracking(with: event)
    }
}
