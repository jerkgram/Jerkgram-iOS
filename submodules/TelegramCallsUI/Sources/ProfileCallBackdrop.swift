import UIKit
import TelegramCore
import AccountContext
import TelegramPresentationData
import Display

typealias CallBackgroundStyle = JerkgramGlassPreference.Style

extension JerkgramGlassPreference.Style {
    func colors(peer: EnginePeer, context: AccountContext, dark: Bool) -> (UIColor, UIColor)? {
        guard !self.avatar else { return nil }
        if let status = peer.emojiStatus, case let .starGift(_, _, _, _, _, inner, outer, _, _) = status.content {
            return (UIColor(rgb: UInt32(bitPattern: inner)), UIColor(rgb: UInt32(bitPattern: outer)))
        }
        if let color = peer.effectiveProfileColor {
            let colors = context.peerNameColors.getProfile(color, dark: dark)
            return (colors.main, colors.secondary ?? colors.main)
        }
        return nil
    }
}

final class ProfileCallBackdrop: UIView {
    private let image = UIImageView()
    private let gradient = CAGradientLayer()
    private let material = UIVisualEffectView(effect: nil)
    private let tintView = UIView()
    private weak var reducedSource: UIImage?
    private var dark: Bool?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isUserInteractionEnabled = false
        self.clipsToBounds = true
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.image.contentMode = .scaleAspectFill
        self.layer.addSublayer(self.gradient)
        self.addSubview(self.image)
        self.addSubview(self.material)
        self.addSubview(self.tintView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.image.frame = self.bounds
        self.gradient.frame = self.bounds
        self.material.frame = self.bounds
        self.tintView.frame = self.bounds
    }

    func update(avatar: UIImage?, colors: (UIColor, UIColor)?, dark: Bool, style: CallBackgroundStyle) {
        let reduced = style.reduced || ProcessInfo.processInfo.isLowPowerModeEnabled
        self.gradient.isHidden = colors == nil
        self.backgroundColor = colors?.0 ?? .black
        let source = colors == nil ? avatar : nil
        if reduced {
            if self.dark != nil {
                self.material.effect = nil
                self.dark = nil
            }
            self.material.isHidden = true
            // Never expose the sharp avatar while switching modes. Reuse the
            // existing 64px native call blur until the image itself changes.
            if let source {
                if self.reducedSource !== source {
                    self.image.image = blurredAvatarImage(source)
                    self.reducedSource = source
                }
            } else {
                self.image.image = nil
                self.reducedSource = nil
            }
        } else {
            self.reducedSource = nil
            self.image.image = source
            if self.dark != dark {
                self.dark = dark
                self.material.effect = UIBlurEffect(style: dark ? .systemUltraThinMaterialDark : .systemUltraThinMaterialLight)
            }
            self.material.isHidden = false
        }
        let tint: UIColor
        if let colors {
            self.gradient.startPoint = CGPoint(x: 0.15, y: 0.0)
            self.gradient.endPoint = CGPoint(x: 0.85, y: 1.0)
            self.gradient.colors = [colors.0.cgColor, colors.1.cgColor]
            tint = style.tint ? colors.0.withAlphaComponent(reduced ? 0.03 : 0.05) : UIColor.black.withAlphaComponent(reduced ? 0.02 : 0.03)
        } else {
            tint = UIColor.black.withAlphaComponent(style.tint ? (reduced ? 0.03 : 0.06) : (reduced ? 0.02 : 0.04))
        }
        self.tintView.backgroundColor = tint
    }
}
