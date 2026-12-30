// Snow branch adapted from Swiftgram SGNY, 04e310c425b89525d6b21afd64ce3045c21fb98e.
// The wallpaper owns this node. The emitter has no dependency on chat history or focus.
import Foundation
import UIKit
import AsyncDisplayKit
import AppBundle
import SwiftSignalKit

final class WallpaperNYNode: ASDisplayNode {
    private var emitterLayer: CAEmitterLayer?
    private var currentRate: Float = 0

    static func rate(multiplier: Float, lowPower: Bool, reduceMotion: Bool) -> Float {
        return 10 * multiplier / (lowPower || reduceMotion ? 3 : 1)
    }

    func updateLayout(size: CGSize, multiplier: Float) {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let motion = UIAccessibility.isReduceMotionEnabled
        let rate = Self.rate(multiplier: multiplier, lowPower: lowPower, reduceMotion: motion)
        let bounds = CGRect(origin: .zero, size: size)
        if let layer = self.emitterLayer, self.currentRate == rate, self.frame == bounds,
           layer.superlayer === self.layer {
            return
        }
        self.frame = bounds
        if self.emitterLayer == nil || self.currentRate != rate {
            self.stop()
            guard let image = UIImage(bundleImageName: "SGSnowflake")?.cgImage else {
                return
            }
            let particlesLayer = CAEmitterLayer()
            self.emitterLayer = particlesLayer
            self.currentRate = rate
            self.layer.addSublayer(particlesLayer)
            self.layer.masksToBounds = true
            particlesLayer.backgroundColor = UIColor.clear.cgColor
            particlesLayer.emitterShape = .circle
            particlesLayer.emitterMode = .surface
            particlesLayer.renderMode = .oldestLast

            let cell1 = CAEmitterCell()
            cell1.contents = image
            cell1.name = "snow"
            cell1.scale = 0.04
            cell1.scaleRange = 0.15
            cell1.birthRate = rate
            cell1.lifetime = 55.0
            cell1.velocity = 1.0
            cell1.velocityRange = -1.5
            cell1.xAcceleration = 0.33
            cell1.yAcceleration = 1.0
            cell1.emissionRange = .pi
            cell1.spin = -28.6 * (.pi / 180.0)
            cell1.spinRange = 57.2 * (.pi / 180.0)
            cell1.color = UIColor.white.withAlphaComponent(0.58).cgColor
            particlesLayer.emitterCells = [cell1]
        }
        guard let emitterLayer = self.emitterLayer else { return }
        if emitterLayer.superlayer !== self.layer {
            self.layer.addSublayer(emitterLayer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitterLayer.emitterPosition = CGPoint(x: 0.0, y: -size.height / 8.0)
        emitterLayer.emitterSize = CGSize(width: size.width * 1.5, height: size.height)
        emitterLayer.frame = bounds
        CATransaction.commit()
    }

    func stop() {
        self.emitterLayer?.removeFromSuperlayer()
        self.emitterLayer?.emitterCells = nil
        self.emitterLayer = nil
        self.currentRate = 0
    }
}

/// The controller supplies only a preference signal. All UI is local to the wallpaper.
final class WallpaperSnowBinding {
    private let settings: Signal<Float, NoError>
    private var subscription: Disposable?
    private var observers: [NSObjectProtocol] = []
    private weak var host: ASDisplayNode?
    private var node: WallpaperNYNode?
    private var size = CGSize.zero
    private var multiplier: Float = 0
    private var detached = false

    init(settings: Signal<Float, NoError>) {
        self.settings = settings
    }

    deinit {
        self.subscription?.dispose()
        self.removeObservers()
    }

    func enter(_ host: ASDisplayNode) {
        self.detached = false
        self.layout(host, size: self.size)
    }

    func layout(_ host: ASDisplayNode, size: CGSize) {
        self.size = size
        guard !self.detached else { return }
        self.host = host
        if self.subscription == nil {
            self.subscription = (self.settings |> deliverOnMainQueue).start(next: { [weak self] value in
                guard let self, !self.detached else { return }
                self.multiplier = value
                self.update()
            })
        }
        self.update()
    }

    func exit() {
        self.detached = true
        self.subscription?.dispose()
        self.subscription = nil
        self.multiplier = 0
        self.update()
        self.host = nil
    }

    private func removeObservers() {
        for observer in self.observers {
            NotificationCenter.default.removeObserver(observer)
        }
        self.observers.removeAll()
    }

    private func update() {
        guard let host = self.host, self.multiplier > 0, self.size.width > 0, self.size.height > 0 else {
            self.node?.stop()
            self.node?.removeFromSupernode()
            self.node = nil
            self.removeObservers()
            return
        }
        if self.observers.isEmpty {
            for name in [Notification.Name.NSProcessInfoPowerStateDidChange, UIAccessibility.reduceMotionStatusDidChangeNotification] {
                self.observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.update()
                })
            }
        }
        let node = self.node ?? WallpaperNYNode()
        self.node = node
        if node.supernode !== host {
            node.isUserInteractionEnabled = false
            host.addSubnode(node)
        }
        node.updateLayout(size: self.size, multiplier: self.multiplier)
    }
}
