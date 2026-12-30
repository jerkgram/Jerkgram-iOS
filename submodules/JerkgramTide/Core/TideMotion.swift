import Foundation

/// Exact critically damped solution. Units are points and seconds, including
/// the velocity inherited when the next cue arrives before the last settles.
struct TideSpring {
    private(set) var value: Double
    private(set) var velocity = 0.0

    // A decaying offset of the goal gives the camera a finite rise in
    // acceleration. Integrating the forcing term exactly avoids fps drift.
    private var pickup = 0.0
    init(_ value: Double) { self.value = value }

    mutating func leadIn(to target: Double, amount: Double) {
        pickup = (value - target) * amount
    }

    mutating func translate(by delta: Double, velocityDelta: Double) {
        value += delta
        velocity += velocityDelta
    }

    mutating func advance(to target: Double, frequency: Double, dt: Double) {
        guard target.isFinite, frequency.isFinite, dt.isFinite, dt > 0 else { return }
        let displacement = value - target
        let slope = velocity + frequency * displacement
        let decay = exp(-frequency * dt)
        let impulse = frequency * frequency * pickup * dt
        let travel = displacement + (slope + 0.5 * impulse) * dt
        value = target + travel * decay
        velocity = (slope + impulse - frequency * travel) * decay
        pickup *= decay
        if abs(value - target) < 0.01 && abs(velocity) < 0.12 { self = TideSpring(target) }
    }
}

/// One scroll coordinate per row. Different response times make the rows
/// follow the lead without queued animations or a jump of the scroll view.
struct TideTravel {
    private(set) var camera: TideSpring
    private(set) var target: Double
    private var positions: [Int: TideSpring] = [:]
    private var lead = 0
    private var frequency = 14.0
    private var direction = 1

    init(_ offset: Double = 0) {
        camera = TideSpring(offset)
        target = offset
    }

    var moving: Bool { camera.value != target || positions.values.contains { $0.value != target } }
    func offset(_ index: Int) -> Double { positions[index]?.value ?? camera.value }

    mutating func follow(_ destination: Double, row: Int, interval: Double, viewport: Double, animated: Bool) -> Bool {
        guard destination.isFinite else { return false }
        let distance = destination - camera.value
        let distant = abs(distance) > max(160, viewport * 0.82)
        if !animated || distant {
            self = TideTravel(destination)
            return animated && distant
        }
        lead = row
        direction = distance < 0 ? -1 : 1
        target = destination
        let quick = max(0, min(1, (0.85 - interval) / 0.7))
        let attack = (1 - quick) * max(0, 1 - abs(camera.velocity) / 360)
        camera.leadIn(to: destination, amount: attack)
        for i in positions.keys { positions[i]?.leadIn(to: destination, amount: attack) }
        frequency = 15.6 + 8.6 * quick
        return false
    }

    /// Hand off the camera to the finger. Preserve each visible row's
    /// displacement from it, then let that displacement come to rest.
    mutating func drag(to offset: Double, dt: Double) {
        let old = camera
        guard moving else { self = TideTravel(offset); return }
        camera = TideSpring(offset)
        target = offset
        for (index, axis) in positions {
            var relative = axis
            relative.leadIn(to: offset, amount: 0)
            relative.translate(by: offset - old.value, velocityDelta: -old.velocity)
            relative.advance(to: offset, frequency: 23, dt: dt)
            positions[index] = relative
        }
    }

    mutating func stopMotion(manualOffset: Double?) {
        let destination = manualOffset ?? target
        if moving || camera.value != destination { self = TideTravel(destination) }
    }

    mutating func step(dt: Double, rows: Range<Int>) {
        guard moving else { return }
        if !positions.keys.allSatisfy({ rows.contains($0) }) {
            positions = positions.filter { rows.contains($0.key) }
        }
        for i in rows {
            var axis = positions[i] ?? camera
            let order = min(5, max(-2, (i - lead) * direction))
            let response = frequency / (1 + Double(order) * 0.092)
            axis.advance(to: target, frequency: response, dt: dt)
            positions[i] = axis
        }
        camera.advance(to: target, frequency: frequency, dt: dt)
    }
}

extension Score {
    /// Keep a duet in one place when its voices release a fraction apart.
    /// The longer voice must have really overlapped the lead. A pickup or
    /// short solo line still gets its own target. Never change lyric timing.
    func readingAnchor(at time: Double, active: [Int]) -> Int {
        guard let first = active.min() else { return nearbyRow(at: time) }
        guard !parts.isEmpty, let end = lines[first].end, end - time <= 0.24 else { return first }
        for i in max(0, first - 3)..<first {
            guard !parts[i].isBacking, !lines[i].text.isEmpty,
                  let stop = lines[i].end, stop <= time, end - stop <= 0.24,
                  stop - lines[first].start >= 0.25 else { continue }
            return i
        }
        return first
    }

    /// During an unmarked gap or an outro keep the preceding phrase on
    /// screen. A seek must not depend on which row was visible beforehand.
    func nearbyRow(at time: Double) -> Int {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        while low > 0 {
            low -= 1
            if !lines[low].text.isEmpty { return low }
        }
        return lines.firstIndex { !$0.text.isEmpty } ?? 0
    }
}

struct TidePause: Equatable {
    let before: Int
    let start: Double
    let end: Double

    func progress(_ time: Double) -> Double { min(1, max(0, (time - start) / (end - start))) }

    static func at(_ time: Double, in pauses: [TidePause]) -> TidePause? {
        var lo = 0, hi = pauses.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if pauses[mid].end <= time { lo = mid + 1 } else { hi = mid }
        }
        guard lo < pauses.count, pauses[lo].start <= time else { return nil }
        return pauses[lo]
    }

    /// Only known silence counts. In particular a long unsplit LRC line
    /// stays lit until the next timestamp, however long its text is.
    static func pauses(in score: Score) -> [TidePause] {
        var result: [TidePause] = []
        var until = 0.0
        for (i, line) in score.lines.enumerated() where !line.text.isEmpty {
            if line.start - until >= 2.6 {
                result.append(TidePause(before: i, start: until, end: line.start))
            }
            until = max(until, line.end ?? line.start)
        }
        return result
    }
}

struct TideFocus {
    private var attention: TideSpring
    private var distance: TideSpring

    init(active: Bool, separation: Int) {
        attention = TideSpring(active ? 1 : 0)
        distance = TideSpring(Double(separation))
    }

    mutating func update(active: Bool, separation: Int, dt: Double) {
        // Release the former voice ahead of the much slower camera. Other
        // live voices retain full emphasis, even when the anchor changes.
        let retiring = !active && separation > 0 && emphasis > 0
        attention.advance(to: active ? 1 : 0, frequency: active ? 27 : (retiring ? 56 : 18), dt: dt)
        distance.advance(to: Double(separation), frequency: retiring ? 44 : 18, dt: dt)
    }

    var emphasis: Double { min(1, max(0, attention.value)) }
    var scale: Double { 0.942 + 0.058 * emphasis }
    // Curved falloff puts even the nearest inactive line on the soft
    // plane. Manual browsing drives distance to zero and restores sharp ink.
    var blur: Double { (1 - exp(-0.88 * max(0, distance.value))) * (1 - emphasis) }
    var opacity: Double { 0.68 - 0.26 * blur }
    var settling: Bool { attention.velocity != 0 || distance.velocity != 0 }
}

/// Limit both axes as well as total area at large accessibility sizes.
enum TideRowRaster {
    static func scale(for size: CGSize, display: CGFloat) -> CGFloat {
        min(max(1, display), 8192 / max(1, size.height, size.width),
            sqrt(3_200_000 / max(1, size.width * size.height)))
    }
}

struct TideBudget: Equatable {
    private enum FieldRestriction { case opaque, reduceMotion, voiceOver, thermal }
    private let restriction: FieldRestriction?
    private let reducedForHeat: Bool
    let useBlurredCover: Bool
    let fps: Int
    let fieldFPS: Int
    let reactiveField: Bool
    let renderScale: Double
    let soften: Bool
    let textQuality: TideTextQuality

    init(display: Int, lyrics: Bool, power: Bool, warm: Bool, hot: Bool, reduce: Bool, opaque: Bool,
         critical: Bool = false, voiceOver: Bool = false) {
        let hz = min(120, max(30, display))
        fps = critical ? 24 : (hot || power || reduce || voiceOver ? 30 : (lyrics && !warm ? hz : min(hz, 60)))
        // A hot device uses the existing blurred sheet. Releasing the dynamic
        // surface also cancels preparation and retries until the device cools.
        useBlurredCover = hot || critical || opaque
        reducedForHeat = warm && !power
        if opaque { restriction = .opaque }
        else if reduce { restriction = .reduceMotion }
        else if voiceOver { restriction = .voiceOver }
        else if critical || hot { restriction = .thermal }
        else { restriction = nil }
        let still = restriction != nil
        // Only the soft Metal field uses the smaller surface. Artwork, lyrics
        // and controls are composited separately at their own resolution.
        let economical = power || warm
        fieldFPS = still ? 0 : (economical ? 15 : min(hz, 60))
        reactiveField = !still && !economical
        renderScale = economical || lyrics ? 0.79 : 1.1
        soften = !reduce && !voiceOver && !opaque && !critical
        textQuality = TideTextQuality.choose(warm: warm, hot: hot, critical: critical, power: power,
                                             still: reduce || voiceOver || opaque)
    }

    func fieldNote(_ labels: TideLanguage, playing: Bool, buffering: Bool, seeking: Bool,
                   failed: Bool, visible: Bool) -> String? {
        switch restriction {
        case .opaque: return labels("Включено «Понижение прозрачности»", "Hidden by Reduce Transparency")
        case .reduceMotion: return labels("Включено «Уменьшение движения»", "Paused by Reduce Motion")
        case .voiceOver: return labels("Анимация отключена при VoiceOver", "Paused while VoiceOver is on")
        case .thermal: return labels("Размытие обложки до охлаждения устройства", "Blurred cover until the device cools down")
        case nil: break
        }
        if failed { return labels("Анимация временно недоступна", "Animation temporarily unavailable") }
        if seeking { return labels("Пауза при перемотке", "Paused while seeking") }
        if buffering { return labels("Ожидание загрузки трека", "Waiting for the track to load") }
        if !playing { return labels("Трек на паузе", "Playback is paused") }
        if !visible { return labels("Подготовка анимации…", "Preparing animation…") }
        if reducedForHeat { return labels("Снижаем нагрев · до 15 кадров/с", "Reducing heat · up to 15 fps") }
        if fieldFPS == 15 { return labels("Энергосбережение · до 15 кадров/с", "Low Power Mode · up to 15 fps") }
        return nil
    }

    func displayRate(field: Int, animating: Bool) -> Int {
        if animating { return fps }
        // The media clock drives the scrubber at rest. No 30/60 Hz redraw
        // just to change two time labels once a second on a still surface.
        return min(fps, max(15, field))
    }
}

func tideDuration(_ seconds: Double?, live: Double? = nil) -> String? {
    guard let value = [live, seconds].compactMap({ $0 }).first(where: { $0.isFinite && $0 >= 1 && $0 <= 864000 }) else { return nil }
    return minuteText(value)
}

func minuteText(_ seconds: Double) -> String {
    let t = Int(min(864000, max(0, seconds.isFinite ? seconds : 0)))
    if t >= 3600 { return String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) }
    return String(format: "%d:%02d", t / 60, t % 60)
}

/// Hysteresis in GPU time, independent of the display link and text rate.
/// A single cold frame must not lower the quality of the whole song.
struct TideResolution {
    private(set) var tier = 0
    private var slow = 0
    private var spare = 0
    // Reduce pixels first. Only sustained pressure at the smaller size
    // should cut the frame rate. Bound the area even on a large display.
    var fieldLimit: Int { tier == 2 ? 30 : 60 }

    func density(for size: CGSize, scale: Double) -> Double {
        let w = Double(size.width), h = Double(size.height)
        guard w.isFinite && h.isFinite && w > 0 && h > 0 else { return 0 }
        let base = min(scale, 2048 / max(w, h), sqrt(390_000 / (w * h)))
        return tier == 0 ? base : base * 0.75
    }

    mutating func record(seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        slow = seconds > 0.007 ? slow + 1 : max(0, slow - 1)
        // A periodic outlier (including the first drawable after a resize)
        // must not pin the field to a lower tier forever. Preserve the long
        // recovery window, penalising sustained pressure more than jitter.
        if tier > 0 {
            if seconds < 0.0028 { spare += 1 }
            else { spare = max(0, spare - (seconds > 0.007 ? 24 : 4)) }
        }
        if slow >= 9 || spare >= 150 {
            tier = min(2, max(0, tier + (slow >= 9 ? 1 : -1)))
            slow = 0
            spare = 0
        }
    }
}

/// The analyzer resets on a seek. Limit only the steepest drop in the
/// displayed light. No delay on attack, and no new beat is synthesized.
struct TideLightRelease {
    private var last = LabMotion()

    mutating func sample(_ next: LabMotion, dt: Double, live: Bool = true) -> LabMotion {
        // Freeze both the deformation and its illumination while scrubbing.
        // On resume the analysis can reset without an abrupt drop to black.
        guard live else { return last }
        let decay = min(1, max(0, dt) * 4.5)
        last.bass = max(next.bass, last.bass - decay)
        last.level = max(next.level, last.level - decay)
        last.beat = max(next.beat, last.beat - decay)
        return last
    }
}

/// Bridge the asynchronous transport acknowledgement without jumping back
/// to the previous verse during route latency or a second tap.
struct TideSeek {
    let position: Double
    let id: Int
    let began: Double

    private(set) var buffering = false
    private var resumed: Double?

    private let timeout: Double

    init(position: Double, id: Int, began: Double, routeLatency: Double = 0) {
        timeout = routeLatency.isFinite ? min(3, max(0.6, routeLatency + 0.25)) : 0.6
        self.position = position
        self.id = id
        self.began = began
    }

    /// Telegram publishes the requested timestamp while it is still buffering.
    /// A replacement seek during that state may even reuse the same seekId.
    mutating func waiting(at time: Double, id current: Int?, audible: Double, rate: Double,
                          bufferingAt timestamp: Double? = nil) -> Bool {
        guard let current else { return false }
        if let timestamp, abs(timestamp - position) < 0.001 {
            buffering = true
            return true
        }
        if buffering {
            buffering = false
            resumed = time
        }
        let age = max(0, time - (resumed ?? began))
        let acknowledged = current != id || resumed != nil
        guard age < (acknowledged ? timeout : 0.6) else { return false }
        if current == id && resumed == nil { return true }
        return audible + 0.000001 < position || audible > position + age * max(1, rate) + 0.12
    }

    static func lyricTime(position: Double, shift: Double, start: Double?) -> Double {
        let time = position + shift
        if let start, abs(start - time) < 0.000001 { return start }
        return time
    }
}

/// Fractional deadlines preserve 24 fps on 30, 60 and 120 Hz clocks.
/// A pending pose (including a final paused pose) waits for its deadline.
struct TideCadence {
    private var next: Double?
    private var lastFPS = 0

    mutating func due(_ time: Double, fps: Int) -> Bool {
        guard time.isFinite, fps > 0 else { return false }
        let period = 1 / Double(fps)
        if let next, fps == lastFPS, next > time - period {
            guard time + 0.001 >= next else { return false }
            self.next = next + period
        } else {
            next = time + period
        }
        lastFPS = fps
        return true
    }
}

struct TidePhaseClock {
    private var last: Double?

    mutating func advance(at time: Double, running: Bool) -> Double {
        guard running else { last = nil; return 0 }
        let dt = max(0, min(time - (last ?? time), 0.1))
        last = time
        return dt
    }
}
