import Foundation

/// One state per PlayerScreen, advanced only by its existing display link.
/// Media seeks, rate changes and word boundaries do not restart the idle clock.
struct TideChrome {
    static let idleDelay = 4.5
    static let hideDuration = 0.34
    static let showDuration = 0.26

    private var idleSince: Double?
    private var latest = 0.0
    private var flight: TideStage.Flight?
    private var speed = 0.0
    private(set) var progress = 0.0
    var settling: Bool { flight != nil }

    mutating func interaction() {
        idleSince = nil
    }

    /// Keep a pressed row under the finger until its UIControl receives the
    /// release. A tap can both seek that row and bring the transport back.
    @discardableResult
    mutating func step(at time: Double, eligible: Bool, holdingRow: Bool = false) -> Bool {
        guard time.isFinite else { return false }
        let previous = progress
        latest = max(time, latest)
        if eligible && !holdingRow {
            if idleSince == nil { idleSince = latest }
        } else {
            idleSince = nil
        }
        let hidden = idleSince.map { latest - $0 >= Self.idleDelay } ?? false
        let end = hidden ? 1.0 : 0.0
        if holdingRow {
            flight = nil
            speed = 0
            return false
        }
        // Use the same velocity-continuous curve as the album/queue turn.
        // Scale time and the incoming velocity in opposite directions.
        let rate = TideStage.Flight.verticalTime / (hidden ? Self.hideDuration : Self.showDuration)
        if flight?.to.compact != end {
            if progress == end {
                flight = nil
                speed = 0
                return false
            }
            flight = TideStage.Flight(start: latest, from: .init(compact: progress, queue: 0),
                                      to: .init(compact: end, queue: 0),
                                      velocity: .init(compact: speed / (hidden ? rate : 4 * rate), queue: 0))
        }
        guard let flight else { return false }
        // The return should react immediately instead of reversing the long,
        // almost transparent tail of the outgoing animation in real time.
        var elapsed = (latest - flight.start) * rate
        var derivative = rate
        if !hidden && elapsed < flight.duration {
            let r = 1 - elapsed / flight.duration
            elapsed = flight.duration * (1 - r * r * r * r)
            derivative *= 4 * r * r * r
        }
        let pose = flight.sample(at: flight.start + elapsed)
        progress = min(1, max(0, pose.position.compact))
        speed = pose.velocity.compact * derivative
        if pose.finished { self.flight = nil }
        return previous != progress
    }

    struct Layout {
        let pages: CGRect
        let viewport: CGRect
        let dock: CGRect
        let offset: CGFloat
        let opacity: CGFloat
        var transportLag: CGFloat { -0.11 * offset }
        var volumeLag: CGFloat { -0.21 * offset }
        var modesLag: CGFloat { -0.61 * offset }
        var occlusion: CGFloat { max(0, pages.height - viewport.height) }
    }

    func layout(_ stage: TideStage) -> Layout {
        let top = stage.scrubY - 22
        let dock = CGRect(x: stage.data.minX, y: top, width: stage.data.width,
                          height: stage.data.maxY - top)
        let extra = max(0, stage.data.maxY - stage.page.maxY)
        // The reference leaves the active lyric in place. The progress rail
        // travels first, with the volume and mode rows falling behind it.
        // Opacity reaches 1% before the last part of the slide.
        let travel = CGFloat(1 - pow(1 - progress, 3.35 - 1.5 * progress))
        let opacity = CGFloat(pow(1 - progress, 8.5 - 2.8 * sqrt(progress)))
        var pages = stage.page
        pages.size.height += extra
        var viewport = stage.page
        viewport.size.height += extra * travel
        return Layout(pages: pages, viewport: viewport, dock: dock,
                      offset: dock.height * travel, opacity: opacity)
    }

    /// Track rectangles are supplied in the strip's coordinate space.
    static func volumeAxis(in bounds: CGRect, native: CGRect?, reported: CGRect, scale: CGFloat) -> CGFloat {
        func valid(_ track: CGRect) -> Bool {
            !track.isEmpty && !track.isInfinite && track.width <= bounds.width && track.height <= bounds.height &&
                bounds.contains(CGPoint(x: track.midX, y: track.midY))
        }
        let axis: CGFloat
        if let native, valid(native) { axis = native.midY }
        else if valid(reported) { axis = reported.midY }
        else { axis = bounds.midY }
        guard scale.isFinite, scale >= 1 else { return axis }
        return (axis * scale).rounded() / scale
    }
}
