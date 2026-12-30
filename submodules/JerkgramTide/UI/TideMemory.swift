import SwiftSignalKit
import UIKit

/// Only the installed root publishes its existing, formatted sample. A
/// player in another account cannot observe this account's label.
public protocol TideMemoryProviding: AnyObject {
    var tideMemoryText: Signal<String?, NoError> { get }
}

@MainActor
final class TideMemory: UILabel {
    private weak var source: TideMemoryProviding?
    private var observation: Disposable?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        font = .monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)
        textColor = UIColor.label.withAlphaComponent(0.78)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSource(_ source: TideMemoryProviding?) {
        self.source = source
        refresh()
    }

    func place(in safe: CGRect) {
        let y = safe.minY >= 40 ? safe.minY - 13 : safe.minY + 1
        // A slide can be in flight during rotation. Never set the frame of
        // the counter-translated label while its transform is non-identity.
        bounds = CGRect(x: 0, y: 0, width: 76, height: 11)
        center = CGPoint(x: safe.minX + 44, y: y + 5.5)
    }

    private func refresh() {
        observation?.dispose()
        observation = nil
        isHidden = true
        text = nil
        guard window != nil, let source else { return }
        observation = (source.tideMemoryText |> deliverOnMainQueue).startStrict(next: { [weak self, weak source] value in
            guard let self, let source, source === self.source, self.window != nil else { return }
            self.text = value
            self.isHidden = value == nil
        })
    }

    deinit { observation?.dispose() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refresh()
    }
}
