import AVFoundation
import AccountContext
import AudioFeatureExtraction
import Foundation
import PeerMessagesMediaPlaylist
import ProfileMusicAnalysis
import SwiftSignalKit
import TelegramCore
import TelegramUIPreferences
import UIKit
import UniversalMediaPlayer

@MainActor
final class TelegramSession {
    private struct Key: Hashable {
        let message: EngineMessage.Id
        let resource: AnyHashable
        let media: EngineMedia.Id
    }

    let profileID = TideProbe.allocate()
    // All reads, settings and commands stay with the playback owner. A
    // different primary account can host the screen, but never its data.
    let context: AccountContext
    let presenter: AccountContext
    private let transport = MetaDisposable()
    private let protection = MetaDisposable()
    private var routeRefresh: DisposableSet?
    private var retryRouteAfter: DispatchTime?
    private var transportEpoch = 0
    private var missing: DispatchWorkItem?
    private var foreground = true
    private(set) var interrupted = false
    private(set) var transportKind: MediaManagerPlayerType = .music
    private var needsValidation = false
    private var restartLyrics = false
    private var profileFiles: [EngineMedia.Id: TelegramMediaFile] = [:]
    let metadata = TideLocalMetadata()
    private var watch = 0
    private var awaitingRoute = false
    private var access: TideAccess = .unknown
    private let artwork = MetaDisposable()
    private var isExpanded = false
    private var previewing = false
    private var thumbnail = false
    private var published: TidePublishedMusic?
    var presentsMusic: Bool {
        guard !isExpanded else { return true }
        guard previewing, let location = state?.playlistLocation as? PeerMessagesPlaylistLocation else { return false }
        if case let .custom(_, _, _, _, hidePanel) = location { return !hidePanel }
        return true
    }

    func publishMusic() {
        let next = TidePublishedMusic(self)
        guard next != published else { return }
        published = next
        TidePlayingDetails.changed(self, available: next != nil)
    }
    private var artworkEpoch = 0
    private var fileTitle = ""
    var displayTitle: String {
        if !mayPresentMusic {
            return language("Аудио", "Audio")
        }
        if let resolved = metadata.resolved.title { return resolved }
        if !title.isEmpty { return title }
        return context.sharedContext.currentPresentationData.with { $0.strings.MediaPlayer_UnknownTrack }
    }
    var displayArtist: String {
        if !mayPresentMusic { return "" }
        if let resolved = metadata.resolved.artist { return resolved }
        if !artist.isEmpty { return artist }
        return context.sharedContext.currentPresentationData.with { $0.strings.MediaPlayer_UnknownArtist }
    }

    /// Keep a localized fallback from becoming a provider keyword. Never
    /// replace Telegram's actual audio attributes or use a sender's name.
    func musicalFields(_ title: String?, _ artist: String?) -> (title: String, artist: String) {
        let strings = context.sharedContext.currentPresentationData.with { $0 }.strings
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let performer = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let validName = name.caseInsensitiveCompare(strings.MediaPlayer_UnknownTrack) != .orderedSame
        let validArtist = performer.caseInsensitiveCompare(strings.MediaPlayer_UnknownArtist) != .orderedSame
        return (validName ? TideSearchHints.descriptor(name, artist: false) ?? "" : "",
                validArtist ? TideSearchHints.descriptor(performer, artist: true) ?? "" : "")
    }
    private let features = MetaDisposable()
    private var analysis: TideFieldAudio?
    private var subscribed = false
    let desk: LyricDesk
    private var key: Key?
    private var lastStep: Double?
    private var motion = LabMotion()
    private var latency = 0.0
    private(set) var version = 0
    private(set) var loading = false
    private var playback: SharedMediaPlayerItemPlaybackState?
    // Playback controls need only the live transport. File access, covers,
    // queue, sharing and lyrics still require a verified music snapshot.
    var state: SharedMediaPlayerItemPlaybackState? { playback }
    var mayDisplayPlayback: Bool { active && foreground && !loading && playback != nil }
    var mayControlPlayback: Bool { mayDisplayPlayback && !interrupted }
    var mayPresentMusic: Bool { active && foreground && !loading && access == .allowed }
    var mayReadLyrics: Bool { mayPresentMusic && !interrupted }
    var isProfileMusic: Bool { (playback?.item as? MessageMediaPlaylistItem)?.isSavedMusic == true }
    var shareMessage: EngineRawMessage? {
        guard mayReadLyrics, let item = state?.item as? MessageMediaPlaylistItem,
              Self.localFile(item) != nil else { return nil }
        return item.message
    }
    // Saved profile music uses synthetic local ids. Only a verified
    // message-backed track has a destination in the owner's history.
    var sourceMessageId: EngineMessage.Id? {
        guard let id = shareMessage?.id,
              id.namespace == Namespaces.Message.Cloud || id.namespace == Namespaces.Message.Local else { return nil }
        return id
    }

    func openSourceMessage(_ id: EngineMessage.Id, version expected: Int) {
        guard version == expected, sourceMessageId == id, mayControlPlayback, let state, controls(state),
              JerkgramMusicPlayer.isEnabled, UIApplication.shared.applicationState == .active else { return }
        context.sharedContext.navigateToChat(accountId: context.account.id, peerId: id.peerId, messageId: id)
    }

    private(set) var title = ""
    private(set) var artist = ""
    private(set) var image: UIImage?
    var lyrics: Lyrics? { desk.selection?.lyrics }
    var provider: LyricProvider? { desk.selection?.saved.hit.source }
    var shift: Double { desk.selection?.saved.shift ?? 0 }
    var language: TideLanguage {
        context.sharedContext.currentPresentationData.with { TideLanguage($0.strings.baseLanguageCode) }
    }
    var message: String { desk.message.isEmpty ? "" : desk.message.text(language) }
    private(set) var active = false
    var fetching: Bool { desk.fetching }
    var style: UIUserInterfaceStyle = .dark
    var reading = false
    var changed: (() -> Void)?
    // The full player can follow an already loaded score under its AirPlay
    // picker. Only the validated, same-item path below supplies these ticks.
    var routePositionChanged: (() -> Void)?

    init(context: AccountContext, presenter: AccountContext) {
        self.context = context
        self.presenter = presenter
        let account = URL(fileURLWithPath: context.account.basePath, isDirectory: true)
        desk = LyricDesk(files: LyricFiles(account: account))
        desk.changed = { [weak self] in
            guard let self else { return }
            TideProbe.lyrics(self.desk, session: self.profileID, generation: self.version)
            self.changed?()
        }
    }

    enum Route {
        case waiting, tide, stale
    }

    // After a confirmed track loses its Postbox snapshot we keep the
    // reading position under loading, with all work gated by mayReadLyrics.
    // Only that case permits a tap to recheck the same live document.
    private var accessGrace: DispatchTime?
    private var recheckingAccess: Bool {
        loading && access == .allowed && !needsValidation && !awaitingRoute
    }

    var waitingForPlayback: Bool { loading && !recheckingAccess }

    // Distinguish an in-flight transport or access snapshot from a final
    // denial. A pending presenter must not fall through to a second player.
    var checkingPanel: Bool { active && foreground && (interrupted || loading || awaitingRoute) }

    /// A first snapshot can predate the Telegram cache fill. A tap can
    /// request that fill, but only a verified observation grants access.
    func route(for item: SharedMediaPlaylistItem, deadline: DispatchTime? = nil) -> Route {
        let candidate = item as? MessageMediaPlaylistItem
        if waitingForPlayback { return .waiting }
        // The global panel can outlive a short loading state. Wait for
        // playback to confirm the tapped item again before opening it.
        guard let playback else { return loading || awaitingRoute ? .waiting : .stale }
        guard playback.item.id.isEqual(to: item.id) else { return .stale }
        if !arePlaylistItemsEqual(playback.item, item) {
            guard let candidate, let current = playback.item as? MessageMediaPlaylistItem,
                  Self.renewedReference(current, candidate) else { return .stale }
        }
        if awaitingRoute { return .waiting }
        if access == .unknown || recheckingAccess, active, foreground, let candidate, Self.musicFile(candidate) != nil {
            if refreshForTap(candidate, deadline: deadline), recheckingAccess { return .waiting }
        }
        return mayControlPlayback && controls(playback) ? .tide : .stale
    }

    private func cancelRouteRefresh() {
        routeRefresh?.dispose()
        routeRefresh = nil
    }

    // Global search may play a remote message not yet in Postbox. An old
    // user chat can also have no CachedUserData (two protection flags).
    // Only the explicit presentation handshake uses this path. Never use a
    // successful fetch itself to authorize a playlist item or start lyrics.
    private func refreshForTap(_ candidate: MessageMediaPlaylistItem, deadline: DispatchTime?) -> Bool {
        if routeRefresh != nil { return true }
        let now = DispatchTime.now()
        if let retryRouteAfter, now < retryRouteAfter { return false }
        let id = candidate.message.id
        guard candidate.isSavedMusic || id.namespace == Namespaces.Message.Cloud else { return false }
        retryRouteAfter = now + .seconds(15)
        // Leave time for the owner to retry the original tap while valid.
        let end = min(now + .milliseconds(1500), deadline.map { $0 - .milliseconds(150) } ?? .distantFuture)
        guard end > now else { return false }
        let requests = DisposableSet()
        routeRefresh = requests
        if !candidate.isSavedMusic {
            // skipLocal=false makes this a local read when the row exists.
            requests.add(context.engine.messages.getMessagesLoadIfNecessary([id], strategy: .cloud(skipLocal: false)).startStrict())
        }
        if id.peerId.namespace == Namespaces.Peer.CloudUser {
            requests.add(context.engine.peers.fetchAndUpdateCachedPeerData(peerId: id.peerId).startStrict())
        }
        TideProbe.event("RouteVerify")
        DispatchQueue.main.asyncAfter(deadline: end) { [weak self, weak requests] in
            guard let self, let requests, self.routeRefresh === requests else { return }
            self.cancelRouteRefresh()
            TideProbe.event("RouteUnverified")
            self.changed?()
        }
        return true
    }

    func itemForProfile(_ target: PeerMessagesPlaylistLocation?) -> SharedMediaPlaylistItem? {
        guard let target, case let .savedMusic(requested, at, _) = target,
              let item = playback?.item as? MessageMediaPlaylistItem, item.isSavedMusic,
              let location = playback?.playlistLocation as? PeerMessagesPlaylistLocation,
              case let .savedMusic(live, _, _) = location, live.peerId == requested.peerId,
              item.message.id.peerId == requested.peerId, item.message.id.id == at else { return nil }
        return item
    }

    var coverKey: TideCoverKey? {
        guard mayReadLyrics, isExpanded, let key, key.media.id != 0 else { return nil }
        return TideCoverKey(namespace: key.media.namespace, id: key.media.id)
    }

    var coverStore: TideCoverStore {
        TideCoverStore(account: URL(fileURLWithPath: context.account.basePath, isDirectory: true))
    }

    func installAutomaticCover(_ cover: UIImage, revision: UUID, red: Bool) {
        guard coverKey != nil else { return }
        metadata.installedAutomatic(cover, revision: revision, red: red)
        artwork.set(nil)
        image = cover
        changed?()
    }

    func reloadCover(_ stamp: Int) {
        guard version == stamp, isExpanded, mayReadLyrics else { return }
        metadata.reloadChoice()
        image = nil
        refreshArtwork()
        changed?()
    }

    func setPreviewing(_ value: Bool) {
        guard previewing != value else { return }
        previewing = value
        defer { publishMusic() }
        if !isExpanded {
            if !value { metadata.suspend() }
            refreshArtwork()
        }
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        defer { publishMusic() }
        if !expanded {
            routePositionChanged = nil
            pauseWork()
        }
        refreshArtwork()
        if expanded, let item = state?.item as? MessageMediaPlaylistItem, let file = fileForQueue(item) {
            openLyricsIfAllowed(file)
        }
    }

    private func refreshArtwork() {
        artworkEpoch &+= 1
        let token = artworkEpoch
        artwork.set(nil)
        guard presentsMusic, mayReadLyrics,
              let item = state?.item as? MessageMediaPlaylistItem, let file = fileForQueue(item) else {
            image = nil
            return
        }
        let small = !isExpanded
        if metadata.usingOriginal && image != nil && thumbnail == small { return }
        thumbnail = small
        if metadata.hints == TideSearchHints() {
            metadata.configure(filename: fileTitle, title: title, artist: artist)
        }
        let stamp = version
        metadata.read(file.media, context: context, thumbnail: small, fallback: { [weak self] in
            guard let self, self.artworkEpoch == token, self.version == stamp, self.presentsMusic,
                  self.mayReadLyrics, !self.metadata.usingOriginal else { return }
            // The compact player may use Telegram previews, never an
            // automatic catalog search or another full-size artwork request.
            let signal = TideArtwork.images(engine: self.context.engine, item: item, file: file, thumbnail: small, allowAlbum: !small)
            self.artwork.set((signal |> deliverOnMainQueue).startStrict(next: { [weak self] image in
                guard let self, self.artworkEpoch == token, self.version == stamp, self.presentsMusic,
                      self.mayReadLyrics, !self.metadata.usingOriginal, !self.metadata.hasAutomaticImage,
                      let image, image !== self.image else { return }
                self.image = image
                self.changed?()
            }))
        }, completion: { [weak self] tags, cover in
            guard let self, self.artworkEpoch == token, self.version == stamp, self.presentsMusic,
                  self.mayReadLyrics, UIApplication.shared.applicationState == .active else { return }
            if let cover {
                if self.metadata.coverOrigin != .manual && !self.metadata.hasAutomaticImage {
                    self.metadata.didInstallOriginal()
                }
                self.artwork.set(nil)
                self.image = cover
            }
            if tags.title != nil || tags.artist != nil || tags.isrc != nil {
                let fields = self.musicalFields(tags.title, tags.artist)
                let local = TideEmbeddedTags(title: fields.title.isEmpty ? nil : fields.title,
                                             artist: fields.artist.isEmpty ? nil : fields.artist, isrc: tags.isrc)
                self.metadata.configure(filename: self.fileTitle, title: self.title, artist: self.artist, tags: local)
                if let current = self.desk.track { self.desk.updateHints(self.metadata.hints, for: current) }
            }
            self.changed?()
        })
    }

    // A valid playback source alone never grants access to lyrics, artwork
    // or export. Profile rows are local synthetic messages, not Postbox IDs.
    private static func musicFile(_ item: MessageMediaPlaylistItem) -> FileMediaReference? {
        guard item.message.id.peerId.namespace != Namespaces.Peer.SecretChat,
              !item.message.isCopyProtected(), item.message.minAutoremoveOrClearTimeout == nil,
              !item.message.attributes.contains(where: {
                  $0 is EphemeralMessageAttribute || ($0 as? RestrictedContentMessageAttribute)?.rules.isEmpty == false
              }),
              // Poll attachments lose their nested timer during API conversion.
              // Only ordinary documents with verifiable access may enter Tide.
              !item.message.effectiveMedia.contains(where: {
                  $0 is TelegramMediaPaidContent || $0 is TelegramMediaExpiredContent || ($0 as? TelegramMediaPoll)?.attachedMedia != nil
              }),
              let data = item.playbackData, case .music = data.type,
              case let .telegramFile(file, false, false) = data.source else { return nil }
        if item.isSavedMusic {
            guard item.message.id.namespace == Namespaces.Message.Local,
                  item.message.id.peerId.namespace == Namespaces.Peer.CloudUser,
                  item.message.id.id == Int32(UInt32(clamping: file.media.fileId.id % Int64(Int32.max))),
                  case .savedMusic = file else { return nil }
        }
        return file
    }

    // arePlaylistItemsEqual compares the expiring fileReference as well.
    // Keep its stable ID and display comparisons, and both access checks.
    static func renewedReference(_ current: MessageMediaPlaylistItem, _ candidate: MessageMediaPlaylistItem) -> Bool {
        guard current.stableId == candidate.stableId, current.isSavedMusic == candidate.isSavedMusic,
              current.displayData == candidate.displayData, let a = musicFile(current), let b = musicFile(candidate),
              !a.media.isEqual(to: b.media) else { return false }
        return sameDocument(a.media, b.media)
    }

    // Telegram can renew the opaque fileReference on an otherwise unchanged
    // cloud document. Its resource equality includes that expiring token.
    // Normalize only this field. Do not ignore a changed hash, attributes,
    // artwork, size, resource, document ID, or any protection flags.
    static func sameDocument(_ live: TelegramMediaFile, _ selected: TelegramMediaFile) -> Bool {
        guard live.fileId == selected.fileId, live.resource.id == selected.resource.id else { return false }
        if live.isEqual(to: selected) { return true }
        guard let a = live.resource as? CloudDocumentMediaResource,
              let b = selected.resource as? CloudDocumentMediaResource,
              a.fileReference != b.fileReference, a.fileId == b.fileId, a.fileId == live.fileId.id,
              a.datacenterId == b.datacenterId, a.accessHash == b.accessHash,
              a.size == b.size, a.fileName == b.fileName else { return false }
        // The API repeats the document token on each size of its cover.
        // Match every size independently before comparing the rest of the
        // file. The broader file-level semantic equality ignores attributes.
        guard live.previewRepresentations.count == selected.previewRepresentations.count else { return false }
        for (lhs, rhs) in zip(live.previewRepresentations, selected.previewRepresentations) where lhs != rhs {
            guard lhs.isSemanticallyEqual(to: rhs),
                  let x = lhs.resource as? CloudDocumentSizeMediaResource,
                  let y = rhs.resource as? CloudDocumentSizeMediaResource,
                  x.documentId == a.fileId, y.documentId == b.fileId,
                  x.accessHash == a.accessHash, y.accessHash == b.accessHash,
                  x.fileReference == a.fileReference, y.fileReference == b.fileReference else { return false }
        }
        return live.withUpdatedResource(b)
            .withUpdatedPreviewRepresentations(selected.previewRepresentations)
            .isEqual(to: selected)
    }

    static func localFile(_ item: MessageMediaPlaylistItem) -> FileMediaReference? {
        item.isSavedMusic ? nil : musicFile(item)
    }

    // Queue membership and row labels follow the live, verified list even
    // beneath AirPlay. Downloads, lyrics and actions still require activity.
    func acceptsProfileMessage(_ message: EngineRawMessage) -> Bool {
        guard mayPresentMusic, isProfileMusic, let current = state?.item as? MessageMediaPlaylistItem,
              message.id.peerId == current.message.id.peerId,
              let file = Self.musicFile(MessageMediaPlaylistItem(message: message, isSavedMusic: true)),
              let listed = profileFiles[file.media.fileId] else { return false }
        return Self.sameDocument(listed, file.media)
    }

    func fileForQueue(_ item: MessageMediaPlaylistItem) -> FileMediaReference? {
        guard mayPresentMusic, item.isSavedMusic == isProfileMusic else { return nil }
        if item.isSavedMusic, !acceptsProfileMessage(item.message) { return nil }
        return Self.musicFile(item)
    }

    // A single Postbox transaction supplies the peer, both user flags and the
    // current message. A cached playlist file alone is never search authority.
    static func accessFor(_ item: MessageMediaPlaylistItem, snapshot: JerkgramTideSnapshot) -> TideAccess {
        let id = item.message.id
        guard let original = localFile(item) else { return .blocked }
        guard let entry = snapshot.entry(id) else { return .unknown }
        let peer = entry.peer
        let current = entry.message
        let live = MessageMediaPlaylistItem(message: current, isSavedMusic: false)
        guard let file = localFile(live), Self.sameDocument(file.media, original.media) else { return .blocked }
        if peer is TelegramUser {
            let flags = entry.user?.flags
            return .user(peerProtected: flags?.contains(.copyProtectionEnabled),
                         myProtection: flags?.contains(.myCopyProtectionEnabled))
        } else if let group = peer as? TelegramGroup {
            return group.flags.contains(.copyProtectionEnabled) ? .blocked : .allowed
        } else if let channel = peer as? TelegramChannel {
            return channel.flags.contains(.copyProtectionEnabled) ? .blocked : .allowed
        }
        return .unknown
    }

    private func observeProtection(_ item: MessageMediaPlaylistItem, file: FileMediaReference) {
        accessGrace = nil
        cancelRouteRefresh()
        retryRouteAfter = nil
        let ids: Set<EngineMessage.Id> = [item.message.id]
        awaitingRoute = true
        let stamp = watch
        if item.isSavedMusic {
            guard let location = playback?.playlistLocation as? PeerMessagesPlaylistLocation,
                  case let .savedMusic(list, _, _) = location, list.peerId == item.message.id.peerId else {
                receiveProtection(.blocked, stamp: stamp, file: file)
                return
            }
            // The profile playlist manufactures Local messages. Verify the
            // complete file against this account's live list, never a modulo ID.
            let user = context.engine.messages.jerkgramTideProfileUser(list.peerId)
            protection.set((combineLatest(list.state, user) |> deliverOnMainQueue).startStrict(next: { [weak self] value, data in
                guard let self, self.watch == stamp, self.active else { return }
                let index = Dictionary(grouping: value.files, by: { UInt32(clamping: $0.fileId.id % Int64(Int32.max)) })
                self.profileFiles.removeAll(keepingCapacity: true)
                for group in index.values where group.count == 1 {
                    self.profileFiles[group[0].fileId] = group[0]
                }
                let flags = data?.flags
                let result: TideAccess
                if let listed = self.profileFiles[file.media.fileId], Self.sameDocument(listed, file.media) {
                    result = .user(peerProtected: flags?.contains(.copyProtectionEnabled),
                                   myProtection: flags?.contains(.myCopyProtectionEnabled))
                } else {
                    result = value.dataState == .loading ? .unknown : .blocked
                }
                self.receiveProtection(result, stamp: stamp, file: file)
            }))
            return
        }
        let live = context.engine.messages.jerkgramTideSnapshot(ids: ids)
        protection.set((live |> deliverOnMainQueue).startStrict(next: { [weak self] snapshot in
            self?.receiveProtection(Self.accessFor(item, snapshot: snapshot), stamp: stamp, file: file)
        }))
    }

    private func receiveProtection(_ next: TideAccess, stamp: Int, file: FileMediaReference, allowGrace: Bool = true) {
        guard active, foreground, watch == stamp else { return }
        if next != .unknown { cancelRouteRefresh() }
        let first = awaitingRoute
        awaitingRoute = false
        if next == .unknown && access == .allowed && allowGrace {
            // Preserve a transiently missing snapshot behind the loading gate.
            // Repeated unknown values must not extend the same deadline.
            guard accessGrace == nil else { return }
            let deadline = DispatchTime.now() + .milliseconds(750)
            accessGrace = deadline
            loading = true
            pauseWork()
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                guard let self, self.watch == stamp, self.accessGrace == deadline,
                      self.recheckingAccess else { return }
                self.receiveProtection(.unknown, stamp: stamp, file: file, allowGrace: false)
            }
            changed?()
            return
        }
        accessGrace = nil
        let returning = loading
        loading = false
        if access != next {
            access = next
            version &+= 1
            metadata.cancel()
            image = nil
            desk.reset()
            if next != .allowed { setReactive(false) }
        } else if !first && !returning {
            return
        }
        if !returning || image == nil || !mayReadLyrics || !metadata.usingOriginal || thumbnail == isExpanded { refreshArtwork() }
        openLyricsIfAllowed(file)
        changed?()
    }

    private func openLyricsIfAllowed(_ file: FileMediaReference) {
        guard isExpanded, mayReadLyrics,
              (1...3600).contains(clock.duration), file.media.fileId.id != 0 else { return }
        guard desk.track == nil || restartLyrics else { return }
        restartLyrics = false
        let item = TideTrack(namespace: file.media.fileId.namespace, id: file.media.fileId.id,
                             duration: clock.duration, query: TrackQuery.media(title, artist, clock.duration),
                             hints: metadata.hints)
        desk.open(item)
    }

    var clock: PlaybackClock {
        let s = state?.status
        return PlaybackClock(timestamp: s?.timestamp ?? 0, generation: s?.generationTimestamp ?? 0,
                             rate: s?.baseRate ?? 1, duration: s?.duration ?? 0, playing: s?.status == .playing)
    }

    var showsPause: Bool {
        guard let status = state?.status.status else { return false }
        if case let .buffering(_, whilePlaying, _, _) = status { return whilePlaying }
        return status == .playing
    }

    var score: Score? {
        if case let .timed(value)? = lyrics { return value }
        return nil
    }

    func attach() {
        guard !active else { return }
        active = true
        foreground = true
        TideProbe.lifecycle("Attached", session: profileID)
        awaitingRoute = true
        refreshRoute()
        observeTransport()
    }

    // A route picker can resign active without ever entering the background.
    // Keep observing the verified item, account, lock and access until then.
    func interruptPresentation() {
        guard active, foreground, !interrupted else { return }
        guard mayControlPlayback, !awaitingRoute, let state, controls(state) else {
            setForeground(false)
            return
        }
        interrupted = true
        pauseWork()
        changed?()
    }

    func setForeground(_ value: Bool) {
        guard active, foreground != value || interrupted else { return }
        if !value { routePositionChanged = nil }
        if interrupted {
            interrupted = false
            if value, mayControlPlayback, let state, controls(state) {
                refreshArtwork()
                if isExpanded, let item = state.item as? MessageMediaPlaylistItem, let file = fileForQueue(item) {
                    openLyricsIfAllowed(file)
                }
                changed?()
                return
            }
        }
        if foreground {
            foreground = false
            transportEpoch &+= 1
            transport.set(nil)
            cancelMissing()
            waitForTransport()
        }
        if value && active {
            foreground = true
            observeTransport()
        }
    }

    private func pauseWork() {
        setReactive(false)
        metadata.suspend()
        artworkEpoch &+= 1
        artwork.set(nil)
        if desk.suspendRequests() {
            restartLyrics = true
        }
    }

    private func waitForTransport() {
        guard !needsValidation else { return }
        needsValidation = true
        accessGrace = nil
        loading = true
        watch &+= 1
        cancelRouteRefresh()
        protection.set(nil)
        pauseWork()
        changed?()
    }

    private func cancelMissing() {
        missing?.cancel()
        missing = nil
    }

    private func observeTransport() {
        let shared = context.sharedContext
        transportEpoch &+= 1
        let generation = transportEpoch
        let stream = combineLatest(shared.mediaManager.globalMediaPlayerState,
                                   shared.appLockContext.isPasscodeLocked,
                                   TideHeader.musicOwner(in: presenter, source: context.account))
        transport.set((stream |> deliverOnMainQueue).startStrict(next: { [weak self] value in
            guard let self, self.active, self.foreground, self.transportEpoch == generation else { return }
            let (player, locked, owner) = value
            guard owner === self.context else {
                self.reset()
                self.changed?()
                return
            }
            if self.interrupted {
                guard !locked, let (account, playback, kind) = player, case let .state(current) = playback,
                      account === self.context.account, kind == self.transportKind,
                      let displayed = self.playback, displayed.playerIndex == current.playerIndex,
                      displayed.playlistId.isEqual(to: current.playlistId),
                      TideHeader.sameMusicItem(displayed.item, current.item) else {
                    self.setForeground(false)
                    return
                }
                self.playback = current
                self.routePositionChanged?()
                return
            }
            if locked {
                self.cancelMissing()
                self.waitForTransport()
                return
            }
            guard let (account, playback, kind) = player else {
                guard self.playback != nil || self.isExpanded else {
                    self.reset()
                    self.changed?()
                    return
                }
                self.waitForTransport()
                guard self.missing == nil else { return }
                let pending = DispatchWorkItem { [weak self] in
                    guard let self, self.active, self.foreground, self.transportEpoch == generation,
                          self.missing != nil, UIApplication.shared.applicationState == .active else { return }
                    self.reset()
                    self.changed?()
                }
                self.missing = pending
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(3), execute: pending)
                return
            }
            self.cancelMissing()
            guard account === self.context.account, kind == .music || kind == .file else {
                guard self.playback != nil || self.awaitingRoute || self.loading else { return }
                self.reset()
                self.changed?()
                return
            }
            switch playback {
            case let .state(item):
                self.transportKind = kind
                self.update(item)
            case .loading:
                self.waitForTransport()
            }
        }))
    }

    func detach() {
        guard active else { return }
        active = false
        TideProbe.lifecycle("Detached", session: profileID)
        isExpanded = false
        transport.set(nil)
        reset()
        changed?()
    }

    private func reset() {
        interrupted = false
        routePositionChanged = nil
        accessGrace = nil
        cancelRouteRefresh()
        retryRouteAfter = nil
        awaitingRoute = false
        loading = false
        needsValidation = false
        restartLyrics = false
        cancelMissing()
        metadata.cancel()
        profileFiles.removeAll()
        version &+= 1
        desk.reset()
        artworkEpoch &+= 1
        artwork.set(nil)
        fileTitle = ""
        setReactive(false)
        watch &+= 1
        protection.set(nil)
        access = .unknown
        playback = nil
        key = nil
        image = nil
        title = ""
        artist = ""
    }

    // Called only after checking message, media, resource and playlist ID.
    // The display link reads the fresh status below on every visual frame.
    private static func clockTick(_ old: SharedMediaPlayerItemPlaybackState,
                                  _ next: SharedMediaPlayerItemPlaybackState) -> Bool {
        old.status.status == .playing && next.status.status == .playing
            && old.status.seekId == next.status.seekId
            && old.status.baseRate == next.status.baseRate
            && old.status.duration == next.status.duration
            && old.playerIndex == next.playerIndex
            && old.order == next.order && old.looping == next.looping
            && old.playlistLocation.isEqual(to: next.playlistLocation)
    }

    private func update(_ next: SharedMediaPlayerItemPlaybackState) {
        guard TideHeader.supports(transportKind, item: next.item) else {
            guard playback != nil || awaitingRoute || loading else { return }
            reset()
            changed?()
            return
        }
        guard let item = next.item as? MessageMediaPlaylistItem, let file = Self.musicFile(item) else {
            // Inline audio and unverified documents never start metadata work.
            if let old = playback, key == nil, old.playerIndex == next.playerIndex,
               old.playlistId.isEqual(to: next.playlistId), TideHeader.sameMusicItem(old.item, next.item) {
                playback = next
                if !loading && Self.clockTick(old, next) { return }
                loading = false
                needsValidation = false
            } else {
                reset()
                playback = next
            }
            changed?()
            return
        }
        let newKey = Key(message: item.message.id, resource: AnyHashable(file.media.resource.id),
                         media: file.media.fileId)
        let oldItem = playback?.item as? MessageMediaPlaylistItem
        let sameTrack = key == newKey && oldItem?.isSavedMusic == item.isSavedMusic
            && playback?.playlistId.isEqual(to: next.playlistId) == true
            && playback?.item.id.isEqual(to: next.item.id) == true
            && (oldItem === item || oldItem.flatMap { Self.musicFile($0) }.map { Self.sameDocument($0.media, file.media) } == true)
        if !sameTrack {
            reset()
            playback = next
            key = newKey
            // No displayData fallback: it may be a sender's name or a filename.
            for attribute in file.media.attributes {
                if case let .Audio(false, _, name, performer, _) = attribute {
                    let fields = musicalFields(name, performer)
                    title = fields.title
                    artist = fields.artist
                    break
                }
            }
            // Keep the displayed fallback separate from explicit catalog fields.
            fileTitle = file.media.fileName ?? ""
            observeProtection(item, file: file)
        } else {
            let replaced = playback?.playerIndex != next.playerIndex
            if mayReadLyrics, !awaitingRoute, !needsValidation, !restartLyrics,
               let previous = playback, Self.clockTick(previous, next) {
                playback = next
                return
            }
            if state?.status.seekId != next.status.seekId || replaced { setReactive(false) }
            playback = next
            if needsValidation || replaced {
                watch &+= 1
                needsValidation = false
                loading = true
                observeProtection(item, file: file)
            }
        }
        openLyricsIfAllowed(file)
        if !clock.playing { setReactive(false) }
        changed?()
    }

    func controls(_ current: SharedMediaPlayerItemPlaybackState) -> Bool {
        context.sharedContext.mediaManager.isCurrentMusicItem(account: context.account, type: transportKind, state: current)
    }

    @discardableResult
    func send(_ command: SharedMediaPlayerControlAction, version expected: Int) -> Bool {
        guard mayControlPlayback, let state, version == expected, UIApplication.shared.applicationState == .active,
              controls(state) else { return false }
        let shared = context.sharedContext
        shared.mediaManager.playlistControl(command, type: transportKind)
        switch command {
        case let .setOrder(order):
            let _ = updateMusicPlaybackSettingsInteractively(accountManager: shared.accountManager) { $0.withUpdatedOrder(order) }.start()
        case let .setLooping(loop):
            let _ = updateMusicPlaybackSettingsInteractively(accountManager: shared.accountManager) { $0.withUpdatedLooping(loop) }.start()
        default: break
        }
        return true
    }

    func seek(_ value: Double, version expected: Int) -> Bool {
        guard value.isFinite, clock.duration.isFinite, clock.duration > 0 else { return false }
        return send(.seek(min(max(0, value), clock.duration)), version: expected)
    }

    func select(_ message: EngineRawMessage, version expected: Int) {
        guard mayReadLyrics, version == expected, let state, controls(state),
              let original = state.playlistLocation as? PeerMessagesPlaylistLocation,
              fileForQueue(MessageMediaPlaylistItem(message: message, isSavedMusic: isProfileMusic)) != nil,
              UIApplication.shared.applicationState == .active else { return }
        if (state.item as? MessageMediaPlaylistItem)?.message.id == message.id {
            send(.playback(.togglePlayPause), version: expected)
            return
        }
        let location: PeerMessagesPlaylistLocation
        switch original {
        case let .messages(chat, tag, _): location = .messages(chatLocation: chat, tagMask: tag, at: message.id)
        case let .savedMusic(list, _, reorder):
            guard acceptsProfileMessage(message), list.peerId == message.id.peerId else { return }
            location = .savedMusic(context: list, at: message.id.id, canReorder: reorder)
        case let .custom(messages, reorder, _, more, hidden):
            location = .custom(messages: messages, canReorder: reorder, at: message.id, loadMore: more, hidePanel: hidden)
        default: return
        }
        let playlist = PeerMessagesMediaPlaylist(context: context, location: location, chatLocationContextHolder: nil)
        context.sharedContext.mediaManager.setPlaylist((context, playlist), type: transportKind, control: .playback(.play))
    }

    func refreshRoute() { latency = AVAudioSession.sharedInstance().outputLatency }

    func audiblePosition(at time: Double) -> Double { clock.audiblePosition(at: time, latency: latency) }

    func setReactive(_ enabled: Bool) {
        let wanted = enabled && isExpanded && active && mayReadLyrics && clock.playing && state != nil
        guard subscribed != wanted else { return }
        subscribed = wanted
        if wanted { TideProbe.lifecycle("AudioStart", session: profileID) }
        else { TideProbe.lifecycle("AudioStop", session: profileID) }
        features.set(nil)
        analysis = nil
        motion = LabMotion()
        lastStep = nil
        guard wanted, let state else { return }
        refreshRoute()
        let sink = TideFieldAudio()
        analysis = sink
        let signal = context.sharedContext.mediaManager.filteredMusicPlayerAudioFeatures(
            accountId: context.account.id, playlistId: state.playlistId, itemId: state.item.id)
        // Each stream has its own sink. No late append can reach a newer
        // song, account or seek epoch, even after rapid stop/start cycles.
        features.set(signal.startStrict(next: sink.receiver))
    }

    func sample(at time: Double) -> LabMotion {
        guard subscribed else { return LabMotion() }
        let pulse = analysis?.sample(at: audiblePosition(at: time))
        motion.step(dt: time - (lastStep ?? time), bass: pulse?.bass ?? 0,
                    level: pulse?.energy ?? 0, beat: pulse?.beat ?? 0)
        lastStep = time
        return motion
    }

    deinit {
        routeRefresh?.dispose()
        protection.dispose()
        transport.dispose()
        artwork.dispose()
        features.dispose()
    }
}
