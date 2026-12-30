import Foundation
import SwiftSignalKit

/// The system icon belongs to the application, not an account or a page.
/// Hold no controller or bindings after the last open page is released.
/// The caller performs all native eligibility checks before select.
final class AppIconSelection {
    private let defaultName: String?
    private let read: () -> String?
    private let request: (String?, @escaping (Bool) -> Void) -> Void
    private let selected: ValuePromise<String?>
    private static weak var current: AppIconSelection?
    private static var pending: UUID?

    static func application(defaultName: String?, read: @escaping () -> String?, request: @escaping (String?, @escaping (Bool) -> Void) -> Void) -> AppIconSelection {
        precondition(Thread.isMainThread)
        if let current = self.current {
            current.refresh()
            return current
        }
        let owner = AppIconSelection(defaultName: defaultName, read: read, request: request)
        self.current = owner
        return owner
    }

    private init(defaultName: String?, read: @escaping () -> String?, request: @escaping (String?, @escaping (Bool) -> Void) -> Void) {
        self.defaultName = defaultName
        self.read = read
        self.request = request
        self.selected = ValuePromise<String?>(read() ?? defaultName, ignoreRepeated: true)
    }

    var changes: Signal<String?, NoError> {
        return self.selected.get()
    }

    func refresh() {
        precondition(Thread.isMainThread)
        self.selected.set(self.read() ?? self.defaultName)
    }

    func select(_ alternate: String?) {
        precondition(Thread.isMainThread)
        guard Self.pending == nil else { return }
        let installed = self.read()
        guard installed != alternate else {
            self.selected.set(installed ?? self.defaultName)
            return
        }
        // Reserve before publication: a subscriber can synchronously re-enter.
        let token = UUID()
        Self.pending = token
        self.selected.set(installed ?? self.defaultName)
        self.request(alternate) { _ in
            Queue.mainQueue().async {
                guard AppIconSelection.pending == token else { return }
                AppIconSelection.pending = nil
                // The original page may have gone away during the system prompt.
                AppIconSelection.current?.refresh()
            }
        }
    }
}
