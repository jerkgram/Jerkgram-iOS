import AccountContext
import Display
import PeerMessagesMediaPlaylist
import SwiftSignalKit
import TelegramCore
import UIKit

/// A UIKit .overFullScreen sits above the root navigation overlay. Mount
/// Telegram's own ShareController in its own Display presentation context
/// above that sheet. Never export a file or manufacture a share URL here.
@MainActor
final class TideShare {
    private let lookup = MetaDisposable()
    private var generation = 0
    private var host: PresentationContext?
    private weak var session: TelegramSession?
    private weak var view: UIView?
    private var keyboard: CGFloat?
    private var lastLayout: ContainerViewLayout?
    var presenting: Bool { host != nil }
    var changed: (() -> Void)?

    static func available(_ session: TelegramSession) -> Bool {
        guard session.presenter === session.context, session.mayReadLyrics,
              let item = session.state?.item as? MessageMediaPlaylistItem,
              session.fileForQueue(item) != nil else { return false }
        if item.isSavedMusic { return session.acceptsProfileMessage(item.message) }
        guard let message = session.shareMessage else { return false }
        return message.id.namespace == Namespaces.Message.Cloud || message.id.namespace == Namespaces.Message.Local
    }

    func open(_ session: TelegramSession, from view: UIView) {
        guard host == nil, view.window != nil, Self.available(session),
              let item = session.state?.item as? MessageMediaPlaylistItem,
              let file = session.fileForQueue(item) else { return }
        cancel()
        self.session = session
        self.view = view
        let stamp = generation, version = session.version
        if item.isSavedMusic {
            present(.media(file.abstract, nil), stamp: stamp, version: version)
            return
        }
        let id = item.message.id
        // Re-read the same message and peer protection in one transaction
        // at the actual tap. Do not share stale text from a playlist item.
        lookup.set((session.context.engine.messages.jerkgramTideSnapshot(ids: [id])
        |> take(1) |> deliverOnMainQueue).startStrict(next: { [weak self] snapshot in
            guard let self, self.generation == stamp, let current = snapshot.entry(id)?.message,
                  TelegramSession.accessFor(item, snapshot: snapshot) == .allowed else { return }
            if id.namespace == Namespaces.Message.Cloud {
                self.present(.messages([current]), stamp: stamp, version: version)
            } else {
                self.present(.media(file.abstract, nil), stamp: stamp, version: version)
            }
        }))
    }

    private func present(_ subject: ShareControllerSubject, stamp: Int, version: Int) {
        guard generation == stamp, let session, session.version == version, Self.available(session),
              let view, view.window != nil, UIApplication.shared.applicationState == .active,
              let layout = layout() else { return }
        let context = PresentationContext()
        context.view = view
        lastLayout = layout
        context.containerLayoutUpdated(layout, transition: .immediate)
        host = context
        context.controllersUpdated = { [weak self] controllers in
            guard controllers.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, self.generation == stamp, self.host?.controllers.isEmpty == true else { return }
                self.cancel()
                self.changed?()
            }
        }
        // The global root already presents this sheet. Keep Telegram's
        // recipient picker, without a second UIKit presentation on that root.
        let share = session.context.sharedContext.makeShareScreen(context: session.context,
            params: ShareControllerParams(subject: subject, externalShare: false))
        view.endEditing(true)
        context.present(share, on: .root, blockInteraction: false, completion: {})
        changed?()
    }

    private func layout() -> ContainerViewLayout? {
        guard let view,
              let root = session?.context.sharedContext.mainWindow?.viewController as? NavigationController,
              let layout = root.validLayout else { return nil }
        return layout.withUpdatedSize(view.bounds.size).withUpdatedInputHeight(keyboard)
    }

    func resize() {
        guard let host, let layout = layout(), lastLayout != layout else { return }
        lastLayout = layout
        host.containerLayoutUpdated(layout, transition: .immediate)
    }

    func keyboardFrame(_ frame: CGRect) {
        guard host != nil, let view, let screen = view.window?.screen else { return }
        let rect = view.convert(frame, from: screen.coordinateSpace)
        let h = view.bounds.intersection(rect).height
        keyboard = h > 0 ? h : nil
        resize()
    }

    func cancel() {
        generation &+= 1
        lookup.set(nil)
        host?.view = nil
        host = nil
        lastLayout = nil
        keyboard = nil
        session = nil
        view = nil
    }

    deinit { lookup.dispose() }
}
