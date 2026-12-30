import Foundation

/// A stage has two independent coordinates. The album docks vertically and
/// a horizontal turn selects the next page. Both can reverse under the hand.
struct TideStage {
    struct Frame {
        let cover: CGRect
        let title: CGPoint
        let artist: CGPoint
        let small: Double
        let revealY: CGFloat
        let pageY: CGFloat
        let lyricsX: CGFloat
        let queueX: CGFloat
        let lyrics: Double
        let queue: Double
    }

    struct Position: Equatable {
        var compact: Double
        var queue: Double

        static let zero = Position(compact: 0, queue: 0)

        // A second tap can interrupt a page turn with a dismissal. Keep
        // the fractional position during the flight, never after landing.
        var settled: Position {
            compact == 0 ? Position(compact: 0, queue: queue.rounded()) : self
        }
    }

    struct Flight {
        let start: Double
        let from: Position
        let to: Position
        let velocity: Position

        static let verticalTime = 0.46

        var duration: Double {
            let v = abs(to.compact - from.compact)
            let h = abs(to.queue - from.queue)
            return max(Self.verticalTime * sqrt(v), 0.37 * sqrt(h), 0.16)
        }

        /// A Hermite segment with a stationary landing. Keep the incoming
        /// velocity even on reversal, bounding its Bézier handle to the stage.
        func sample(at time: Double) -> (position: Position, velocity: Position, finished: Bool) {
            let seconds = duration
            let t = min(1, max(0, (time - start) / seconds))
            if t >= 1 { return (to, .zero, true) }
            let blend = t * t * (3 - 2 * t)
            let slope = 6 * t * (1 - t)
            let impulse = t * (1 - t) * (1 - t)
            let decay = (1 - t) * (1 - 3 * t)
            func axis(_ a: Double, _ b: Double, _ speed: Double) -> (Double, Double) {
                let room = speed > 0 ? 1 - a : a
                let v = room > 0 ? speed * seconds : 0
                // Close to an edge the usual cubic control point can
                // overshoot. Shorten only the impulse's tail so reversal
                // retains its exact initial derivative, including late pans.
                let k = abs(v) > 3 * room && room > 0 ? abs(v) / room : 0
                let weight = 1 / (1 + k * t)
                let delta = v * impulse * weight
                let derivative = (v * decay - k * delta) * weight
                return (a + (b - a) * blend + delta, ((b - a) * slope + derivative) / seconds)
            }
            let vertical = axis(from.compact, to.compact, velocity.compact)
            let horizontal = axis(from.queue, to.queue, velocity.queue)
            return (Position(compact: vertical.0, queue: horizontal.0),
                    Position(compact: vertical.1, queue: horizontal.1), false)
        }
    }

    static func dismiss(distance: CGFloat, speed: CGFloat, height: CGFloat) -> Bool {
        guard height > 0 else { return false }
        let projected = distance + min(height * 0.32, max(-height * 0.32, speed * 0.15))
        return projected > height * 0.21
    }

    static func releaseSpeed(_ speed: CGFloat, remaining: CGFloat) -> CGFloat {
        guard abs(remaining) > 1 else { return 0 }
        return max(-4, min(12, speed / remaining))
    }

    static func progress(_ elapsed: Double, pages: Bool) -> Double {
        let end = Position(compact: pages ? 0 : 1, queue: pages ? 1 : 0)
        let step = Flight(start: 0, from: .zero, to: end, velocity: .zero).sample(at: elapsed)
        return pages ? step.position.queue : step.position.compact
    }

    let wide: Bool
    let showsVolume: Bool
    let page: CGRect
    let header: CGRect
    let data: CGRect
    let modeY: CGFloat
    let volumeY: CGFloat
    let transportY: CGFloat
    let scrubY: CGFloat
    let titleHeight: CGFloat
    let artistHeight: CGFloat
    private let album: CGRect
    private let dock: CGRect
    private let headline: CGFloat

    init(safe: CGRect, playing: Bool) {
        let tight = safe.height < 680
        // A short resizable window can be narrower than a landscape phone.
        // Keep at least one full queue row plus its header in stacked mode.
        wide = (safe.width > safe.height && safe.width >= 384) || (safe.width >= 320 && safe.height < 417)
        let narrowColumns = wide && safe.width < 520
        let padding: CGFloat = narrowColumns ? (safe.width < 430 ? 10 : 16) : (safe.width < 355 ? 15 : 25)
        let width = min(620, max(1, safe.width - padding * 2))
        let left = safe.midX - width / 2
        let top = safe.minY
        let bottom = safe.maxY
        header = CGRect(x: left, y: top, width: width, height: 50)
        let gap: CGFloat = narrowColumns ? 12 : 20
        let column = max(4 * 44, (safe.width - 2 * padding - gap) / 2)
        data = CGRect(x: wide ? safe.maxX - padding - column : left, y: top,
                      width: wide ? column : width, height: safe.height)
        let low = wide && safe.height < 278
        titleHeight = low ? 30 : 32
        artistHeight = low ? 22 : 24
        modeY = bottom - (low ? 24 : 28)
        volumeY = bottom - 74
        showsVolume = safe.height >= (wide ? 380 : 465)
        transportY = bottom - (showsVolume ? (tight ? 130 : 135) : (low ? 78 : 84))
        scrubY = transportY - (low ? 57 : (tight ? 62 : 76))
        headline = wide ? top + max(low ? 64 : 68, (scrubY - top) * 0.48) : scrubY - (tight ? 63 : 72)
        let pageY = top + (wide ? 55 : 123)
        let slotTop = top + (tight || wide ? 55 : 78)
        let slotBottom = wide ? bottom - 10 : headline - (tight ? 33 : 56)
        page = CGRect(x: wide ? safe.minX + padding : left, y: pageY,
                      width: wide ? data.minX - gap - safe.minX - padding : width, height: max(1, (wide ? bottom : scrubY - 22) - pageY))
        let space = max(1, slotBottom - slotTop)
        let side = min(page.width, space) * (playing ? 1 : 0.915)
        album = CGRect(x: page.midX - side / 2, y: slotTop + (space - side) / 2, width: side, height: side)
        let thumbnail: CGFloat = tight ? 52 : (safe.width < 410 ? 60 : 64)
        dock = CGRect(x: left + (tight ? 0 : 7), y: top + 52, width: thumbnail, height: thumbnail)
    }

    func modeCenter(_ index: Int) -> CGFloat {
        let width = min(data.width, 376)
        let inset = min(36, max(22, width * 0.10))
        return data.midX + (CGFloat(index) - 1.5) * (width - 2 * inset) / 3
    }

    func transportFrame(_ index: Int) -> CGRect {
        let narrow = data.width < 225
        let spacing = narrow ? data.width / 3 : min(128, data.width * 0.29)
        let width: CGFloat = narrow ? min(64, floor(spacing)) : (index == 1 ? 70 : 60)
        let height: CGFloat = wide && data.height < 278 ? (index == 1 ? 54 : 48) : (index == 1 ? 64 : 56)
        return CGRect(x: data.midX + CGFloat(index - 1) * spacing - width / 2, y: transportY - height / 2, width: width, height: height)
    }

    struct QueueHeader {
        let title: CGRect
        let source: CGRect
        let refresh: CGRect
        let rows: CGRect

        init(size: CGSize, credit: Bool) {
            let stacked = credit && size.width < 176
            let width: CGFloat = credit ? (size.width < 236 && !stacked ? 58 : 78) : 0
            let edge = max(0, size.width - 44)
            title = CGRect(x: 0, y: 0, width: max(0, edge - (stacked ? 0 : width)), height: 46)
            source = CGRect(x: stacked ? 0 : title.maxX, y: stacked ? 46 : 1, width: width, height: 44)
            refresh = CGRect(x: edge, y: 1, width: 44, height: 44)
            let top: CGFloat = stacked ? 92 : 48
            rows = CGRect(x: 0, y: top, width: size.width, height: max(0, size.height - top))
        }
    }

    struct QueueRow {
        let artwork: CGRect
        let title: CGRect
        let artist: CGRect
        let duration: CGRect

        init(box: CGRect, durationWidth: CGFloat) {
            let width = max(0, ceil(durationWidth))
            if box.width < 236 {
                let underArt = box.width < 166
                artwork = CGRect(x: 4, y: box.midY - (underArt ? 28 : 18), width: 36, height: 36)
                let time = min(underArt ? 44 : 56, width)
                duration = CGRect(x: underArt ? (44 - time) / 2 : box.maxX - time - 4,
                                  y: box.midY + (underArt ? 9 : 1), width: time, height: 20)
                title = CGRect(x: 48, y: box.midY - 21, width: max(0, box.width - 52), height: 22)
                artist = CGRect(x: 48, y: box.midY + 1, width: underArt ? title.width : max(0, duration.minX - 52), height: 20)
            } else {
                artwork = CGRect(x: 8, y: box.midY - 24, width: 48, height: 48)
                let time = min(78, width)
                duration = CGRect(x: box.maxX - time - 11, y: box.midY - 11, width: time, height: 22)
                title = CGRect(x: 69, y: box.midY - 21, width: max(0, duration.minX - 79), height: 22)
                artist = CGRect(x: 69, y: box.midY + 1, width: title.width, height: 20)
            }
        }
    }

    func frame(compact: Double, queue: Double) -> Frame {
        let p = min(1, max(0, compact))
        let q = min(1, max(0, queue))
        func ease(_ low: Double, _ high: Double, _ value: Double) -> Double {
            let t = min(1, max(0, (value - low) / (high - low)))
            return t * t * (3 - 2 * t)
        }
        let partition = page.width + 18
        let small = wide ? 0 : ease(0.12, 0.76, p)
        let cover: CGRect
        let title: CGPoint
        let artist: CGPoint
        let offset: CGFloat
        let edge: CGFloat
        if wide {
            cover = album.offsetBy(dx: -(album.maxX - page.minX + 65) * p, dy: 0)
            title = CGPoint(x: data.minX, y: headline)
            artist = CGPoint(x: data.minX, y: headline + (titleHeight + artistHeight) / 2)
            offset = 0
            edge = page.minY - 32
        } else {
            // Shrink early so that the metadata can trace the lower edge
            // before rounding the corner into the space beside the album.
            let weight = CGFloat(pow(1 - p, 1.85))
            let side = dock.width + weight * (album.width - dock.width)
            cover = CGRect(x: dock.minX + weight * (album.minX - dock.minX),
                           y: dock.minY + weight * (album.minY - dock.minY),
                           width: side, height: side)
            let x = data.minX + (dock.maxX + 12 - data.minX) * small
            let reach = headline - (dock.midY - 10)
            // A short phone has less time to round the bottom corner.
            // Delay the ascent just enough to clear the moving square.
            let delay = min(max(0, reach * 2), max(0, 407 - reach))
            // The heading travels with the lower edge through the middle
            // of the fold. Release it before rounding the small sleeve.
            let arc = sin(Double.pi * min(1, p / 0.76))
            let tuck = 30 * ease(240, 407, reach) * arc * arc
            let y = headline - reach * p + delay * p * p * (1 - p) - tuck
            // A soft constraint also catches the initial lift before the
            // heading rounds the corner. Match velocity at first contact.
            let excess = max(0, y - cover.maxY - max(56, headline - album.maxY))
            title = CGPoint(x: x, y: y - excess * excess / (excess + 1.5))
            artist = CGPoint(x: x, y: title.y + 28 - 8 * small)
            offset = artist.y - (dock.midY + 10)
            edge = page.minY + offset - 32
        }
        let slide = wide ? partition * (1 - p) : 0
        return Frame(cover: cover, title: title, artist: artist, small: small,
                     revealY: edge, pageY: offset,
                     lyricsX: slide - partition * q, queueX: slide + partition * (1 - q),
                     lyrics: p * (1 - q),
                     queue: p * q)
    }
}
