import UIKit
import Display
import AsyncDisplayKit
import TabBarLayout

/// Listen to the primary list's own pan. This observer always fails on
/// touch-down. It never recognizes, prevents or cancels another gesture.
final class TabBarScrollObserver: UIGestureRecognizer {
    private weak var observed: UIPanGestureRecognizer?
    private var scroll = TabBarAccessoryScroll()
    var collapsed = false
    var changed: ((Bool) -> Void)?
    var eligible: ((CGPoint) -> Bool)?

    func stop() {
        self.observed?.removeTarget(self, action: #selector(self.listPanned(_:)))
        self.observed = nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        defer { self.state = .failed }
        self.stop()
        guard let touch = touches.first, let host = self.view, self.eligible?(touch.location(in: host)) == true else { return }
        var ancestor = touch.view
        while let view = ancestor, view !== host {
            if let source: UIScrollView = (view.asyncdisplaykit_node as? ListView)?.scroller ?? (view as? UIScrollView) {
                if source.isScrollEnabled && (source is ListViewScroller || source.alwaysBounceVertical
                    || source.contentSize.height + source.adjustedContentInset.top + source.adjustedContentInset.bottom > source.bounds.height) {
                    self.observed = source.panGestureRecognizer
                    source.panGestureRecognizer.addTarget(self, action: #selector(self.listPanned(_:)))
                    return
                }
            }
            ancestor = view.superview
        }
    }

    @objc private func listPanned(_ pan: UIPanGestureRecognizer) {
        guard pan === self.observed, let window = self.view?.window, pan.view?.window === window else {
            self.stop()
            return
        }
        switch pan.state {
        case .began:
            self.scroll.begin()
        case .changed:
            let delta = pan.translation(in: window)
            if let collapsed = self.scroll.change(x: delta.x, y: delta.y, collapsed: self.collapsed) {
                self.changed?(collapsed)
            }
        case .cancelled, .failed, .ended:
            self.stop()
        default:
            break
        }
    }
}
