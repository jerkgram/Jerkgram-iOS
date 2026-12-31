import AccountContext
import Foundation
import PeerMessagesMediaPlaylist
import SwiftSignalKit
import TelegramCore
import TelegramUIPreferences
import UIKit

/// One lightweight listener while the profile shows a saved track. The
/// provider performs the same peer, document and access checks on each change.
public final class TideProfileMusicLabels {
    public typealias Fields = (title: String?, artist: String?)
    public var onChange: (() -> Void)?

    private weak var account: Account?
    private weak var file: TelegramMediaFile?
    private var peerId: EnginePeer.Id?
    private var fallback: Fields = (nil, nil)
    private var rendered: Fields = (nil, nil)
    private var visible = false
    private var pending = false
    private var observation: Disposable?

    public init() {}

    deinit {
        self.observation?.dispose()
    }

    public func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        self.updateObservation()
    }

    public func clear() {
        self.file = nil
        self.account = nil
        self.peerId = nil
        self.fallback = (nil, nil)
        self.rendered = (nil, nil)
        self.updateObservation()
    }

    public func fields(account: Account, peerId: EnginePeer.Id?, file: TelegramMediaFile, fallback: JerkgramMusicMetadata) -> Fields {
        self.account = account
        self.peerId = peerId
        self.file = file
        self.fallback = (fallback.title, fallback.artist)
        self.rendered = self.current()
        self.updateObservation()
        return self.rendered
    }

    private func current() -> Fields {
        guard let account = self.account, let file = self.file, let peerId = self.peerId else { return self.fallback }
        let details = TidePlayingDetails.profile(account: account, peerId: peerId, file: file)
        return (details?.title ?? self.fallback.title, details?.artist ?? self.fallback.artist)
    }

    private func updateObservation() {
        guard self.visible, self.account != nil, self.file != nil, self.peerId != nil else {
            self.observation?.dispose()
            self.observation = nil
            return
        }
        guard self.observation == nil else { return }
        // ValuePromise immediately replays the revision missed while covered.
        // Leave the layout pass before asking a host to measure a changed title.
        self.observation = TidePlayingDetails.changes.start(next: { [weak self] _ in
            guard let self, !self.pending else { return }
            self.pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                guard self.visible, self.observation != nil else { return }
                let fields = self.current()
                guard fields.title != self.rendered.title || fields.artist != self.rendered.artist else { return }
                self.onChange?()
            }
        })
    }
}

/// Equality is deliberately independent of the playback clock. A title,
/// artwork or permission change can update Now Playing without a timer.
struct TidePublishedMusic: Equatable {
    let version: Int
    let player: Int32
    let title: String?
    let artist: String?
    let artwork: ObjectIdentifier?

    @MainActor init?(_ session: TelegramSession) {
        guard session.presentsMusic, session.mayPresentMusic, let state = session.state else { return nil }
        self.version = session.version
        self.player = state.playerIndex
        self.title = session.metadata.resolved.title
        self.artist = session.metadata.resolved.artist
        self.artwork = session.image.map(ObjectIdentifier.init)
    }
}

/// The owner is weak. No process-wide copy of metadata, artwork, message
/// or account survives the player. Consumers must present the live identity.
public enum TidePlayingDetails {
    private static let revision = ValuePromise<Int>(0, ignoreRepeated: true)
    @MainActor private static var generation = 0
    @MainActor private static weak var current: TelegramSession?

    public static var changes: Signal<Int, NoError> { revision.get() }

    @MainActor static func changed(_ source: TelegramSession, available: Bool) {
        if available {
            current = source
        } else {
            guard current === source else { return }
            current = nil
        }
        generation &+= 1
        revision.set(generation)
    }

    /// A profile only borrows a verified projection of its own saved
    /// music. The same document posted by somebody else is not enough.
    public static func profile(account: Account, peerId: EnginePeer.Id?, file: TelegramMediaFile) -> (title: String?, artist: String?)? {
        MainActor.assumeIsolated {
            guard let source = current, source.context.account === account, source.isProfileMusic,
                  source.presentsMusic, source.mayPresentMusic, let state = source.state,
                  let item = state.item as? MessageMediaPlaylistItem, item.message.id.peerId == peerId,
                  let reference = source.fileForQueue(item),
                  TelegramSession.sameDocument(reference.media, file) else { return nil }
            return (source.metadata.resolved.title, source.metadata.resolved.artist)
        }
    }

    /// The media manager consumes these on its main-queue delivery.
    public static func labels(account: Account, state: SharedMediaPlayerItemPlaybackState) -> (title: String?, artist: String?, cover: UIImage?)? {
        MainActor.assumeIsolated {
            guard let source = current, source.context.account === account, source.presentsMusic,
                  source.mayPresentMusic, let live = source.state, live.playerIndex == state.playerIndex,
                  live.playlistId.isEqual(to: state.playlistId), TideHeader.sameMusicItem(live.item, state.item),
                  source.controls(state) else { return nil }
            return (source.metadata.resolved.title, source.metadata.resolved.artist, source.image)
        }
    }
}

public extension TideHeader {
    /// A fixed header supplies its own account. The root follows the global
    /// transport, resolving only owner changes, never an item or clock tick.
    static func musicOwner(in presenter: AccountContext, source: Account?) -> Signal<AccountContext?, NoError> {
        let account: Signal<Account?, NoError>
        if let source {
            account = .single(source)
        } else {
            account = presenter.sharedContext.mediaManager.globalMediaPlayerState
            |> map { value -> Account? in
                guard let (account, _, kind) = value, kind == .music || kind == .file else { return nil }
                return account
            }
            |> distinctUntilChanged(isEqual: { $0 === $1 })
        }
        return account
        |> mapToSignal { [weak presenter] account -> Signal<AccountContext?, NoError> in
            guard let presenter, let account else { return .single(nil) }
            // An account record id alone can survive a replaced session.
            return presenter.sharedContext.activeAccountContexts
            |> map { [weak presenter] contexts -> AccountContext? in
                guard let presenter, contexts.primary === presenter else { return nil }
                return contexts.accounts.first(where: { $0.0 == account.id && $0.1.account === account })?.1
            }
        }
        |> distinctUntilChanged(isEqual: { $0 === $1 })
        |> deliverOnMainQueue
    }

    struct Panel {
        public let version: Int
        public let playerIndex: Int32
        public let item: SharedMediaPlaylistItem
        public let kind: MediaManagerPlayerType
        public let title: String
        public let artist: String
        public let image: UIImage?
        public let showsPause: Bool

        @MainActor fileprivate init(_ session: TelegramSession, _ state: SharedMediaPlayerItemPlaybackState) {
            self.version = session.version
            self.playerIndex = state.playerIndex
            self.item = state.item
            self.kind = session.transportKind
            self.title = session.displayTitle
            self.artist = session.displayArtist
            self.image = session.image
            self.showsPause = session.showsPause
        }
    }

    // willResignActive can arrive while applicationState still says active.
    // Keep the music layout reserved until this route can verify playback again.
    var checkingPanel: Bool { !panelActive || session.checkingPanel }

    var panel: Panel? {
        // Keep the verified track visible while the app switcher is open.
        // The session still observes the lock, account and playback identity.
        guard panelActive, session.mayDisplayPlayback, let state = session.state,
              session.controls(state) else { return nil }
        if let location = state.playlistLocation as? PeerMessagesPlaylistLocation,
           case let .custom(_, _, _, _, hidePanel) = location, hidePanel { return nil }
        return Panel(session, state)
    }

    enum PanelAction { case toggle, next, previous, close, open }

    /// A touch begun on another track, view or account cannot operate the
    /// new transport. The expanded screen keeps the normal Tide route.
    func perform(_ action: PanelAction, from expected: Panel, in window: UIWindow, isCurrent: @escaping () -> Bool = { true }) {
        guard isCurrent(), session.mayControlPlayback, JerkgramMusicPlayer.isEnabled, !Self.hasPresentedPlayer,
              UIApplication.shared.applicationState == .active, let current = panel,
              expected.version == current.version, expected.playerIndex == current.playerIndex,
              expected.kind == current.kind, Self.sameMusicItem(expected.item, current.item) else { return }
        switch action {
        case .toggle:
            session.send(.playback(.togglePlayPause), version: expected.version)
        case .next:
            session.send(.next, version: expected.version)
        case .previous:
            session.send(.previous, version: expected.version)
        case .close:
            session.context.sharedContext.mediaManager.setPlaylist(nil, type: current.kind, control: .playback(.pause))
        case .open:
            _ = open(item: current.item, in: window, retry: { [weak self, weak window] in
                guard let self, let window else { return }
                self.perform(.open, from: expected, in: window, isCurrent: isCurrent)
            })
        }
    }
}
