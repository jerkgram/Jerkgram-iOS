import Foundation
import Display
import SwiftSignalKit
import TelegramPresentationData
import LegacyMediaPickerUI

/// Main-thread owner for one presenting page. Only the native delegate can
/// supply an import copy. Neither dismissal nor successful inspection grants
/// permission to write anything into an account.
final class DocumentArchiveSelection {
    enum Result: Equatable {
        case cancelled
        case inspected(DocumentArchiveInspection)
    }

    private final class Presentation {}
    private weak var presentation: Presentation?
    private var reading: MetaDisposable?
    private let inspect: (URL) -> Signal<DocumentArchiveInspection, NoError>

    init(inspect: @escaping (URL) -> Signal<DocumentArchiveInspection, NoError> = inspectDocumentArchiveCopy) {
        self.inspect = inspect
    }

    deinit {
        self.reading?.dispose()
    }

    func picker(theme: PresentationTheme, completion: @escaping (Result) -> Void) -> ViewController? {
        guard let receive = self.begin(completion: completion) else { return nil }
        return legacyICloudFilePicker(theme: theme, mode: .import, hasMultiselection: false,
                                     documentTypes: ["public.zip-archive", "public.data"], completionAfterDismissal: true, completion: receive)
    }

    // Only the delegate closure holds a presentation. If UIKit releases the
    // picker without a callback, the page is free to try again. A late delegate
    // cannot settle or unlock another selection.
    func begin(completion: @escaping (Result) -> Void) -> (([URL]) -> Void)? {
        precondition(Thread.isMainThread)
        guard self.presentation == nil, self.reading == nil else { return nil }
        let ticket = Presentation()
        self.presentation = ticket
        return { [weak self] urls in
            precondition(Thread.isMainThread)
            guard let self, self.presentation === ticket else { return }
            self.presentation = nil
            guard let url = urls.first else {
                completion(.cancelled)
                return
            }
            guard urls.count == 1, url.isFileURL, (url.host ?? "").isEmpty, !url.path.utf8.contains(0) else {
                completion(.inspected(.failed))
                return
            }
            let work = MetaDisposable()
            self.reading = work
            let settle: (DocumentArchiveInspection) -> Void = { [weak self, weak work] outcome in
                guard let self, let work, self.reading === work else { return }
                self.reading = nil
                work.dispose()
                completion(.inspected(outcome))
            }
            work.set((self.inspect(url) |> take(1) |> deliverOnMainQueue).startStrict(next: settle, completed: {
                settle(.failed)
            }))
        }
    }

    func cancel() {
        precondition(Thread.isMainThread)
        self.presentation = nil
        let reading = self.reading
        self.reading = nil
        reading?.dispose()
    }
}
