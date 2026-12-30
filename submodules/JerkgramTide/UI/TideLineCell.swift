import UIKit

/// Split a shaped run only at a physical gutter in the raster and a glyph
/// boundary in TextKit. Touching letters, ligatures and combining marks stay
/// together. Read the alpha channel of our own standard-range 8-bit raster.
private struct TideGlyphGutters {
    let bytes: Data
    let rowBytes: Int
    let alpha: Int
    let width: Int
    let height: Int
    let scale: CGFloat

    init?(_ source: CGImage?, scale: CGFloat) {
        guard let source, source.bitsPerComponent == 8, source.bitsPerPixel == 32,
              source.alphaInfo == .premultipliedFirst || source.alphaInfo == .premultipliedLast,
              source.bytesPerRow >= source.width * 4, let data = source.dataProvider?.data,
              CFDataGetLength(data) >= source.height * source.bytesPerRow else { return nil }
        bytes = data as Data
        width = source.width
        height = source.height
        rowBytes = source.bytesPerRow
        let reversed = source.bitmapInfo.contains(.byteOrder32Little)
        alpha = (source.alphaInfo == .premultipliedFirst) == reversed ? 3 : 0
        self.scale = scale
    }

    /// Keep a little horizontal room between the stems during the crest.
    func boundary(near x: CGFloat, in rect: CGRect) -> CGFloat? {
        let start = max(0, Int(floor(rect.minY * scale)))
        let end = min(height, Int(ceil(rect.maxY * scale)))
        let center = Int((x * scale).rounded())
        guard start < end else { return nil }
        return bytes.withUnsafeBytes { (data: UnsafeRawBufferPointer) -> CGFloat? in
            func empty(_ column: Int) -> Bool {
                guard column >= 0, column < width else { return false }
                let base = column * 4 + alpha
                for y in start..<end where data[y * rowBytes + base] > 4 { return false }
                return true
            }
            for d in 0...Int(ceil(2.4 * scale)) {
                let left = center - d, right = center + d
                if empty(left) && empty(left - 1) { return CGFloat(left) / scale }
                if d != 0 && empty(right) && empty(right - 1) { return CGFloat(right) / scale }
            }
            return nil
        }
    }
}

@MainActor
private final class TideSyllableLayer {
    let lift = CALayer()
    let ink = CALayer()
    let front = CAGradientLayer()
    private var lastSource: CGRect?
    private var lastSize: CGSize?
    private var lastRadius: CGFloat?
    private var lastRamp: (base: CGFloat, bright: CGFloat)?
    private var reversed = false

    init(image: Any?, color: CGColor) {
        ink.contents = image
        lift.addSublayer(ink)
        // The soft shadow is outside the gradient mask, so the crest can
        // spread beyond the contours without lighting the entire line.
        lift.shadowColor = color
        lift.shadowOffset = .zero
        lift.shadowRadius = TideGlow.shadowRadius
        lift.masksToBounds = false
    }

    func apply(_ rect: CGRect, source: CGRect, pose: TideInk.Pose, base: CGFloat, light: CGFloat,
               edge: CGFloat, radius: CGFloat, rtl: Bool, glow: Bool) {
        if lift.isHidden { lift.isHidden = false }
        if lastSize != rect.size {
            lastSize = rect.size
            lift.bounds = CGRect(origin: .zero, size: rect.size)
            ink.frame = lift.bounds
            lastRadius = nil
        }
        if lastSource != source {
            lastSource = source
            ink.contentsRect = source
        }
        lift.position = CGPoint(x: rect.midX, y: rect.midY - CGFloat(pose.lift) * light)
        // Preserve the gutter of a connected run. A sustained vowel may
        // grow vertically even when there is very little horizontal room.
        let scale = 1 + CGFloat(pose.scale - 1) * light
        let widthScale = min(scale, 1.075, 1 + 1.6 / rect.width)
        lift.setAffineTransform(CGAffineTransform(scaleX: widthScale, y: scale))
        let opacity = glow ? Float(pose.glow) * Float(light) : 0
        if lift.shadowOpacity != opacity { lift.shadowOpacity = opacity }

        let bright = base + (1 - base) * light
        guard edge > -radius, edge < rect.width + radius else {
            if ink.mask != nil { ink.mask = nil }
            ink.opacity = Float(edge < 0 ? base : bright)
            return
        }
        // Continue one gradient across all glyphs and wrapped fragments.
        // Clipping the ramp separately at every letter causes visible ticks.
        ink.opacity = 1
        if ink.mask !== front { ink.mask = front }
        // The entire ramp travels as a unit. Its padded endpoints
        // cover the fragment even at the entry and exit of the edge.
        // Only position changes per tick once the line has focus.
        if lastRadius != radius {
            lastRadius = radius
            let half = rect.width + radius
            front.bounds = CGRect(x: 0, y: 0, width: 2 * half, height: rect.height)
            var stops: [NSNumber] = [0]
            for i in 0...8 {
                let x = half + radius * (CGFloat(i) / 4 - 1)
                stops.append(NSNumber(value: Double(x / (2 * half))))
            }
            stops.append(1)
            front.locations = stops
        }
        if reversed != rtl || lastRamp == nil {
            reversed = rtl
            front.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)
            front.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
        }
        if lastRamp?.base != base || lastRamp?.bright != bright {
            lastRamp = (base, bright)
            var colors: [CGColor] = []
            for i in -1...9 {
                let t = TideInk.Front.intensity(1 - CGFloat(i) / 8)
                colors.append(CGColor(gray: 0, alpha: base + (bright - base) * t))
            }
            front.colors = colors
        }
        front.position = CGPoint(x: rtl ? rect.width - edge : edge, y: rect.height / 2)
    }
}

/// A visible verse owns a shaped image. TextKit gives both the glyphs and
/// their visual fragments, including bidi runs and words split across lines.
@MainActor
final class TideLineCell: UIControl {
    fileprivate struct Fragment {
        let rect: CGRect
        let rtl: Bool
        let clusters: [CGRect]
        let mobile: Bool
    }

    private weak var preview: UILabel?
    private let ink = CALayer()
    private let resting = CALayer()
    private let cutouts = CAShapeLayer()
    private var movingWords: [Int] = []
    private var canRaise = false
    private var raisedWords = false
    private let sharp = CALayer()
    private let near = CALayer()
    private let far = CALayer()
    private let sung = CALayer()
    private let completed = CAShapeLayer()
    private var moving: [TideSyllableLayer] = []
    private let tint: CGColor
    private let detail: Bool
    var quality: TideTextQuality = .full {
        didSet {
            if oldValue != quality {
                settledActive = false
                settledSeparation = nil
            }
        }
    }
    var profileID = 0
    private var profiledMotion: TideProbe.Motion?
    private var lastPaint: (time: Double, emphasis: Double, base: Double, quality: TideTextQuality)?
    private var geometry: [(width: CGFloat, clusters: Int, end: Double)] = []
    private var completedWords: [Int] = []
    private var hadOverflow = false
    private var fragments: [[Fragment]] = []
    private static let typesetter = DispatchQueue(label: "Jerkgram.Tide.Shape", qos: .userInitiated)
    private let shaping = TideRenderSlot()
    private let raster = TideRenderSlot()
    private(set) var nextWordMotion: Double?
    private var lastTime = 0.0
    private var lastStill = false
    private let line: LyricLine?
    private var focus: TideFocus?
    private var settledSeparation: Int?
    private var settledActive = false
    private let anchor: CGFloat
    private let backing: Bool
    private let text: String
    private let lane: TideVocalLane
    var settling: Bool { focus?.settling == true }

    init(text: String, line: LyricLine?, lane: TideVocalLane, backing: Bool, font: TideLyricFont,
         size: CGSize, color: UIColor, soften: Bool, scale: CGFloat, index: Int, rasters: Rasters, labels: TideLanguage) {
        self.line = line
        tint = color.cgColor
        detail = soften
        self.backing = backing
        self.text = text
        self.lane = lane
        let alignment: NSTextAlignment
        switch lane {
        case .leading, .additional: anchor = 0; alignment = .left
        case .trailing: anchor = 1; alignment = .right
        case .ensemble: anchor = 0.5; alignment = .center
        case .natural: anchor = 0; alignment = .natural
        }
        super.init(frame: CGRect(origin: .zero, size: size))
        isAccessibilityElement = true
        localize(labels)
        accessibilityTraits = line == nil || text.isEmpty ? .staticText : .button
        // Only the moving silhouettes extend out of the typographic row.
        // Cutouts, the completed-word mask and the viewport still clip.
        clipsToBounds = false
        ink.masksToBounds = false
        layer.addSublayer(ink)
        ink.addSublayer(resting)
        ink.addSublayer(sung)
        for plane in [sharp, near, far] { resting.addSublayer(plane) }
        ink.bounds = bounds
        resting.frame = bounds
        cutouts.fillRule = .evenOdd
        cutouts.fillColor = UIColor.black.cgColor
        ink.anchorPoint = CGPoint(x: anchor, y: 0.5)
        ink.position = CGPoint(x: size.width * anchor, y: size.height / 2)
        // Text is readable immediately, even before the raster queue catches
        // up after a long seek. Plain lyrics need no TextKit animation planes.
        // An oversized UILabel could allocate a full-resolution backing
        // store even for plain lyrics. Send such lines through the bounded
        // raster path as well, without creating an intermediate view.
        if let cached = rasters.rows.object(forKey: NSNumber(value: index)) {
            TideProbe.event("RowReuse")
            install(cached, index: index, rasters: rasters)
            return
        }
        if TideRowRaster.scale(for: size, display: scale) >= max(1, scale) {
            let label = UILabel(frame: bounds)
            label.layer.anchorPoint = ink.anchorPoint
            label.layer.position = ink.position
            label.numberOfLines = 0
            label.textAlignment = alignment
            label.isAccessibilityElement = false
            label.isUserInteractionEnabled = false
            var attributes = font.attributes
            attributes[.foregroundColor] = color
            label.attributedText = NSAttributedString(string: text, attributes: attributes)
            label.alpha = line == nil ? 1 : 0.56
            addSubview(label)
            guard line != nil else { return }
            preview = label
        }
        let animate = soften
        TideProbe.event("RowShape")
        shaping.submit(on: Self.typesetter) { [weak self, weak rasters] ticket in
            guard ticket.current else { return }
            let prepared = autoreleasepool {
                Self.shape(text: text, line: line, font: font, size: size, color: color,
                           soften: soften, scale: scale, alignment: alignment, animate: animate)
            }
            guard ticket.current, let prepared else { return }
            DispatchQueue.main.async { [weak self] in
                guard ticket.current, let self, let rasters else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.preview?.removeFromSuperview()
                self.install(Cached(prepared), index: index, rasters: rasters)
                CATransaction.commit()
            }
        }
    }

    // The pane replaces the entire cache on a width/font/color change,
    // a new document or exit. No media or account key leaves this pane.
    final class Rasters {
        fileprivate let rows = NSCache<NSNumber, Cached>()
        init() {
            rows.totalCostLimit = 8 * 1024 * 1024
            rows.countLimit = 12
        }
    }

    fileprivate final class Cached {
        fileprivate let prepared: Prepared
        fileprivate var soft: CGImage?
        fileprivate var deep: CGImage?
        fileprivate init(_ value: Prepared) { prepared = value }
        fileprivate var cost: Int {
            let images = [prepared.source, soft, deep]
            return images.compactMap { $0 }.reduce(0) { $0 + $1.bytesPerRow * $1.height }
        }
    }

    fileprivate struct Prepared: @unchecked Sendable {
        let source: CGImage
        let canvas: CGSize
        let scale: CGFloat
        let fragments: [[Fragment]]
    }

    // One isolated stack per row. No NSTextStorage, layout manager or view
    // crosses threads. The main thread receives an immutable raster and boxes.
    nonisolated private static func shape(text: String, line: LyricLine?, font: TideLyricFont,
                                          size: CGSize, color: UIColor, soften: Bool, scale: CGFloat,
                                          alignment: NSTextAlignment, animate: Bool) -> Prepared? {
        let interval = TideProbe.begin("ShapeRow")
        defer { TideProbe.end("ShapeRow", interval) }
        let box = NSTextContainer(size: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(box)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        var attributes = font.attributes
        attributes[.foregroundColor] = color
        attributes[.paragraphStyle] = paragraph
        let storage = NSTextStorage(string: text, attributes: attributes)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: box)
        let glyphs = layout.glyphRange(for: box)
        let height = max(font.value.lineHeight, ceil(layout.usedRect(for: box).height))
        // Preserve pathological long lines without allocating a screen-scale
        // bitmap of the entire song. The viewport normally spans 6–10 rows.
        let inset = TideGlow.rasterInset
        let canvas = TideGlow.canvas(width: size.width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = TideRowRaster.scale(for: canvas, display: scale)
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            layout.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: inset, y: inset))
        }
        var fragments: [[Fragment]] = []
        if let line, line.hasTimedWords {
            let gutters = soften && height <= 260 ? TideGlyphGutters(image.cgImage, scale: format.scale) : nil
            fragments = line.words.enumerated().map { index, word in
                let interval = line.wordEnd(index) - word.start
                let motion = interval >= 0.10 && animate
                var pieces: [Fragment] = []
                let span = layout.glyphRange(forCharacterRange: word.range, actualCharacterRange: nil)
                var start = span.location
                while start < NSMaxRange(span) {
                    var level: UInt8 = 0
                    _ = layout.getGlyphs(in: NSRange(location: start, length: 1), glyphs: nil, properties: nil, characterIndexes: nil, bidiLevels: &level)
                    var runEnd = start + 1
                    while runEnd < NSMaxRange(span) {
                        var next: UInt8 = 0
                        _ = layout.getGlyphs(in: NSRange(location: runEnd, length: 1), glyphs: nil, properties: nil, characterIndexes: nil, bidiLevels: &next)
                        if next != level { break }
                        runEnd += 1
                    }
                    let run = NSRange(location: start, length: runEnd - start)
                    layout.enumerateEnclosingRects(forGlyphRange: run, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: box) { rect, _ in
                        guard rect.width > 0, rect.height > 0 else { return }
                        let region = rect.offsetBy(dx: inset, dy: inset)
                        let rtl = level % 2 == 1
                        // A word boundary can fall in the middle of a connected
                        // script. Keep the ink still there and move only light.
                        guard motion, let gutters,
                              let left = gutters.boundary(near: region.minX, in: region),
                              let right = gutters.boundary(near: region.maxX, in: region), right > left else {
                            pieces.append(Fragment(rect: region, rtl: rtl, clusters: [region], mobile: false))
                            return
                        }
                        let frame = CGRect(x: left, y: region.minY, width: right - left, height: region.height)
                        var splits = [left]
                        if !rtl, run.length <= 32, run.length > 1, interval > 0.18 {
                            for index in (run.location + 1)..<NSMaxRange(run) {
                                let segment = layout.lineFragmentRect(forGlyphAt: index, effectiveRange: nil)
                                guard segment.minY <= rect.midY, segment.maxY > rect.midY else { continue }
                                let character = layout.characterIndexForGlyph(at: index)
                                guard character < storage.length,
                                      storage.mutableString.rangeOfComposedCharacterSequence(at: character).location == character else { continue }
                                let x = segment.minX + layout.location(forGlyphAt: index).x + inset
                                if x > splits.last! + 4, x < right - 4,
                                   let edge = gutters.boundary(near: x, in: frame),
                                   edge > splits.last! + 3, edge < right - 3 { splits.append(edge) }
                            }
                        }
                        splits.append(right)
                        let clusters = zip(splits, splits.dropFirst()).map { a, b in
                            CGRect(x: a, y: frame.minY, width: b - a, height: frame.height)
                        }
                        pieces.append(Fragment(rect: frame, rtl: rtl, clusters: clusters, mobile: true))
                    }
                    start = runEnd
                }
                return pieces
            }
        }
        guard let source = image.cgImage else { return nil }
        return Prepared(source: source, canvas: canvas, scale: format.scale, fragments: fragments)
    }

    private func install(_ cached: Cached, index: Int, rasters: Rasters) {
        let prepared = cached.prepared
        let source = prepared.source, size = bounds.size, canvas = prepared.canvas
        fragments = prepared.fragments
        // One already allocated mask holds all finished words. Only move
        // that plane if every boundary in the line is safe to separate
        // and the overflow path will never have to share it.
        canRaise = !fragments.isEmpty && fragments.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.mobile) }
            && fragments.reduce(0, { n, parts in
                parts.reduce(n) { $0 + $1.clusters.count }
            }) <= 64
        geometry = fragments.enumerated().map { index, parts in
            (parts.reduce(CGFloat.zero) { $0 + $1.rect.width }, parts.reduce(0) { $0 + $1.clusters.count },
             line?.wordEnd(index) ?? .infinity)
        }
        for plane in [sharp, near, far, sung] {
            plane.frame = CGRect(x: -TideGlow.rasterInset, y: (size.height - canvas.height) / 2, width: canvas.width, height: canvas.height)
        }
        cutouts.frame = sung.frame
        cutouts.contentsScale = prepared.scale
        completed.contentsScale = prepared.scale
        sharp.contents = source
        guard line != nil else { return }
        sung.contents = source
        sung.opacity = 0
        if !fragments.isEmpty {
            completed.frame = sung.bounds
            completed.fillColor = UIColor.black.cgColor
            sung.mask = completed
        }
        if let focus {
            let row = setInk(focus)
            sung.opacity = Float(focus.emphasis)
            if let line, focus.emphasis > 0, !fragments.isEmpty {
                paint(line: line, time: lastTime, still: lastStill || !detail,
                      emphasis: focus.emphasis, base: row.opacity)
            }
        }
        guard detail, canvas.height < 560 else {
            rasters.rows.setObject(cached, forKey: NSNumber(value: index), cost: cached.cost)
            return
        }
        if let soft = cached.soft, let deep = cached.deep {
            near.contents = soft
            far.contents = deep
            return
        }
        let density = Double(prepared.scale)
        raster.submit(on: TideRaster.queue) { [weak self, weak rasters] ticket in
            guard ticket.current else { return }
            let interval = TideProbe.begin("BlurRow")
            defer { TideProbe.end("BlurRow", interval) }
            let soft = TideRaster.soften(source, radius: 2.15, density: density, limit: 1.5)
            guard ticket.current else { return }
            let deep = TideRaster.soften(source, radius: 3.55, density: density, limit: 1.0)
            DispatchQueue.main.async { [weak self] in
                guard ticket.current, let self else { return }
                cached.soft = soft
                cached.deep = deep
                rasters?.rows.setObject(cached, forKey: NSNumber(value: index), cost: cached.cost)
                self.near.contents = soft
                self.far.contents = deep
                if let focus = self.focus {
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(0.18)
                    self.setInk(focus)
                    CATransaction.commit()
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    func localize(_ labels: TideLanguage) {
        let role: String
        if backing { role = labels("Бэк-вокал", "Backing vocals") }
        else if lane == .ensemble { role = labels("Вместе", "Together") }
        else if lane == .trailing { role = labels("Вторая партия", "Second voice") }
        else if lane == .additional { role = labels("Дополнительная партия", "Additional voice") }
        else { role = "" }
        accessibilityLabel = role.isEmpty ? text : role + ", " + text
    }

    func stopRendering() {
        shaping.cancel()
        raster.cancel()
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue, line != nil else { return }
            guard !UIAccessibility.isReduceMotionEnabled && !UIAccessibility.isVoiceOverRunning else {
                layer.removeAnimation(forKey: "transform")
                transform = .identity
                return
            }
            UIView.animate(withDuration: isHighlighted ? 0.12 : 0.23, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.977, y: 0.977) : .identity
            }
        }
    }

    @discardableResult
    private func setInk(_ state: TideFocus) -> TideInk.Row {
        let row = TideInk.row(emphasis: state.emphasis, blur: state.blur, backing: backing)
        let blur = near.contents == nil || far.contents == nil ? 0 : row.blur
        let a = min(1, blur * 2)
        let b = max(0, blur * 2 - 1)
        // Account for source-over compositing so that a stroke does not
        // darken then brighten again between adjacent blur planes.
        let back = row.opacity * b
        let middle = row.opacity * (a - b)
        // For line-only timing reuse the existing low-resolution blur.
        // Never allocate a full-row dynamic shadow or illuminate unsung words.
        let halo = detail && line?.words.isEmpty == true && quality.glow && !lastStill
            ? 0.32 * state.emphasis * state.emphasis : 0
        far.opacity = Float(max(back, halo))
        near.opacity = Float(middle / (1 - back))
        sharp.opacity = Float(row.opacity * (1 - a) / (1 - back - middle))
        return row
    }

    func display(at time: Double, active: Bool, separation: Int, dt: Double, still: Bool, snap: Bool) {
        guard let line else { return }
        lastTime = time
        lastStill = still
        let clear = still
        if !snap && !clear {
            if !active && settledSeparation == separation { return }
            if active && settledActive, let focus {
                if !fragments.isEmpty {
                    paint(line: line, time: time, still: !detail, emphasis: focus.emphasis,
                          base: TideInk.row(emphasis: focus.emphasis, blur: focus.blur, backing: backing).opacity)
                }
                return
            }
        }
        settledActive = false
        settledSeparation = nil
        if snap { focus = nil }
        var state = focus ?? TideFocus(active: active, separation: separation)
        if clear { state = TideFocus(active: active, separation: 0) }
        else { state.update(active: active, separation: separation, dt: dt) }
        focus = state
        if !active && !clear && state.emphasis == 0 && !state.settling && dt > 0 {
            settledSeparation = separation
        }
        settledActive = active && !clear && !state.settling && state.emphasis == 1
        let row = setInk(state)
        let factor = clear ? 1 : CGFloat(row.scale)
        let rise = clear || !line.words.isEmpty ? 0 : CGFloat(row.lift)
        let transform = CGAffineTransform(translationX: 0, y: -rise).scaledBy(x: factor, y: factor)
        ink.setAffineTransform(transform)
        if let preview {
            preview.transform = transform
            // Until the mask is ready, keep unsung words at the base
            // luminance. A whole-line lyric can already take full focus.
            let light = line.words.isEmpty ? state.emphasis : 0
            preview.alpha = CGFloat(row.opacity + (1 - row.opacity) * light)
        }
        if fragments.isEmpty { sung.opacity = Float(state.emphasis) }
        if accessibilityTraits.contains(.selected) != active {
            if active { accessibilityTraits.insert(.selected) } else { accessibilityTraits.remove(.selected) }
        }
        if !fragments.isEmpty && (active || state.emphasis > 0) {
            paint(line: line, time: time, still: clear || !detail, emphasis: state.emphasis, base: row.opacity)
        } else if !fragments.isEmpty {
            sung.opacity = 0
            nextWordMotion = nil
            lastPaint = nil
            guard raisedWords || !movingWords.isEmpty else { return }
            raisedWords = false
            sung.setAffineTransform(.identity)
            movingWords.removeAll()
            resting.mask = nil
            for piece in moving { piece.lift.isHidden = true }
        }
    }

    /// The resting raster has a hole under each moving word. The advancing
    /// light and unlit ink share a single moving silhouette. Completed words
    /// collapse into a cached mask, keeping layer work local to the front.
    private func paint(line: LyricLine, time: Double, still: Bool, emphasis: Double, base: Double) {
        let policy: TideTextQuality = still ? .light : quality
        if let prior = lastPaint, prior.emphasis == emphasis, prior.base == base, prior.quality == policy {
            // Nothing changes inside an actual gap. A backward seek must
            // always rebuild the completed mask from the media position.
            if prior.time == time || (time > prior.time && time < (nextWordMotion ?? .infinity)) { return }
        }
        lastPaint = (time, emphasis, base, policy)
        nextWordMotion = nil
        let raise = canRaise && policy.lift
        var mobile = 0
        var finished: [Int] = []
        var current: [Int] = []
        var overflow: [CGRect] = []
        var count = 0
        for i in fragments.indices {
            let word = line.words[i]
            if word.start >= time { nextWordMotion = word.start; break }
            let end = geometry[i].end
            if end <= time { finished.append(i); continue }
            let duration = end - word.start
            let fraction = CGFloat((time - word.start) / duration)
            let parts = fragments[i]
            let width = geometry[i].width
            guard width > 0 else { continue }
            // A malformed score can make hundreds of word intervals
            // simultaneous. Keep their source times, sharing a flat mask.
            if count + parts.count > 64 {
                var filled = width * fraction
                for part in parts where filled > 0 {
                    var rect = part.rect
                    rect.size.width = min(rect.width, filled)
                    if part.rtl { rect.origin.x = part.rect.maxX - rect.width }
                    overflow.append(rect)
                    filled -= rect.width
                }
                continue
            }
            current.append(i)
            let split = count + geometry[i].clusters <= policy.clusterLimit
            let ramp = TideInk.Front(fraction: fraction, width: width, duration: duration)
            let motion = TideInk.Articulation(progress: Double(fraction), duration: duration,
                                              backing: backing, raised: raise)
            var pen: CGFloat = 0
            for part in parts {
                let animated = policy.lift && part.mobile
                let clusters = animated && split ? part.clusters : [part.rect]
                for box in clusters {
                    if animated { mobile += 1 }
                    if count == moving.count {
                        let piece = TideSyllableLayer(image: sharp.contents, color: tint)
                        ink.addSublayer(piece.lift)
                        moving.append(piece)
                    }
                    let pose = animated || policy.glow
                        ? motion.pose(center: Double((pen + box.width / 2) / width), moving: animated) : .rest
                    let source = CGRect(x: box.minX / sung.bounds.width, y: box.minY / sung.bounds.height,
                                        width: box.width / sung.bounds.width, height: box.height / sung.bounds.height)
                    moving[count].apply(box.offsetBy(dx: sharp.frame.minX, dy: sharp.frame.minY), source: source,
                                        pose: pose, base: CGFloat(base), light: CGFloat(emphasis),
                                        edge: ramp.edge - pen, radius: ramp.radius, rtl: part.rtl, glow: policy.glow)
                    count += 1
                    pen += box.width
                }
            }
        }
        if TideProbe.enabled && count > 0 {
            let state = TideProbe.Motion(quality: policy.rawValue, pieces: count, mobile: mobile, depth: detail)
            if state != profiledMotion {
                profiledMotion = state
                state.record(screen: profileID)
            }
        }
        for piece in moving.dropFirst(count) where !piece.lift.isHidden { piece.lift.isHidden = true }
        if count > 0 || !overflow.isEmpty { nextWordMotion = time }
        let elevate = raise && !finished.isEmpty
        if elevate {
            let rise = TideInk.Articulation.baseline(backing: backing) * emphasis
            sung.setAffineTransform(CGAffineTransform(translationX: 0, y: -CGFloat(rise)))
            sung.opacity = Float(base + (1 - base) * emphasis)
        } else {
            if raisedWords { sung.setAffineTransform(.identity) }
            sung.opacity = Float(emphasis)
        }
        if movingWords != current || raisedWords != elevate || (elevate && completedWords != finished) {
            movingWords = current
            raisedWords = elevate
            if current.isEmpty && !elevate {
                resting.mask = nil
            } else {
                let path = CGMutablePath()
                path.addRect(sung.bounds)
                for index in current { for piece in fragments[index] { path.addRect(piece.rect) } }
                if elevate {
                    for index in finished { for piece in fragments[index] { path.addRect(piece.rect) } }
                }
                cutouts.path = path
                resting.mask = cutouts
            }
        }
        if completedWords != finished || hadOverflow || !overflow.isEmpty {
            completedWords = finished
            hadOverflow = !overflow.isEmpty
            let path = CGMutablePath()
            for index in finished { for piece in fragments[index] { path.addRect(piece.rect) } }
            for rect in overflow { path.addRect(rect) }
            completed.path = path
        }
    }
}
