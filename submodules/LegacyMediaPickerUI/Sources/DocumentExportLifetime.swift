import Foundation

/// Owns one staged source for a native copy-out operation. UIKit may report a
/// result after visual disappearance. Only the picker's lifetime owns cleanup;
/// delegate results are independent and delivered at most once.
final class DocumentExportLifetime {
    private let releaseSource: () -> Void
    private var receiveResult: (([URL]) -> Void)?

    init(releaseSource: @escaping () -> Void, receiveResult: @escaping ([URL]) -> Void) {
        self.releaseSource = releaseSource
        self.receiveResult = receiveResult
    }

    func finish(_ urls: [URL]) {
        let result = self.receiveResult
        self.receiveResult = nil
        result?(urls)
    }

    deinit {
        self.releaseSource()
    }
}
