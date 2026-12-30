import Foundation
import UIKit
import UniformTypeIdentifiers
import Display
import TelegramPresentationData
import LegacyUI
import TelegramCore

private class DocumentPickerViewController: UIDocumentPickerViewController {
    var forceDarkTheme = false
    var didDisappear: (() -> Void)?
    // UIKit's delegate is weak and the wrapper can leave before didPick.
    // Keep the delegate until UIKit releases this picker, including late callbacks.
    var resultOwner: UIDocumentPickerDelegate?
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        if #available(iOS 13.0, *), self.forceDarkTheme {
            self.overrideUserInterfaceStyle = .dark
        }
    }
    
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        
        self.didDisappear?()
    }
}

/// The host's own content: it draws nothing, so a touch that reaches it means the picker is not on top.
private final class DocumentPickerHostView: UIView {
    var passesTouchesThrough: (() -> Bool)?
    
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let result = super.hitTest(point, with: event)
        if result === self, let passesTouchesThrough = self.passesTouchesThrough, passesTouchesThrough() {
            return nil
        }
        return result
    }
}

private final class DocumentPickerHostViewController: UIViewController {
    let hostView = DocumentPickerHostView()
    
    override func loadView() {
        self.view = self.hostView
    }
}

private final class LegacyICloudFileController: LegacyController, UIDocumentPickerDelegate {
    let completion: ([URL]) -> Void
    private let pickerPresentation = DocumentPickerPresentation()
    private var sceneActivationObserver: NSObjectProtocol?
    
    init(presentation: LegacyControllerPresentation, theme: PresentationTheme?, completion: @escaping ([URL]) -> Void) {
        self.completion = completion
        
        super.init(presentation: presentation, theme: theme)
        
        // Touches the host view lets through go on to the controllers below.
        self.hasSparseContainerView = true
    }
    
    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        if let sceneActivationObserver = self.sceneActivationObserver {
            NotificationCenter.default.removeObserver(sceneActivationObserver)
        }
    }
    
    func bindHost(_ hostController: DocumentPickerHostViewController) {
        hostController.hostView.passesTouchesThrough = { [weak self] in
            // Hit-testing can also come from a hover; giving up on a lost picker is idempotent, so that is harmless.
            guard let self, self.pickerPresentation.isLost else {
                return false
            }
            DispatchQueue.main.async { [weak self] in
                self?.cancelIfPickerLost(reason: "touch")
            }
            return true
        }
        self.bind(controller: hostController)
    }
    
    func pickerPresentationRequested(_ picker: UIViewController) {
        self.pickerPresentation.presentationRequested(picker: picker)
        
        // The picker's presentation can be cancelled while UIKit holds it back (a Files app locked with Face ID
        // makes the app inactive then, and with passcode auto-lock on the app lock dismisses what the root presents). The host checks once
        // UIKit can no longer be holding it, and again shortly after the scene is active again, when UIKit has
        // settled its presentations; a touch on the host checks too.
        DispatchQueue.main.asyncAfter(deadline: .now() + DocumentPickerPresentation.presentationDelayLimit + 0.1, execute: { [weak self] in
            self?.cancelIfPickerLost(reason: "presentation limit")
        })
        if self.sceneActivationObserver == nil {
            self.sceneActivationObserver = NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main, using: { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: { [weak self] in
                    self?.cancelIfPickerLost(reason: "scene activation")
                })
            })
        }
    }
    
    func pickerDidDisappear() {
        self.pickerPresentation.pickerDidDisappear()
    }
    
    private func cancelIfPickerLost(reason: String) {
        if self.pickerPresentation.isLost {
            Logger.shared.log("LegacyICloudFilePicker", "the document picker is gone without a result, cancelling (\(reason))")
            self.finish(urls: [])
        }
    }
    
    private func finish(urls: [URL]) {
        if self.pickerPresentation.finish() {
            self.completion(urls)
        }
    }
    
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.finish(urls: [])
    }
    
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        self.finish(urls: urls)
    }
    
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        self.finish(urls: [url])
    }
}

public enum LegacyICloudFilePickerMode {
    case `default`
    case `import`
    case `export`
    
    /// iOS 14 replaced `UIDocumentPickerMode` with an `asCopy` flag on the opening/exporting
    /// initializers: the old `.open` is `asCopy: false`, while `.import` and `.exportToService`
    /// are both `asCopy: true`.
    var asCopy: Bool {
        switch self {
        case .default:
            return false
        case .import, .export:
            return true
        }
    }
}

// Confirmation UI can only be presented after Files and its wrapper are gone.
// UIKit may deliver the delegate result on either side of that boundary.
final class DocumentPickerResult {
    private var completion: (([URL]) -> Void)?
    private var urls: [URL]?
    private var dismissed = false
    private var dismissing = false

    init(_ completion: @escaping ([URL]) -> Void) { self.completion = completion }

    func receive(_ urls: [URL]) {
        guard self.completion != nil, self.urls == nil else { return }
        self.urls = urls
        self.deliver()
    }

    func beginDismissal() -> Bool {
        guard !self.dismissing else { return false }
        self.dismissing = true
        return true
    }

    func finishDismissal() {
        self.dismissed = true
        self.deliver()
    }

    private func deliver() {
        guard self.dismissed, let urls = self.urls, let completion = self.completion else { return }
        self.completion = nil
        self.urls = nil
        completion(urls)
    }
}

public func legacyICloudFilePicker(theme: PresentationTheme, mode: LegacyICloudFilePickerMode = .default, hasMultiselection: Bool = false, url: URL? = nil, documentTypes: [String] = ["public.item"], forceDarkTheme: Bool = false, completionAfterDismissal: Bool = false, dismissed: @escaping () -> Void = {}, completion: @escaping ([URL]) -> Void) -> ViewController {
    var dismissImpl: (() -> Void)?
    let result = completionAfterDismissal ? DocumentPickerResult(completion) : nil
    let legacyController = LegacyICloudFileController(presentation: .modal(animateIn: true), theme: theme, completion: { urls in
        result?.receive(urls)
        dismissImpl?()
        if result == nil { completion(urls) }
    })
    legacyController.statusBar.statusBarStyle = .Black
    
    let controller: DocumentPickerViewController
    if case .export = mode, let url = url {
        controller = DocumentPickerViewController(forExporting: [url], asCopy: true)
    } else {
        // The old `documentTypes:` initializer took raw UTI strings, so identifiers the system does
        // not know (e.g. "org.xiph.flac", which the app does not declare) must not be dropped --
        // dropping them would silently make those files unselectable, and dropping all of them would
        // silently widen the picker to every file.
        let contentTypes = documentTypes.map { UTType($0) ?? UTType(importedAs: $0) }
        controller = DocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: mode.asCopy)
    }
    controller.forceDarkTheme = forceDarkTheme || theme.overallDarkAppearance
    controller.didDisappear = { [weak legacyController] in
        legacyController?.pickerDidDisappear()
        dismissImpl?()
    }
    controller.delegate = legacyController
    if #available(iOSApplicationExtension 11.0, iOS 11.0, *), hasMultiselection {
        controller.allowsMultipleSelection = true
    }
    
    legacyController.presentationCompleted = { [weak legacyController] in
        if let legacyController = legacyController {
            if let window = legacyController.view.window {
                controller.popoverPresentationController?.sourceView = window
                controller.popoverPresentationController?.sourceRect = CGRect(origin: CGPoint(x: window.bounds.width / 2.0, y: window.bounds.size.height - 1.0), size: CGSize(width: 1.0, height: 1.0))
                legacyController.presentationCompleted = nil
                controller.resultOwner = legacyController
                window.rootViewController?.present(controller, animated: true)
                legacyController.pickerPresentationRequested(controller)
            }
        }
    }
    
    dismissImpl = { [weak legacyController, weak controller] in
        guard let result else {
            legacyController?.dismiss()
            dismissed()
            return
        }
        guard result.beginDismissal() else { return }
        let finish = {
            dismissed()
            result.finishDismissal()
        }
        let dismissWrapper = { [weak legacyController] in
            if let legacyController { legacyController.dismiss(completion: finish) }
            else { finish() }
        }
        guard let controller, controller.presentingViewController != nil else {
            dismissWrapper()
            return
        }
        if controller.isBeingDismissed, let transition = controller.transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { _ in dismissWrapper() }) { return }
        controller.dismiss(animated: true, completion: dismissWrapper)
    }
    legacyController.bindHost(DocumentPickerHostViewController())
    return legacyController
}

// Copy-out needs no destination URL or placeholder controller. The actual picker
// owns the staging lease through cancellation, dismissal and provider handoff.
/// The presenter can revoke just its own outstanding copy-out if the
/// account or sharing permission changes. A delivered provider result is final.
public final class PreparedExportPresentation {
    fileprivate weak var picker: PreparedExportPicker?
    private var watch: DocumentPickerPresentation?
    private let interrupted: ((PreparedExportPresentation) -> Void)?

    /// Losing a controller is distinct from Files confirming or cancelling.
    /// No destination or provider outcome is inferred from that event.
    public init(interrupted: ((PreparedExportPresentation) -> Void)? = nil) {
        self.interrupted = interrupted
    }

    fileprivate func observe(_ picker: PreparedExportPicker) {
        guard self.interrupted != nil else { return }
        let watch = DocumentPickerPresentation()
        watch.presentationRequested(picker: picker)
        self.watch = watch
        picker.admission = watch
        picker.releasedWithoutResult = { [weak self] in self?.lost(watch) }
        // UIKit can drop a remote picker before its view ever appears.
        DispatchQueue.main.asyncAfter(deadline: .now() + DocumentPickerPresentation.presentationDelayLimit + 0.1) { [weak self] in
            if watch.isLost { self?.lost(watch) }
        }
    }

    private func lost(_ watch: DocumentPickerPresentation) {
        guard self.watch === watch, watch.finish() else { return }
        self.revoke()
        self.interrupted?(self)
    }

    public func revoke() {
        precondition(Thread.isMainThread)
        self.watch = nil
        self.picker?.revoke()
        self.picker = nil
    }
}

final class PreparedExportPicker: UIDocumentPickerViewController, UIDocumentPickerDelegate {
    private var source: PreparedDocumentExport?

    private var completion: (([URL]) -> Void)?

    private(set) var revoked = false
    private var finished = false
    fileprivate var admission: DocumentPickerPresentation?
    fileprivate var releasedWithoutResult: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // The delegate may be late. Keep the staging lease while the picker
        // is alive, even when a provider covers it or dismissal has begun.
        self.admission?.pickerDidDisappear()
    }

    deinit {
        if let interrupted = self.releasedWithoutResult {
            DispatchQueue.main.async { interrupted() }
        }
    }

    private func finishObservation() {
        _ = self.admission?.finish()
        self.admission = nil
        self.releasedWithoutResult = nil
    }

    func revoke() {
        guard !self.finished else { return }
        self.finished = true
        self.finishObservation()
        self.revoked = true
        self.delegate = nil
        self.completion = nil
        self.source = nil
        if self.presentingViewController != nil && !self.isBeingPresented && !self.isBeingDismissed {
            self.dismiss(animated: false)
        }
    }

    private func finish(_ urls: [URL]) {
        guard !self.finished else { return }
        self.finished = true
        self.finishObservation()
        let callback = self.completion
        self.completion = nil
        callback?(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.finish([])
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        self.finish(urls)
    }

    static func make(source: PreparedDocumentExport, dark: Bool, presentation: PreparedExportPresentation? = nil, completion: (([URL]) -> Void)? = nil) -> PreparedExportPicker? {
        guard presentation?.picker == nil, source.claimForPicker() else { return nil }
        let picker = PreparedExportPicker(forExporting: [source.url], asCopy: true)
        presentation?.picker = picker
        picker.source = source
        picker.completion = completion
        picker.delegate = picker
        if dark {
            picker.overrideUserInterfaceStyle = .dark
        }
        return picker
    }
}

extension PreparedDocumentExport {
    /// True means presentation was requested, not that the provider saved a file.
    /// Only a native delegate result invokes completion. Cancellation returns an
    /// empty list. A failed admission or a disappearing view is not a result.
    public func requestPresentation(from origin: UIViewController, dark: Bool, presentation: PreparedExportPresentation? = nil, completion: (([URL]) -> Void)? = nil) -> Bool {
        precondition(Thread.isMainThread)
        guard let window = origin.viewIfLoaded?.window, !window.isHidden,
              !origin.isBeingDismissed, !origin.isBeingPresented,
              let root = window.rootViewController, root.viewIfLoaded?.window === window,
              !root.isBeingDismissed, !root.isBeingPresented else { return false }
        let presenter = root.presentedViewController === origin ? origin : root
        guard presenter.presentedViewController == nil else {
            return false
        }
        if let scene = window.windowScene, scene.activationState != .foregroundActive {
            return false
        }
        guard let picker = PreparedExportPicker.make(source: self, dark: dark, presentation: presentation, completion: completion) else { return false }
        presentation?.observe(picker)
        picker.popoverPresentationController?.sourceView = window
        picker.popoverPresentationController?.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.maxY - 1.0, width: 1.0, height: 1.0)
        presenter.present(picker, animated: true) { [weak picker] in
            if let picker, picker.revoked, picker.presentingViewController != nil && !picker.isBeingDismissed {
                picker.dismiss(animated: false)
            }
        }
        return true
    }
}
