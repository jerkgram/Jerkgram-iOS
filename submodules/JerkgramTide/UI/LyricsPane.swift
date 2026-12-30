import Display
import UIKit

@MainActor
func symbol(_ name: String, _ label: String, _ size: CGFloat = 19) -> UIButton {
    let button = UIButton(type: .system)
    button.setImage(UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)), for: .normal)
    button.accessibilityLabel = label
    button.tintColor = .label
    return button
}

private final class VerseScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool {
        view is TideLineCell || super.touchesShouldCancel(in: view)
    }
}

@MainActor
final class LyricsPane: UIView, UIScrollViewDelegate {
    private let session: TelegramSession
    var labels = TideLanguage("en") {
        didSet {
            guard oldValue != labels else { return }
            for cell in cells.values { cell.localize(labels) }
            if rendering { update(soften: soften) }
        }
    }
    private let scroll = VerseScrollView()
    // Fixed to the reading window, independent of the scroll offset. When a
    // notice is present its lower edge is the start of the upper fade.
    private let readingWindow = UIView()
    var glow = TideGlow() {
        didSet { if glow != oldValue { needsAnchor = true; setNeedsLayout() } }
    }
    private let lookup = UIButton(type: .system)
    private let info = UILabel()
    private let fade = CAGradientLayer()
    private let dots = [CALayer(), CALayer(), CALayer()]
    private let measure = TideRenderSlot()
    private static let typesetter = DispatchQueue(label: "Jerkgram.Tide.Measure", qos: .userInitiated)
    private var boxes: [CGRect] = []
    private var texts: [String] = []
    private var pauses: [TidePause] = []
    private var cells: [Int: TideLineCell] = [:]
    private var travel = TideTravel()
    private var voiceCursor = TideVoiceCursor()
    private var rasters = TideLineCell.Rasters()
    private var suspended = false
    private var displayed: Lyrics?
    private var score: Score? {
        if case let .timed(value)? = displayed { return value }
        return nil
    }
    private var rendering = false
    private var generation = -1
    private var contentRevision = -1
    var profileID = 0
    var anchorHeight: CGFloat = 0 {
        didSet { if oldValue != anchorHeight { needsAnchor = true; setNeedsLayout() } }
    }
    var dockOcclusion: CGFloat = 0 {
        didSet { if oldValue != dockOcclusion { updateMask() } }
    }
    var canExpand: Bool { !texts.isEmpty && !boxes.isEmpty }
    var browsingLyrics: Bool {
        (score != nil && browsing) || scroll.isTracking || scroll.isDragging || scroll.isDecelerating
    }
    private var readingHeight: CGFloat { max(1, scroll.bounds.height - dockOcclusion) }
    private var fixedHeight: CGFloat {
        max(1, (anchorHeight > 0 ? anchorHeight : bounds.height) - readingWindow.frame.minY)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        point.y < bounds.height - dockOcclusion && glow.column(bounds).contains(point)
            && super.point(inside: point, with: event)
    }

    private func updateMask() {
        let mask = TideGlow.fade(in: readingWindow.bounds, occluded: dockOcclusion)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = mask.frame
        fade.locations = [0, NSNumber(value: Double(mask.top)), NSNumber(value: Double(mask.bottom)), 1]
        CATransaction.commit()
    }
    var quality: TideTextQuality = .full
    private var browsing = false
    private var readingReturn = TideReadingReturn()
    private var movingInk = false
    private var lead: Int?
    private var lastPause: TidePause?
    private var lastFrame: Double?
    private var lastPosition = 0.0
    private var measuredWidth: CGFloat = -1
    private var entrance = 1.0
    private var entranceAnchor: Int?
    private var revealStart: Double?
    private var needsAnchor = true
    private var soften = true
    private var lastVoices: TideProbe.Vocals?
    private var wasStill = false
    private var wasVoiceOver = false
    private var baseFont = TideLyricFont(system: .systemFont(ofSize: 32, weight: .bold))
    private var harmonyFont = TideLyricFont(system: .systemFont(ofSize: 23, weight: .semibold))
    private var labelFontRevision: Int?
    private var requestedFontRevision: Int?
    private var appliedFontRevision: Int?
    private weak var heldLine: TideLineCell?
    private var selectedRow: Int?
    private var snapFocus = false
    private var timeShift = 0.0
    private var duration = 0.0
    var onSeek: ((Double, Int) -> Void)?
    var onLookup: (() -> Void)?
    var requestFrame: (() -> Void)?
    var animatesText: Bool { !suspended && rendering && (movingInk || settling) }
    var settling: Bool { revealStart != nil || travel.moving || cells.values.contains { $0.settling } }

    init(session: TelegramSession) {
        self.session = session
        super.init(frame: .zero)
        scroll.delaysContentTouches = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delegate = self
        for item in [readingWindow, lookup, info] as [UIView] { addSubview(item) }
        readingWindow.addSubview(scroll)
        refreshLabelFonts()
        lookup.tintColor = .label
        lookup.titleLabel?.adjustsFontSizeToFitWidth = true
        lookup.titleLabel?.minimumScaleFactor = 0.7
        lookup.titleLabel?.numberOfLines = 2
        lookup.titleLabel?.textAlignment = .center
        lookup.backgroundColor = UIColor.label.withAlphaComponent(0.13)
        lookup.layer.cornerRadius = 19
        lookup.layer.cornerCurve = .continuous
        lookup.addAction(UIAction { [weak self] _ in self?.onLookup?() }, for: .touchUpInside)
        fade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        fade.locations = [0, 0.105, 0.835, 1]
        readingWindow.layer.mask = fade
        info.textColor = .secondaryLabel
        info.textAlignment = .center
        info.numberOfLines = 3
        info.adjustsFontSizeToFitWidth = true
        info.minimumScaleFactor = 0.73
        for dot in dots {
            scroll.layer.addSublayer(dot)
            dot.bounds = CGRect(x: 0, y: 0, width: 9, height: 9)
            dot.cornerRadius = 4.5
            dot.shadowRadius = TideGlow.shadowRadius
            dot.shadowOffset = .zero
            dot.isHidden = true
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory
            || previousTraitCollection?.displayScale != traitCollection.displayScale
            || traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) else { return }
        measuredWidth = -1
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let column = glow.column(bounds)
        let w = column.width, h = anchorHeight > 0 ? anchorHeight : bounds.height
        let note: CGFloat = info.isHidden || texts.isEmpty ? 0 : min(62, max(0, h - 88), max(36, h / 4))
        let actionWidth = min(224, w)
        let buttonY = max(0, min(h - 44, max(64, h * 0.53)))
        lookup.frame = CGRect(x: column.midX - actionWidth / 2, y: buttonY, width: actionWidth, height: 44)
        let infoHeight = texts.isEmpty ? min(88, max(0, buttonY - 6)) : note
        let infoTop = texts.isEmpty ? max(0, buttonY - 6 - infoHeight) : 0
        info.frame = CGRect(x: column.minX + 6, y: infoTop, width: max(0, w - 12), height: infoHeight)
        let resized = scroll.bounds.height != bounds.height - note
        readingWindow.frame = CGRect(x: 0, y: note, width: bounds.width, height: max(1, bounds.height - note))
        scroll.frame = readingWindow.bounds
        updateMask()
        guard rendering, w > 0 else { return }
        if measuredWidth != w {
            measureRows(w)
        } else if resized || needsAnchor {
            needsAnchor = true
            updateInsets()
            drawRows(at: CACurrentMediaTime(), animated: false)
        }
    }

    private func clearRows() {
        rasters = TideLineCell.Rasters()
        voiceCursor = TideVoiceCursor()
        movingInk = false
        for cell in cells.values { cell.stopRendering(); cell.removeFromSuperview() }
        cells.removeAll()
        for dot in dots { dot.isHidden = true }
        scroll.layer.removeAnimation(forKey: "tide.seek")
    }

    // PlayerScreen owns the sole Display notification observer. Coalesce
    // repeated notifications, including a provisional face becoming ready.
    private func refreshLabelFonts() {
        let revision = Font.jerkgramRevision
        guard labelFontRevision != revision else { return }
        labelFontRevision = revision
        lookup.titleLabel?.font = Font.jerkgram(ofSize: 16, weight: .semibold)
        info.font = Font.jerkgram(ofSize: 15, weight: .medium)
        if texts.isEmpty { setNeedsLayout() }
    }

    func refreshFont() {
        refreshLabelFonts()
        guard rendering, !texts.isEmpty, measuredWidth >= 0,
              requestedFontRevision != Font.jerkgramRevision else { return }
        measure.cancel()
        measuredWidth = -1
        setNeedsLayout()
    }

    private func measureRows(_ width: CGFloat) {
        measure.cancel()
        let revision = Font.jerkgramRevision
        requestedFontRevision = revision
        let replacing = !boxes.isEmpty && appliedFontRevision != revision
        revealStart = nil
        if !replacing {
            clearRows()
            boxes = []
        }
        measuredWidth = width
        guard !texts.isEmpty else { return }
        let pair = TideLyricFont.pair(size: score == nil ? 25 : TideVerseLayout.fontSize(width: width), traits: traitCollection)
        // Reproject only the source score. The on-screen copy may already
        // have had its multi-agent phrases split for independent wrapping.
        let original = session.score, fallback = texts, trackDuration = duration
        measure.submit(on: Self.typesetter) { [weak self] ticket in
            guard ticket.current else { return }
            let display = original?.forDisplay(duration: trackDuration)
            let rows = display?.lines.map(\.text) ?? fallback
            let parts = display?.parts ?? []
            let pauses = display.map { TidePause.pauses(in: $0) } ?? []
            let gaps = Set(pauses.map(\.before))
            let leadStyle = pair.lead.attributes, harmonyStyle = pair.harmony.attributes
            var y = CGFloat.zero
            var frames = [CGRect]()
            for (i, text) in rows.enumerated() {
                guard ticket.current else { return }
                if gaps.contains(i) { y += 46 }
                let backing = parts.indices.contains(i) && parts[i].isBacking
                let lane = display?.lane(i) ?? .natural
                let inset = TideVerseLayout.inset(display?.hasVocalRoles == true ? lane : .natural, width: width, backing: backing)
                let size = CGSize(width: inset.width, height: .greatestFiniteMagnitude)
                let rect = (text as NSString).boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                          attributes: backing ? harmonyStyle : leadStyle, context: nil)
                let nextBacking = display?.backingParent(i + 1) == i
                let height = text.isEmpty ? 0 : TideVerseLayout.height(ink: rect.height, backing: backing, followedByBacking: nextBacking)
                frames.append(CGRect(x: inset.x, y: y, width: size.width, height: height))
                y += height
            }
            let measured = frames
            DispatchQueue.main.async { [weak self] in
                guard ticket.current, let self, self.rendering,
                      self.session.version == self.generation, self.session.desk.contentRevision == self.contentRevision else { return }
                guard revision == Font.jerkgramRevision else { self.refreshFont(); return }
                // During warm-up keep a coherent old layout until the swap.
                // Discard all masks, caches and outstanding shape tickets
                // together, without touching playback or the lyric selection.
                let manual = self.browsing || self.scroll.isDragging || self.scroll.isDecelerating || UIAccessibility.isVoiceOverRunning
                let anchor = replacing && manual ? TideLyricFontAnchor(frames: self.boxes,
                    y: self.scroll.contentOffset.y + self.scroll.contentInset.top) : nil
                if replacing {
                    self.clearRows()
                    self.heldLine = nil
                    self.snapFocus = true
                }
                self.baseFont = pair.lead
                self.harmonyFont = pair.harmony
                self.appliedFontRevision = revision
                if let display {
                    self.displayed = .timed(display)
                    self.texts = rows
                    self.pauses = pauses
                }
                self.boxes = measured
                self.needsAnchor = true
                self.updateInsets()
                if let offset = anchor?.offset(frames: measured, top: self.scroll.contentInset.top,
                                              bottom: self.scroll.contentInset.bottom, viewport: self.scroll.bounds.height) {
                    self.scroll.contentOffset = CGPoint(x: 0, y: offset)
                    self.travel = TideTravel(Double(offset))
                }
                let now = CACurrentMediaTime()
                if !replacing, self.entrance == 1, !UIAccessibility.isReduceMotionEnabled && !UIAccessibility.isVoiceOverRunning {
                    self.revealStart = now
                }
                self.drawRows(at: now, animated: false)
                self.requestFrame?()
            }
        }
    }

    private func updateInsets() {
        let h = scroll.bounds.height
        scroll.contentSize = CGSize(width: scroll.bounds.width, height: boxes.last?.maxY ?? 0)
        let top = score == nil ? fixedHeight * 0.11 : TideVerseLayout.top(height: fixedHeight)
        // The last line can be scrolled above the transport without moving the
        // anchor or changing the scroll range while the panel is in flight.
        let bottom = score == nil ? max(0, h - fixedHeight * 0.85) : max(0, h - top)
        scroll.contentInset = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }

    func suspend() {
        suspended = true
        readingReturn.reset()
        movingInk = false
        lastFrame = nil
        heldLine = nil
        if scroll.isDecelerating { scroll.setContentOffset(scroll.contentOffset, animated: false) }
    }

    func continueReading() {
        guard suspended else { return }
        suspended = false
        readingReturn.reset()
    }

    func stopRendering() {
        guard rendering else { return }
        rendering = false
        readingReturn.reset()
        movingInk = false
        selectedRow = nil
        snapFocus = false
        measure.cancel()
        measuredWidth = -1
        clearRows()
        travel = TideTravel()
        boxes = []
        displayed = nil
        texts = []
        lastFrame = nil
        entranceAnchor = nil
        revealStart = nil
        lastPosition = 0
        lastVoices = nil
    }

    func update(soften: Bool) {
        if self.soften != soften {
            self.soften = soften
            clearRows()
        }
        if !session.clock.playing { readingReturn.reset() }
        let resuming = !rendering
        rendering = true
        let action = session.fetching ? labels.stopSearch : labels.findLyrics
        if lookup.title(for: .normal) != action { lookup.setTitle(action, for: .normal) }
        if resuming || contentRevision != session.desk.contentRevision || generation != session.version {
            stopRendering()
            rendering = true
            displayed = session.lyrics
            contentRevision = session.desk.contentRevision
            generation = session.version
            lead = nil
            lastPause = nil
            browsing = false
            pauses = []
            switch displayed {
            case let .timed(score):
                texts = score.lines.map(\.text)
            case let .plain(lines): texts = lines
            default: texts = []
            }
        }
        if timeShift != session.shift || duration != session.clock.duration {
            timeShift = session.shift
            duration = session.clock.duration
            for (row, cell) in cells { configureSeek(cell, row: row) }
        }
        lookup.isHidden = !texts.isEmpty || session.desk.restoring || session.desk.track == nil
        var status = session.message
        if status.isEmpty {
            switch displayed {
            case .none:
                if !session.mayReadLyrics { status = labels("Поиск недоступен без подтверждения статуса защиты.", "Search is unavailable until content protection is verified.") }
                else if session.desk.track == nil { status = labels("Для поиска нужна запись длительностью от 1 секунды до часа.", "Search requires a track between one second and one hour long.") }
                else if session.desk.restoring { status = labels("Проверка сохранённого текста…", "Checking saved lyrics…") }
                else { status = session.desk.permission.automated ? labels("Текст не найден", "No lyrics found") : labels("Автопоиск выключен", "Automatic search is off") }
            case .instrumental?: status = labels("Инструментальная запись", "Instrumental")
            case .plain?: status = labels("Без синхронизации", "Unsynced lyrics")
            case .timed?: break
            }
        }
        if info.text != status { info.text = status }
        if info.isHidden != status.isEmpty || measuredWidth < 0 {
            info.isHidden = status.isEmpty
            setNeedsLayout()
        }
    }

    /// Driven by the same progress as the cover. Apply the pose immediately
    /// so reversing a pan while paused cannot leave a displaced verse behind.
    func setEntrance(_ fraction: Double) {
        let clamped = max(0, min(1, fraction))
        guard entrance != clamped else { return }
        entrance = clamped
        revealStart = nil
        if clamped == 0 || clamped == 1 { entranceAnchor = nil }
        else if entranceAnchor == nil { entranceAnchor = lead }
        guard !suspended, rendering, !boxes.isEmpty, generation == session.version else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (i, cell) in cells { place(cell, index: i, progress: clamped, row: lead ?? 0) }
    }

    private func place(_ cell: TideLineCell, index: Int, progress: Double, row: Int) {
        let offset = scroll.contentOffset.y - CGFloat(travel.offset(index))
        let entry = TideInk.entrance(progress: progress, relative: index - (entranceAnchor ?? row))
        let center = CGPoint(x: glow.side + boxes[index].midX, y: boxes[index].midY + offset + CGFloat(entry.offset))
        if cell.center != center { cell.center = center }
        if cell.alpha != CGFloat(entry.opacity) { cell.alpha = CGFloat(entry.opacity) }
    }

    func render(at time: Double, host: Double, animated: Bool) {
        guard rendering, generation == session.version else { return }
        if browsing, score != nil, !suspended, readingReturn.due(host: host, playing: session.clock.playing,
            interacting: scroll.isTracking || scroll.isDragging || scroll.isDecelerating || UIAccessibility.isVoiceOverRunning) {
            resume()
        }
        let start = selectedRow.flatMap { score?.lines[$0].start }
        lastPosition = TideSeek.lyricTime(position: time, shift: session.shift, start: start)
        drawRows(at: host, animated: animated)
    }

    private func visibleRange(_ y: CGFloat) -> Range<Int> {
        let padding: CGFloat = 170
        var low = 0, high = boxes.count
        while low < high {
            let mid = (low + high) / 2
            if boxes[mid].maxY < y - padding { low = mid + 1 } else { high = mid }
        }
        high = low
        while high < boxes.count && boxes[high].minY <= y + readingHeight + padding { high += 1 }
        return low..<high
    }

    private func drawRows(at host: Double, animated: Bool) {
        guard !suspended, rendering, !boxes.isEmpty, generation == session.version else { return }
        let dt = min(0.08, max(0, host - (lastFrame ?? host)))
        lastFrame = max(host, lastFrame ?? host)
        let time = lastPosition
        let score = self.score
        let voices = score.map { voiceCursor.voices(at: time, score: $0) }
        let singing = voices?.active ?? []
        let pause = singing.isEmpty ? TidePause.at(time, in: pauses) : nil
        var row = pause?.before ?? score?.readingAnchor(at: time, active: singing) ?? 0
        // A second singer may already be lit, but the first voice owns
        // the camera until it releases. Make an exception for an offscreen
        // lead, or when the user explicitly seeks another visible voice.
        let available = TideVerseLayout.capacity(fixedHeight: fixedHeight, top: scroll.contentInset.top)
        row = TideVerseLayout.phraseAnchor(row, score: score, active: singing, frames: boxes, available: available)
        if let selectedRow, !singing.contains(selectedRow) { self.selectedRow = nil }
        row = TideVerseLayout.anchor(row, active: singing, preferred: selectedRow ?? voices?.index,
                                     frames: boxes, available: available)
        let voice = UIAccessibility.isVoiceOverRunning
        let manual = browsing || scroll.isDragging || scroll.isDecelerating || voice
        let clearText = manual || traitCollection.accessibilityContrast == .high || UIAccessibility.isReduceTransparencyEnabled
        let holding = !manual && heldLine?.isTracking == true
        if TideProbe.enabled {
            let state = TideProbe.Vocals(screen: profileID, active: singing.count,
                right: singing.filter { score?.lane($0) == .trailing }.count,
                group: singing.filter { score?.lane($0) == .ensemble }.count,
                backing: singing.filter { score?.part($0)?.isBacking == true }.count,
                pause: pause != nil, manual: manual, expanded: dockOcclusion < 1 && bounds.height > fixedHeight + 1)
            if lastVoices != state {
                lastVoices = state
                state.record()
            }
        }
        let still = UIAccessibility.isReduceMotionEnabled || voice
        if still != wasStill || voice != wasVoiceOver {
            wasStill = still
            wasVoiceOver = voice
            scroll.layer.removeAnimation(forKey: "tide.seek")
            snapFocus = true
            needsAnchor = true
        }
        var progress = still ? 1 : entrance
        if let start = revealStart {
            if still || host >= start + 0.31 { revealStart = nil }
            else { progress = min(progress, max(0, (host - start) / 0.31)) }
        }
        // A lyric boundary can pass halfway through a drag. Retain the
        // gesture's stagger order even while playback advances underneath.
        if progress == 1 || progress == 0 { entranceAnchor = nil }
        else if entranceAnchor == nil { entranceAnchor = row }
        if !manual && !holding && (needsAnchor || lead != row || pause != lastPause) {
            let offset = boxes[row].minY - scroll.contentInset.top - (pause == nil ? 0 : 46)
            let interval: Double
            if let score, row > 0 {
                interval = (score.lines[row].start - score.lines[row - 1].start) / max(0.1, session.clock.rate)
            } else { interval = 1 }
            let crossfade = travel.follow(Double(offset), row: row, interval: interval,
                                          viewport: Double(fixedHeight), animated: animated && !still && !needsAnchor)
            if crossfade {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.21
                scroll.layer.add(fade, forKey: "tide.seek")
            }
            lead = row
            lastPause = pause
            needsAnchor = false
        }
        if still && !holding { travel.stopMotion(manualOffset: manual ? Double(scroll.contentOffset.y) : nil) }
        if manual {
            if !still { travel.drag(to: Double(scroll.contentOffset.y), dt: dt) }
        } else if !holding {
            // A stationary finger keeps the same target while media time,
            // overlapping masks and vocal focus continue to advance.
            travel.step(dt: dt, rows: visibleRange(CGFloat(travel.camera.value)))
            let y = CGFloat(travel.camera.value)
            if scroll.contentOffset.y != y { scroll.contentOffset = CGPoint(x: 0, y: y) }
        }
        let range = visibleRange(scroll.contentOffset.y)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (i, cell) in cells where !range.contains(i) && !cell.isTracking {
            cell.stopRendering()
            cell.removeFromSuperview()
            cells.removeValue(forKey: i)
        }
        let ink = UIColor.label.resolvedColor(with: traitCollection)
        // Prioritize the current phrase on a cold open. Once populated,
        // iteration never allocates or sorts another list of row indices.
        var nextWord: Double?
        let prioritize = cells.isEmpty && range.contains(row)
        if prioritize && boxes[row].height > 0 {
            _ = makeCell(index: row, score: score, ink: ink)
        }
        for i in range where boxes[i].height > 0 {
            let cell = cells[i] ?? makeCell(index: i, score: score, ink: ink)
            if !holding || cell !== heldLine {
                place(cell, index: i, progress: progress, row: row)
            }
            let distance = TideVerseLayout.separation(i, anchor: row, active: singing,
                parent: score?.backingParent(i), browsing: clearText,
                upcoming: score.map { $0.lines[i].start - time })
            let active = singing.contains(i)
            cell.quality = clearText ? max(quality, .balanced) : quality
            cell.display(at: time, active: active, separation: distance, dt: dt, still: still, snap: snapFocus)
            if active, let next = cell.nextWordMotion, cell.frame.intersects(scroll.bounds) {
                nextWord = min(nextWord ?? .infinity, next)
            }
        }
        let clock = session.clock
        movingInk = TideLyricCadence.moving(playing: clock.playing, time: time, rate: clock.rate,
            nextVoice: manual ? nil : voices?.next, nextWord: nextWord, interlude: !manual && pause != nil)
        snapFocus = false
        for (i, dot) in dots.enumerated() {
            dot.isHidden = pause == nil
            guard let pause else { continue }
            let pose = TideInk.dot(index: i, progress: pause.progress(time), duration: pause.end - pause.start)
            let entry = TideInk.entrance(progress: progress, relative: pause.before - (entranceAnchor ?? row))
            let shift = scroll.contentOffset.y - CGFloat(travel.offset(pause.before))
            let lift = still ? 0 : CGFloat(pose.lift)
            dot.backgroundColor = ink.cgColor
            dot.shadowColor = ink.cgColor
            dot.shadowOpacity = still || !soften || !quality.glow ? 0 : Float(pose.glow)
            let x = glow.side + TideVerseLayout.dotsX(width: glow.column(scroll.bounds).width, lane: score?.lane(pause.before) ?? .natural)
            dot.position = CGPoint(x: x + CGFloat(i * 18), y: boxes[pause.before].minY - 23 + shift + CGFloat(entry.offset) - lift)
            dot.opacity = Float(pose.opacity * entry.opacity)
            let s = still ? 1 : CGFloat(pose.scale)
            dot.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
        }
    }

    private func makeCell(index i: Int, score: Score?, ink: UIColor) -> TideLineCell {
        let part = score?.part(i)
        let cell = TideLineCell(text: texts[i], line: score?.lines[i], lane: score?.lane(i) ?? .natural, backing: part?.isBacking == true,
                            font: part?.isBacking == true ? harmonyFont : baseFont, size: boxes[i].size,
                            color: ink, soften: soften, scale: traitCollection.displayScale, index: i, rasters: rasters, labels: labels)
        cell.quality = quality
        cell.profileID = profileID
        configureSeek(cell, row: i)
        let stamp = generation
        if score != nil {
            cell.addAction(UIAction { [weak self, weak cell] _ in
                self?.heldLine = cell
            }, for: .touchDown)
            cell.addAction(UIAction { [weak self, weak cell] _ in
                guard let self, let cell, self.cells[i] === cell else { return }
                self.seek(i, stamp: stamp)
            }, for: .touchUpInside)
        }
        cells[i] = cell
        scroll.addSubview(cell)
        return cell
    }

    private func configureSeek(_ cell: TideLineCell, row: Int) {
        let enabled = score?.destination(row: row, shift: timeShift, duration: duration) != nil
        cell.isEnabled = enabled
        cell.isUserInteractionEnabled = enabled
        cell.accessibilityTraits = enabled ? .button : .staticText
    }

    private func seek(_ row: Int, stamp: Int) {
        guard rendering, isUserInteractionEnabled, generation == stamp, stamp == session.version,
              contentRevision == session.desk.contentRevision, session.mayReadLyrics, !session.loading, let onSeek,
              let value = score?.destination(row: row, shift: session.shift, duration: session.clock.duration) else { return }
        resume()
        heldLine = nil
        selectedRow = row
        revealStart = nil
        snapFocus = true
        needsAnchor = true
        onSeek(value, stamp)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func resume() {
        readingReturn.reset()
        browsing = false
        selectedRow = nil
        scroll.layer.removeAnimation(forKey: "tide.seek")
        if scroll.isDecelerating { scroll.setContentOffset(scroll.contentOffset, animated: false) }
        lead = nil
        requestFrame?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if browsing || UIAccessibility.isVoiceOverRunning {
            // Coalesce pan callbacks into the same clock used by playback.
            requestFrame?()
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        readingReturn.reset()
        selectedRow = nil
        browsing = true
        scroll.layer.removeAnimation(forKey: "tide.seek")
        requestFrame?()
    }

}
