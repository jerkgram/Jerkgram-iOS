import MediaPlayer
import UIKit

/// Keep the Studio optical sizes using the system glyphs and their native
/// alignment. Resolve the size once for each symbol, never during playback.
@MainActor
enum TideControls {
    static let more = symbol("ellipsis", 17, 5)
    static let down = symbol("chevron.down", 18, 12)
    static let list = symbol("list.bullet", 21, 16)
    static let pause = symbol("pause.fill", 30, 36)
    static let play = symbol("play.fill", 32, 36)
    static let next = symbol("forward.fill", 32, 22)
    static let previous = symbol("backward.fill", 32, 22)

    private static func symbol(_ name: String, _ width: CGFloat, _ height: CGFloat) -> UIImage? {
        func image(_ size: CGFloat) -> UIImage? {
            UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold))
        }
        guard let sample = image(24), sample.size.width > 0, sample.size.height > 0 else { return image(18) }
        return image(24 * min(width / sample.size.width, height / sample.size.height))
    }

    static func style(_ volume: MPVolumeView, traits: UITraitCollection) {
        let ink = UIColor.label.resolvedColor(with: traits)
        func rail(_ opacity: CGFloat) -> UIImage {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 6, height: 4)).image { _ in
                ink.withAlphaComponent(opacity).setFill()
                UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 6, height: 4), cornerRadius: 2).fill()
            }
            return image.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
        }
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14)).image { _ in
            ink.setFill()
            UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: 14, height: 14)).fill()
        }
        let idle = UIGraphicsImageRenderer(size: thumb.size).image { _ in
            ink.setFill()
            UIBezierPath(ovalIn: CGRect(x: 3, y: 3, width: 8, height: 8)).fill()
        }
        let filled = rail(0.70), rest = rail(0.25)
        for state in [UIControl.State.normal, .highlighted] {
            volume.setVolumeThumbImage(state == .highlighted || traits.accessibilityContrast == .high ? thumb : idle, for: state)
            volume.setMinimumVolumeSliderImage(filled, for: state)
            volume.setMaximumVolumeSliderImage(rest, for: state)
        }
    }
}

/// Keep the entire native control interactive. Its track can be drawn
/// above the public layout rectangle. Measure only this transparent strip
/// after attachment and calculate optical offsets for the SF Symbols.
@MainActor
final class TideVolumeStrip: UIView {
    private let volume = MPVolumeView()
    private let quiet = UIImageView(image: UIImage(systemName: "speaker.fill"))
    private let loud = UIImageView(image: UIImage(systemName: "speaker.wave.3.fill"))
    private var measured = false
    private var pending = false
    private var sourceSize = CGSize.zero
    private var sampledScale: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        volume.tintColor = .label
        volume.showsRouteButton = false
        addSubview(volume)
        for icon in [quiet, loud] {
            icon.tintColor = UIColor.label.withAlphaComponent(0.72)
            icon.contentMode = .scaleAspectFit
            addSubview(icon)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func restyle() {
        TideControls.style(volume, traits: traitCollection)
        invalidateAxis()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        invalidateAxis()
    }

    func invalidateAxis() {
        measured = false
        setNeedsLayout()
    }

    private func track(in host: UIView) -> CGRect? {
        for child in host.subviews where !child.isHidden {
            if let slider = child as? UISlider {
                return slider.convert(slider.trackRect(forBounds: slider.bounds), to: self)
            }
            if let rect = track(in: child) { return rect }
        }
        return nil
    }

    // Only the three fixed-size controls are sampled, never the player or
    // window. No screenshot is kept. Alpha alone suffices in both themes.
    private func coverage(_ view: UIView, scale: CGFloat) -> (rows: [Int], width: Int)? {
        let w = Int((view.bounds.width * scale).rounded()), h = Int((view.bounds.height * scale).rounded())
        guard (1...2600).contains(w), (1...256).contains(h),
              let image = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = image.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        image.translateBy(x: 0, y: CGFloat(h))
        image.scaleBy(x: scale, y: -scale)
        view.layer.render(in: image)
        var rows = [Int](repeating: 0, count: h)
        for y in 0..<h {
            var count = 0
            let start = w * y
            for x in 0..<w where bytes[(start + x) * 4 + 3] >= 22 { count += 1 }
            rows[y] = count
        }
        return (rows, w)
    }

    private func align() {
        let scale = max(1, traitCollection.displayScale)
        let native = track(in: volume)
        let reported = volume.convert(volume.volumeSliderRect(forBounds: volume.bounds), to: self)
        let fallback = TideChrome.volumeAxis(in: bounds, native: native, reported: reported, scale: scale)
        let visible = coverage(volume, scale: scale).flatMap {
            TideTransportGeometry.rail($0.rows, width: $0.width, scale: scale)
        }
        let axis = visible.map { volume.frame.minY + $0 } ?? fallback
        for icon in [quiet, loud] {
            let offset = coverage(icon, scale: scale).map { TideTransportGeometry.ink($0.rows, scale: scale) } ?? 0
            icon.center.y = ((axis - offset) * scale).rounded() / scale
        }
        if TideProbe.enabled { TideProbe.volume(publicAxis: fallback, measuredAxis: axis, found: visible != nil) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width >= 90, bounds.height > 0 else { return }
        let scale = max(1, traitCollection.displayScale)
        if sourceSize != bounds.size || sampledScale != scale {
            sourceSize = bounds.size
            sampledScale = scale
            measured = false
        }
        guard !measured else { return }
        measured = true
        volume.frame = CGRect(x: 25, y: 0, width: bounds.width - 58, height: bounds.height)
        volume.layoutIfNeeded()
        quiet.bounds = CGRect(x: 0, y: 0, width: 14, height: 16)
        loud.bounds = CGRect(x: 0, y: 0, width: 20, height: 18)
        quiet.center = CGPoint(x: 7, y: bounds.midY)
        loud.center = CGPoint(x: bounds.width - 10, y: bounds.midY)
        guard window != nil, !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            guard self.window != nil, self.measured, !self.isHidden else { return }
            self.volume.layoutIfNeeded()
            self.align()
        }
    }
}
