import Foundation
import UIKit
import AVFoundation
import Display
import Postbox
import TelegramCore
import AvatarNode
import AccountContext
import SwiftSignalKit
import TelegramPresentationData
import PhotoResources
import PeerInfoAvatarListNode
import WallpaperBackgroundNode
import Emoji


// Temporary P0 diagnostics: fixed counters, main-thread timings, lifecycle summaries.
// No timer, observer, extra renderer, per-frame logging or peer/resource identifiers.
final class JerkgramProfilePerformanceProbe {
    enum Stage: String, CaseIterable {
        case layout, data, background, transition, play, attach, detach, preferences, alpha
        case bgPreferences, bgResolve, bgApply, header, sections, panesAndTail, navigation, scrollHeader, scrollPanes
        case headerPhonePreference, headerAvatar, headerCover

        var settingsDetail: Bool {
            switch self {
            case .bgPreferences, .bgResolve, .bgApply, .header, .sections, .panesAndTail, .navigation, .scrollHeader, .scrollPanes: return true
            case .headerPhonePreference, .headerAvatar, .headerCover: return true
            default: return false
            }
        }
    }
    private struct Sample {
        var count = 0
        var maxMs = 0.0
        var slow = 0
    }
    private static var created = 0
    private static var destroyed = 0
    private static var liveInstances = 0
    private let instance: Int
    private var samples: [Stage: Sample] = [:]
    var context = "pending"
    var outputIdentity = "pending"
    var subscriptions = 0
    var disposals = 0
    var ready = 0
    var updateRequests = 0
    var ramHits = 0
    var readyMaxWallMs = 0.0

    init() {
        Self.created += 1
        Self.liveInstances += 1
        self.instance = Self.created
    }

    deinit {
        Self.destroyed += 1
        Self.liveInstances -= 1
    }

    func begin(_ stage: Stage) -> TimeInterval {
        guard JerkgramPerformanceDiagnostics.shared.isRecording else { return 0 }
        self.samples[stage, default: Sample()].count += 1
        return ProcessInfo.processInfo.systemUptime
    }

    func end(_ stage: Stage, _ started: TimeInterval) {
        guard started > 0 else { return }
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        var sample = self.samples[stage] ?? Sample()
        sample.maxMs = max(sample.maxMs, elapsed)
        if elapsed >= 16.7 { sample.slow += 1 }
        self.samples[stage] = sample
        // Settings-only detail keys keep both contexts plus workers under32.
        if !stage.settingsDetail || self.context == "settings" {
            JerkgramPerformanceDiagnostics.shared.measure(self.context + "." + stage.rawValue, milliseconds: elapsed, startedAt: started, owner: self.instance)
        }
    }

    func summary(_ boundary: String, sourceRetained: Bool, outputRetained: Bool) {
        guard JerkgramPerformanceDiagnostics.shared.isRecording else { return }
        JerkgramPerformanceDiagnostics.shared.record("profile id=\(self.instance) output=\(self.outputIdentity) context=\(self.context) \(boundary) live=\(Self.liveInstances) created=\(Self.created) destroyed=\(Self.destroyed) sub=\(self.subscriptions) dispose=\(self.disposals) ready=\(self.ready) readyWallMs=\(Int(self.readyMaxWallMs)) ram=\(self.ramHits) requests=\(self.updateRequests) sourceSlot=\(sourceRetained) outputSlot=\(outputRetained)")
        let timings = Stage.allCases.map { stage -> String in
            let sample = self.samples[stage] ?? Sample()
            return "\(stage.rawValue)=\(sample.count)/\(Int(sample.maxMs))/\(sample.slow)"
        }.joined(separator: " ")
        Logger.shared.log("JerkgramProfilePerf", "v1 id=\(self.instance) output=\(self.outputIdentity) context=\(self.context) boundary=\(boundary) created=\(Self.created) destroyed=\(Self.destroyed) live=\(Self.liveInstances) sub=\(self.subscriptions) dispose=\(self.disposals) ready=\(self.ready) readyWallMs=\(Int(self.readyMaxWallMs)) requests=\(self.updateRequests) ram=\(self.ramHits) sourceSlot=\(sourceRetained) outputSlot=\(outputRetained) count/maxMs/slow: \(timings)")
    }
}

enum GhostBaseProfileGlassRuntime {
    static func loadSettings() -> GhostBaseProfileBlurSettings? {
        return GhostBaseProfileBlurSettings.loadEnabled()
    }

    static func shouldBlendStockCover(
        settings: GhostBaseProfileBlurSettings?,
        peer: EnginePeer?,
        cachedData: EngineCachedPeerData?,
        presentationData: PresentationData,
        isSettings: Bool
    ) -> Bool {
        guard let settings else {
            return false
        }

        if !isSettings {
            if let cachedData = cachedData as? CachedUserData,
               cachedData.wallpaper != nil {
                return true
            }

            if let cachedData = cachedData as? CachedChannelData,
               cachedData.wallpaper != nil {
                return true
            }

        }

        guard let peer else {
            return false
        }

        if settings.avatarBlurInProfile,
           !peer.profileImageRepresentations.isEmpty {
            return true
        }

        if let status = peer.emojiStatus,
           case .starGift = status.content {
            return true
        }

        if peer.effectiveProfileColor != nil {
            return true
        }

        // Peers without a photo use Telegram's own placeholder palette.
        return true
    }
}

// The effect is owned by PeerInfoScreenNode and is optional by construction.
// With the main switch off this type is never instantiated, so there are no
// additional views, observers, signals, image work or palette work.
private final class GhostBaseProfileBackgroundCacheEntry: NSObject {
    let image: UIImage
    let tint: UIColor

    init(image: UIImage, tint: UIColor) {
        self.image = image
        self.tint = tint
    }
}

private enum GhostBaseProfileBackgroundSourceKind: Int {
    case personalWallpaper
    case premiumProfile
    case avatar
    case placeholder
    case telegramTheme
}

private struct GhostBaseProfileBackgroundStateKey: Equatable {
    let peerId: Int64?
    let kind: GhostBaseProfileBackgroundSourceKind
    let wallpaper: TelegramWallpaper?
    let avatarResourceId: String?
    let animatedIdentity: String?
    let premiumIdentity: String?
    let themeIdentity: ObjectIdentifier
    var expandedAvatarOwner: ObjectIdentifier? = nil
}

// Generic animated-media descriptor. Today it is fed by profile video;
// a future animated-wallpaper provider can feed the same renderer unchanged.
private struct GhostBaseAnimatedMediaSource {
    let identity: String
}

private final class GhostBaseProfileMirrorVideoView: UIView {
    override class var layerClass: AnyClass {
        return AVSampleBufferDisplayLayer.self
    }

    var videoLayer: AVSampleBufferDisplayLayer {
        return self.layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)

        self.isUserInteractionEnabled = false
        self.backgroundColor = .clear
        self.layer.isOpaque = false
        self.videoLayer.videoGravity = .resizeAspectFill
        self.isHidden = true
    }

    required init?(coder: NSCoder) {
        preconditionFailure("init(coder:) has not been implemented")
    }
}

private enum GhostBaseProfileBackgroundSource {
    case wallpaper(TelegramWallpaper, GhostBaseProfileBackgroundSourceKind)
    case premium(UIColor, UIColor, String)
    case avatar(EnginePeer, TelegramMediaImageRepresentation, String, GhostBaseAnimatedMediaSource?, PeerInfoAvatarListItemNode?)
    case placeholder(EnginePeer, UIColor, UIColor, String)
    case telegramTheme
}

// JG174 playback session begin
// One native decoder/timeline; visible descendants only own secondary outputs.
private final class JerkgramSettingsPlaybackSession {
    private final class WeakLayer {
        weak var value: AVSampleBufferDisplayLayer?
        init(_ value: AVSampleBufferDisplayLayer) { self.value = value }
    }
    private weak var candidate: UniversalVideoNode?
    private var retainedSource: UniversalVideoNode?
    private var layers: [UUID: WeakLayer] = [:]
    private var outputs: [UUID: Disposable] = [:]
    private var active = UIApplication.shared.applicationState == .active
    private var observers: [NSObjectProtocol] = []

    init() {
        for name in [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification] {
            self.observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: { [weak self] _ in
                guard let self else { return }
                self.active = name == UIApplication.didBecomeActiveNotification
                self.reconcile()
            }))
        }
    }

    deinit {
        for observer in self.observers { NotificationCenter.default.removeObserver(observer) }
        JerkgramWave1Instrumentation.add("activeVideoOutputLeases", -self.layers.count)
        self.detach()
    }

    func updateSource(_ source: UniversalVideoNode?) {
        // A disappearing avatar briefly reports nil. A visible child still owns
        // its original native player; only explicit invalidation may clear it.
        guard let source else { return }
        if self.candidate !== source {
            // Strong successor local protects its native player during release.
            let successor = source
            self.detach()
            self.candidate = successor
        }
        self.reconcile()
    }

    func invalidate() {
        self.detach()
        self.candidate = nil
    }

    func attach(_ layer: AVSampleBufferDisplayLayer) -> Disposable {
        let id = UUID()
        self.layers[id] = WeakLayer(layer)
        JerkgramWave1Instrumentation.add("activeVideoOutputLeases")
        self.reconcile()
        return ActionDisposable { [weak self] in
            guard let self else { return }
            self.outputs.removeValue(forKey: id)?.dispose()
            if self.layers.removeValue(forKey: id) != nil { JerkgramWave1Instrumentation.add("activeVideoOutputLeases", -1) }
            self.reconcile()
        }
    }

    private func detach(releaseSource: Bool = true) {
        for output in self.outputs.values { output.dispose() }
        self.outputs.removeAll()
        self.retainedSource?.setCanPlaybackWithoutHierarchy(false)
        if releaseSource { self.retainedSource = nil }
    }

    private func reconcile() {
        let previousLayerCount = self.layers.count
        self.layers = self.layers.filter { $0.value.value != nil }
        JerkgramWave1Instrumentation.add("activeVideoOutputLeases", self.layers.count - previousLayerCount)
        for id in Array(self.outputs.keys) where self.layers[id] == nil {
            self.outputs.removeValue(forKey: id)?.dispose()
        }
        guard !self.layers.isEmpty, let source = self.candidate else {
            self.detach()
            return
        }
        // Keep the visible page's lease through app suspension so it can resume
        // after its original avatar node has left the hierarchy. No decoding.
        guard self.active else {
            self.detach(releaseSource: false)
            return
        }
        if self.retainedSource == nil { self.retainedSource = source }
        if self.outputs.isEmpty {
            source.setCanPlaybackWithoutHierarchy(true)
            source.play()
        }
        for (id, layer) in self.layers where self.outputs[id] == nil {
            if let layer = layer.value {
                self.outputs[id] = source.registerSecondaryVideoLayer(layer)
            }
        }
    }
}
// JG174 playback session end

private final class JerkgramChatWallpaperView: UIView {
    private var node: WallpaperBackgroundNode?
    private var wallpaper: TelegramWallpaper?

    var rendererReady: Signal<Bool, NoError>? {
        return self.node?.isReady
    }

    func update(context: AccountContext, wallpaper: TelegramWallpaper?) {
        guard self.wallpaper != wallpaper else { return }
        self.wallpaper = wallpaper
        self.node?.view.removeFromSuperview()
        self.node = nil
        guard let wallpaper else { return }
        let node = createWallpaperBackgroundNode(context: context, forChatDisplay: false)
        self.node = node
        node.view.isUserInteractionEnabled = false
        self.addSubview(node.view)
        // The profile's material owns the blur. Keep the wallpaper value
        // used by chat, and its pattern and intensity, intact.
        let profileWallpaper: TelegramWallpaper
        if var settings = wallpaper.settings, settings.blur, !wallpaper.isPattern {
            settings.blur = false
            profileWallpaper = wallpaper.withUpdatedSettings(settings)
        } else {
            profileWallpaper = wallpaper
        }
        node.update(wallpaper: profileWallpaper, animated: false)
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let node = self.node, !self.bounds.isEmpty else { return }
        node.frame = self.bounds
        node.updateLayout(size: self.bounds.size, displayMode: .aspectFill, transition: .immediate)
    }
}

private final class JerkgramSettingsBackdropView: UIView {
    let imageView = UIImageView()
    let chatWallpaperView = JerkgramChatWallpaperView()
    let mirrorVideoView = GhostBaseProfileMirrorVideoView(frame: .zero)
    private let blurView = UIVisualEffectView(effect: nil)
    private var blurEffect: UIBlurEffect?
    let tintView = UIView()
    private var playbackSession: JerkgramSettingsPlaybackSession?
    private var playbackDisposable: Disposable?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isUserInteractionEnabled = false
        self.clipsToBounds = true
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.imageView.contentMode = .scaleAspectFill
        self.imageView.clipsToBounds = true
        self.addSubview(self.imageView)
        self.addSubview(self.chatWallpaperView)
        self.addSubview(self.mirrorVideoView)
        self.addSubview(self.blurView)
        self.addSubview(self.tintView)
    }

    required init?(coder: NSCoder) { preconditionFailure("init(coder:) has not been implemented") }

    deinit { self.playbackDisposable?.dispose() }

    func setBlurEffect(_ effect: UIBlurEffect?) {
        guard self.blurEffect !== effect else { return }
        self.blurEffect = effect
        self.blurView.effect = effect
    }

    func setPlaybackSession(_ session: JerkgramSettingsPlaybackSession?) {
        guard self.playbackSession !== session else { return }
        // Register successor output before releasing predecessor. A shared native
        // source therefore never loses its final lease during replacement.
        let successor = self.window != nil ? session?.attach(self.mirrorVideoView.videoLayer) : nil
        let predecessor = self.playbackDisposable
        self.playbackSession = session
        self.playbackDisposable = successor
        predecessor?.dispose()
        if session == nil { self.mirrorVideoView.videoLayer.flushAndRemoveImage() }
        self.updatePlaybackVisibility()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.updatePlaybackVisibility()
    }

    private func updatePlaybackVisibility() {
        if self.window != nil, let session = self.playbackSession {
            if self.playbackDisposable == nil {
                self.playbackDisposable = session.attach(self.mirrorVideoView.videoLayer)
            }
            self.mirrorVideoView.isHidden = false
        } else {
            self.playbackDisposable?.dispose()
            self.playbackDisposable = nil
            self.mirrorVideoView.isHidden = true
            self.mirrorVideoView.videoLayer.flushAndRemoveImage()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.imageView.frame = self.bounds
        self.chatWallpaperView.frame = self.bounds
        self.mirrorVideoView.frame = self.bounds
        self.blurView.frame = self.bounds
        self.tintView.frame = self.bounds
    }
}

final class GhostBaseProfileBackgroundView: UIView {
    private static let visualSettingsDidChange =
        Notification.Name(
            "jerkgram.ProfileVisualSettingsDidChange.V11M"
        )
    private static let imageCache: NSCache<NSString, GhostBaseProfileBackgroundCacheEntry> = {
        let cache = NSCache<NSString, GhostBaseProfileBackgroundCacheEntry>()
        cache.countLimit = 64
        return cache
    }()

    // A bounded persistent cache for the already-decoded 360px avatar
    // presentation. This is intentionally NOT a raw MediaBox decoder.
    private static let ghostBaseAvatarDiskCacheLock = NSLock()
    private static let ghostBaseAvatarDiskCacheLimit = 48

    private static func ghostBaseAvatarDiskCacheRoot() -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        return caches.appendingPathComponent(
            "GhostBaseProfileAvatarBackgrounds",
            isDirectory: true
        )
    }

    private static func ghostBaseSafeCacheComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-_.")
        )
        return value.components(separatedBy: allowed.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
    }

    private static func ghostBaseAvatarDiskCacheURL(
        identity: String
    ) -> URL? {
        guard let root = self.ghostBaseAvatarDiskCacheRoot() else {
            return nil
        }
        let name = self.ghostBaseSafeCacheComponent(identity)
        guard !name.isEmpty else {
            return nil
        }
        return root.appendingPathComponent(name + ".jpg")
    }

    private static func ghostBaseLoadAvatarDiskCache(
        identity: String
    ) -> UIImage? {
        let perfStart = JerkgramPerformanceDiagnostics.shared.isRecording ? ProcessInfo.processInfo.systemUptime : nil
        defer { if let perfStart { JerkgramPerformanceDiagnostics.shared.measure((Thread.isMainThread ? "main." : "worker.") + "avatarDiskLoad", milliseconds: (ProcessInfo.processInfo.systemUptime - perfStart) * 1000.0) } }
        self.ghostBaseAvatarDiskCacheLock.lock()
        defer { self.ghostBaseAvatarDiskCacheLock.unlock() }

        guard let url = self.ghostBaseAvatarDiskCacheURL(identity: identity),
              FileManager.default.fileExists(atPath: url.path),
              let image = UIImage(contentsOfFile: url.path) else {
            return nil
        }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
        return image
    }

    private static func ghostBaseStoreAvatarDiskCache(
        _ image: UIImage,
        identity: String
    ) {
        let perfStart = JerkgramPerformanceDiagnostics.shared.isRecording ? ProcessInfo.processInfo.systemUptime : nil
        defer { if let perfStart { JerkgramPerformanceDiagnostics.shared.measure((Thread.isMainThread ? "main." : "worker.") + "avatarDiskStore", milliseconds: (ProcessInfo.processInfo.systemUptime - perfStart) * 1000.0) } }
        guard let url = self.ghostBaseAvatarDiskCacheURL(identity: identity) else {
            return
        }

        self.ghostBaseAvatarDiskCacheLock.lock()
        // This identity includes the immutable resource id and final-v2 cache namespace.
        // Only an image-readable, equally sized final entry may suppress a write; missing or
        // corrupt files must still be repaired. Keep the existing LRU access timestamp.
        let alreadyCached = self.ghostBaseTouchMatchingAvatarDiskCache(url: url, image: image)
        self.ghostBaseAvatarDiskCacheLock.unlock()
        if alreadyCached {
            return
        }
        // JPEG encoding must stay outside the lock also used by main-thread cache loads.
        guard let data = image.jpegData(compressionQuality: 0.88) else {
            return
        }
        self.ghostBaseAvatarDiskCacheLock.lock()
        defer { self.ghostBaseAvatarDiskCacheLock.unlock() }
        // Another final emission may have filled the same identity while we encoded.
        if self.ghostBaseTouchMatchingAvatarDiskCache(url: url, image: image) {
            return
        }
        let fm = FileManager.default
        try? fm.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)

        guard let root = self.ghostBaseAvatarDiskCacheRoot(),
              let urls = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ),
              urls.count > self.ghostBaseAvatarDiskCacheLimit else {
            return
        }

        let sorted = urls.map { url in
            let date = (try? url.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantPast
            return (url: url, date: date)
        }.sorted { lhs, rhs in
            return lhs.date < rhs.date
        }

        for old in sorted.prefix(
            max(0, sorted.count - self.ghostBaseAvatarDiskCacheLimit)
        ) {
            try? fm.removeItem(at: old.url)
        }
    }

    // Caller owns ghostBaseAvatarDiskCacheLock.
    private static func ghostBaseTouchMatchingAvatarDiskCache(url: URL, image: UIImage) -> Bool {
        guard let cached = UIImage(contentsOfFile: url.path),
              cached.cgImage != nil, image.cgImage != nil,
              cached.cgImage?.width == image.cgImage?.width,
              cached.cgImage?.height == image.cgImage?.height else {
            return false
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return true
    }

    //
    // Actual image resources remain owned/cached by Telegram MediaBox.
    // Only sampled tone is persisted by source identity.
    private static let persistentToneKey =
        "jerkgram.ProfileVisualTone.V11K"

    private static let persistentToneOrderKey =
        "jerkgram.ProfileVisualToneOrder.V11K"

    private static let persistentToneLock =
        NSLock()

    private static let maximumPersistentTones =
        96

    private static func persistentTint(
        identity: String
    ) -> UIColor? {
        self.persistentToneLock.lock()

        defer {
            self.persistentToneLock.unlock()
        }

        let defaults =
            UserDefaults.standard

        guard
            let values =
                defaults.object(
                    forKey:
                        self.persistentToneKey
                )
                as? [String: String],
            let encoded =
                values[identity]
        else {
            return nil
        }

        let parts =
            encoded.split(
                separator: ","
            )

        guard
            parts.count == 3,
            let red =
                Double(parts[0]),
            let green =
                Double(parts[1]),
            let blue =
                Double(parts[2])
        else {
            return nil
        }

        return UIColor(
            red: CGFloat(red),
            green: CGFloat(green),
            blue: CGFloat(blue),
            alpha: 1.0
        )
    }

    private static func storePersistentTint(
        _ color: UIColor,
        identity: String
    ) {
        var red: CGFloat = 0.0
        var green: CGFloat = 0.0
        var blue: CGFloat = 0.0
        var alpha: CGFloat = 0.0

        guard color.getRed(
            &red,
            green: &green,
            blue: &blue,
            alpha: &alpha
        ) else {
            return
        }

        self.persistentToneLock.lock()

        defer {
            self.persistentToneLock.unlock()
        }

        let defaults =
            UserDefaults.standard

        var values =
            defaults.object(
                forKey:
                    self.persistentToneKey
            )
            as? [String: String]
            ?? [:]

        var order =
            defaults.stringArray(
                forKey:
                    self.persistentToneOrderKey
            )
            ?? []

        values[identity] =
            "\(Double(red)),\(Double(green)),\(Double(blue))"

        order.removeAll(
            where: {
                $0 == identity
            }
        )

        order.append(
            identity
        )

        while order.count
            > self.maximumPersistentTones {

            let removed =
                order.removeFirst()

            values.removeValue(
                forKey: removed
            )
        }

        defaults.set(
            values,
            forKey:
                self.persistentToneKey
        )

        defaults.set(
            order,
            forKey:
                self.persistentToneOrderKey
        )
    }

    private let context: AccountContext
    private var settings: GhostBaseProfileBlurSettings
    private var visualSettingsObserver: NSObjectProtocol?

    // Exactly one reusable image view, one persistent visual-effect view and
    // one independent tint/dimming view. They are created once in init().
    private let settingsBackdrops = NSHashTable<JerkgramSettingsBackdropView>.weakObjects()
    private weak var settingsPlaybackSession: JerkgramSettingsPlaybackSession?

    func makeSettingsBackdropView(existing: UIView? = nil) -> UIView? {
        // Register the retained material before asynchronous source readiness.
        // Source completion updates this weak-set member in place.
        guard !self.bounds.isEmpty else { return nil }
        let backdrop = (existing as? JerkgramSettingsBackdropView) ?? JerkgramSettingsBackdropView(frame: self.bounds)
        self.settingsBackdrops.add(backdrop)
        self.updateSettingsBackdrop(backdrop)
        return backdrop
    }

    private func updateSettingsBackdrop(_ backdrop: JerkgramSettingsBackdropView) {
        backdrop.setBlurEffect(self.materialEffect)
        backdrop.backgroundColor = self.backgroundColor
        backdrop.imageView.image = self.imageView.image
        backdrop.chatWallpaperView.update(context: self.context, wallpaper: self.renderedChatWallpaper)
        backdrop.tintView.backgroundColor = self.tintView.backgroundColor
        backdrop.tintView.alpha = self.tintView.alpha
        let session: JerkgramSettingsPlaybackSession?
        if self.settings.animatedBackgroundEnabled, GhostBaseGlassStyle.allowsVideo, self.desiredVideoIdentity != nil {
            session = self.settingsPlaybackSession ?? JerkgramSettingsPlaybackSession()
            self.settingsPlaybackSession = session
            session?.updateSource(self.lastAvatarVideoNode)
        } else {
            session = nil
        }
        backdrop.setPlaybackSession(session)
    }

    private func updateSettingsBackdrops() {
        for backdrop in self.settingsBackdrops.allObjects { self.updateSettingsBackdrop(backdrop) }
    }

    private let imageView: UIImageView
    private let chatWallpaperView = JerkgramChatWallpaperView()
    private var renderedChatWallpaper: TelegramWallpaper?
    private var pendingWallpaperSurfaceDiagnostic: String?
    private var wallpaperReadyDiagnosticDisposable: Disposable?

    private func setChatWallpaper(_ wallpaper: TelegramWallpaper?) {
        let previousWallpaper = self.renderedChatWallpaper
        self.renderedChatWallpaper = wallpaper
        self.chatWallpaperView.update(context: self.context, wallpaper: wallpaper)
        guard previousWallpaper != wallpaper else { return }
        self.wallpaperReadyDiagnosticDisposable?.dispose()
        self.wallpaperReadyDiagnosticDisposable = nil
        self.pendingWallpaperSurfaceDiagnostic = nil
        guard let wallpaper, JerkgramPerformanceDiagnostics.shared.isRecording else { return }
        self.pendingWallpaperSurfaceDiagnostic = "mounted"
        self.setNeedsLayout()
        guard let ready = self.chatWallpaperView.rendererReady else { return }
        self.wallpaperReadyDiagnosticDisposable = (ready |> filter { $0 } |> take(1) |> deliverOnMainQueue).start(next: { [weak self] _ in
            guard let self, self.renderedChatWallpaper == wallpaper, JerkgramPerformanceDiagnostics.shared.isRecording else { return }
            self.pendingWallpaperSurfaceDiagnostic = "ready"
            self.setNeedsLayout()
        })
    }

    private func recordWallpaperSurfaces() {
        guard let phase = self.pendingWallpaperSurfaceDiagnostic, !self.bounds.isEmpty else { return }
        self.pendingWallpaperSurfaceDiagnostic = nil
        let diagnostics = JerkgramPerformanceDiagnostics.shared
        guard diagnostics.isRecording, let wallpaper = self.renderedChatWallpaper else { return }

        let source: String
        switch wallpaper {
        case .image: source = "image"
        case .file: source = wallpaper.isPattern ? "pattern" : "file"
        case .color: source = "color"
        case .gradient: source = "gradient"
        case .builtin: source = "builtin"
        case .emoticon: source = "emoticon"
        }

        func layerDescription(_ layer: CALayer) -> String {
            return "\(type(of: layer)) alpha=\(layer.opacity)/\(layer.presentation()?.opacity ?? layer.opacity) fill=\(layer.backgroundColor?.alpha ?? 0) opaque=\(layer.isOpaque) hidden=\(layer.isHidden) size=\(layer.bounds.size)"
        }

        let rendererLayer = self.chatWallpaperView.subviews.first?.layer
        let renderLayers = (rendererLayer?.sublayers ?? []).prefix(8).map { layerDescription($0) }.joined(separator: " / ")
        let parent = self.superview.map { layerDescription($0.layer) } ?? "none"
        diagnostics.record("wallpaperSurface phase=\(phase) source=\(source) scene=\(layerDescription(self.layer)) renderer=\(rendererLayer.map(layerDescription) ?? "none") tint=\(layerDescription(self.tintView.layer)) materialActive=\(self.blurView.effect != nil) parent=\(parent) layers=\(renderLayers)")
    }

    private let blurView: UIVisualEffectView
    private var materialStyle: UIBlurEffect.Style?
    private var materialEffect: UIBlurEffect?

    private func setMaterialStyle(_ style: UIBlurEffect.Style?) {
        guard self.materialStyle != style else { return }
        self.materialStyle = style
        self.materialEffect = style.map { UIBlurEffect(style: $0) }
        self.blurView.effect = self.materialEffect
        if style != nil { JerkgramWave1Instrumentation.add("materialEffectCreations") }
        self.recordMaterialState("effectChanged")
    }

    private func recordMaterialState(_ phase: String) {
        let diagnostics = JerkgramPerformanceDiagnostics.shared
        guard diagnostics.isRecording else { return }
        let fadedView = sequence(first: self.blurView as UIView, next: { $0.superview }).first {
            ($0.layer.presentation()?.opacity ?? $0.layer.opacity) < 1.0
        }
        let fadedViewType = fadedView.map { String(describing: type(of: $0)) } ?? "none"
        diagnostics.record("profileBackdropMaterial phase=\(phase) screen=\(self.performanceProbe.context) effect=\(self.materialStyle?.rawValue ?? -1) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) reduceTransparency=\(UIAccessibility.isReduceTransparencyEnabled) fadedView=\(fadedViewType)")
    }
    private let tintView: UIView

    // One native Telegram decoder/timeline owns playback.
    // The fullscreen backdrop is a secondary render output.
    private var mirrorVideoView: GhostBaseProfileMirrorVideoView?
    private var desiredVideoIdentity: String?
    private var secondaryVideoDisposable: Disposable?
    private weak var lastAvatarVideoNode: UniversalVideoNode?
    private weak var attachedAvatarVideoNode: UniversalVideoNode?
    private var videoOutputUpdatePending = false


    private let sourceDisposable = MetaDisposable()
    let performanceProbe = JerkgramProfilePerformanceProbe()
    private var sourceSubscriptionRetained = false
    private var sourceSubscribedAt: TimeInterval?
    private var isSceneActive = false
    private var isControllerVisible = false
    private var isApplicationActive = UIApplication.shared.applicationState == .active
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var replayVisibleSettingsSource: (() -> Void)?
    private var currentStateKey: GhostBaseProfileBackgroundStateKey?
    private var expandedAvatarGeneration: UInt64 = 0
    private var currentLoadKey: String?

    private(set) var usesCustomBackground = false
    var requestUpdate: (() -> Void)?

    init(context: AccountContext, settings: GhostBaseProfileBlurSettings) {
        self.context = context
        self.settings = settings

        self.imageView = UIImageView()
        self.imageView.contentMode = .scaleAspectFill
        self.imageView.clipsToBounds = true

        self.blurView = UIVisualEffectView(effect: nil)
        self.blurView.isUserInteractionEnabled = false

        self.tintView = UIView()
        self.tintView.isUserInteractionEnabled = false

        super.init(frame: .zero)

        self.isHidden = true
        self.clipsToBounds = true
        self.isUserInteractionEnabled = false
        self.addSubview(self.imageView)
        self.addSubview(self.chatWallpaperView)
        self.addSubview(self.blurView)
        self.addSubview(self.tintView)

        self.visualSettingsObserver =
            NotificationCenter.default.addObserver(
                forName:
                    GhostBaseGlassStyle.settingsStyleDidChange,
                object: nil,
                queue: .main,
                using: { [weak self] _ in
                    guard let self else { return }
                    self.currentStateKey = nil
                    // Updating retained descendants is cheap; root layout remains
                    // deferred while hidden, through refreshLiveSettings's gate.
                    self.refreshLiveSettings()
                }
            )
        for name in [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification] {
            self.lifecycleObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main,
                using: { [weak self] _ in
                    guard let self else { return }
                    self.isApplicationActive = name == UIApplication.didBecomeActiveNotification
                    GhostBaseGlassStyle.invalidateVisualEnvironment()
                    self.setSceneActive(self.isControllerVisible)
                    if self.isApplicationActive, self.window != nil {
                        self.recordMaterialState("foreground")
                    }
                }
            ))
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure("init(coder:) has not been implemented")
    }

    deinit {
        for observer in self.lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let visualSettingsObserver =
            self.visualSettingsObserver {

            NotificationCenter.default.removeObserver(
                visualSettingsObserver
            )
        }

        self.secondaryVideoDisposable?.dispose()
        self.secondaryVideoDisposable = nil
        self.setSourceSubscription(nil)
        self.sourceDisposable.dispose()
        self.wallpaperReadyDiagnosticDisposable?.dispose()
        self.performanceProbe.summary("deinit", sourceRetained: self.sourceSubscriptionRetained, outputRetained: self.secondaryVideoDisposable != nil)
    }

    func beginPerformanceSpan(_ stage: JerkgramProfilePerformanceProbe.Stage) -> TimeInterval {
        return self.performanceProbe.begin(stage)
    }

    func endPerformanceSpan(_ stage: JerkgramProfilePerformanceProbe.Stage, _ started: TimeInterval) {
        self.performanceProbe.end(stage, started)
    }

    private func setSourceSubscription(_ value: Disposable?) {
        if self.sourceSubscriptionRetained { self.performanceProbe.disposals += 1 }
        self.sourceDisposable.set(value)
        self.sourceSubscriptionRetained = value != nil
        self.sourceSubscribedAt = value == nil ? nil : ProcessInfo.processInfo.systemUptime
        if value != nil { self.performanceProbe.subscriptions += 1 }
    }

    private func recordSourceReady() {
        self.performanceProbe.ready += 1
        if let started = self.sourceSubscribedAt {
            JerkgramPerformanceDiagnostics.shared.measure(self.performanceProbe.context + ".sourceReadyWall", milliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000.0)
            self.performanceProbe.readyMaxWallMs = max(self.performanceProbe.readyMaxWallMs, (ProcessInfo.processInfo.systemUptime - started) * 1000.0)
            self.sourceSubscribedAt = nil
        }
    }

    private func requestSceneUpdate() {
        self.performanceProbe.updateRequests += 1
        self.requestUpdate?()
    }

    private func tearDownForDisabledSettings() {
        self.setSourceSubscription(nil)

        self.currentLoadKey = nil
        self.currentStateKey = nil

        self.clearAnimatedMedia()

        self.imageView.image = nil
        self.setChatWallpaper(nil)
        self.setMaterialStyle(nil)

        self.tintView.backgroundColor =
            .clear

        self.backgroundColor = .clear

        self.usesCustomBackground =
            false

        self.isHidden = true
        self.updateSettingsBackdrops()
    }

    func setSceneActive(_ active: Bool) {
        self.isControllerVisible = active
        let active = active && self.isApplicationActive
        guard self.isSceneActive != active else {
            return
        }
        self.isSceneActive = active
        if active { self.refreshLiveSettings() }
        self.currentStateKey = nil
        self.currentLoadKey = nil
        if active {
            self.requestSceneUpdate()
        } else {
            let detach = self.beginPerformanceSpan(.detach)
            self.setSourceSubscription(nil)
            self.detachAnimatedVideoOutput()
            self.endPerformanceSpan(.detach, detach)
            self.performanceProbe.summary("inactive", sourceRetained: self.sourceSubscriptionRetained, outputRetained: self.secondaryVideoDisposable != nil)
        }
    }

    private func refreshLiveSettings() {
        guard let settings =
            GhostBaseProfileBlurSettings
                .loadEnabled()
        else {
            self.tearDownForDisabledSettings()
            return
        }

        self.settings = settings
        guard GhostBaseGlassStyle.allowsTransparentSurfaces else {
            self.tearDownForDisabledSettings()
            return
        }
        if !settings
            .animatedBackgroundEnabled {

            self.clearAnimatedMedia()
        }

        self.currentStateKey = nil
        self.updateSettingsBackdrops()
        guard self.isSceneActive else {
            // A visible descendant can refresh its source without laying out the
            // hidden root. No source work is admitted for a fully hidden stack.
            if self.settingsBackdrops.allObjects.contains(where: { $0.window != nil }) {
                self.replayVisibleSettingsSource?()
            }
            return
        }
        self.requestSceneUpdate()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Layout only updates frames. No image generation, color extraction,
        // UserDefaults access, source selection or signal creation occurs here.
        let bounds = self.bounds
        self.imageView.frame = bounds
        self.chatWallpaperView.frame = bounds
        self.mirrorVideoView?.frame = bounds
        self.blurView.frame = bounds
        self.tintView.frame = bounds
        if self.pendingWallpaperSurfaceDiagnostic != nil {
            // Measure actual sizes and colors after the native wallpaper layout.
            self.chatWallpaperView.layoutIfNeeded()
            self.recordWallpaperSurfaces()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()

        if self.window == nil {
            self.detachAnimatedVideoOutput()
        } else {
            self.refreshAnimatedVideoOwner(self.lastAvatarVideoNode)
            self.recordMaterialState("attached")
        }
    }

    func update(
        peer: EnginePeer?,
        cachedData: EngineCachedPeerData?,
        presentationData: PresentationData,
        isSettings: Bool,
        avatarItem: PeerInfoAvatarListItem?,
        expandedAvatarNode: PeerInfoAvatarListItemNode? = nil,
        allowInactiveSettingsExport: Bool = false
    ) {
        self.performanceProbe.context = isSettings ? "settings" : "peer"
        let timing = self.beginPerformanceSpan(.background)
        defer { self.endPerformanceSpan(.background, timing) }
        guard self.isSceneActive || (isSettings && allowInactiveSettingsExport) else {
            return
        }
        self.replayVisibleSettingsSource = { [weak self] in
            self?.update(peer: peer, cachedData: cachedData, presentationData: presentationData, isSettings: isSettings, avatarItem: avatarItem, allowInactiveSettingsExport: true)
        }
        let preferencesTiming = self.beginPerformanceSpan(.bgPreferences)
        let loadedSettings = GhostBaseProfileBlurSettings.loadEnabled()
        self.endPerformanceSpan(.bgPreferences, preferencesTiming)
        guard let liveSettings = loadedSettings else {
            self.tearDownForDisabledSettings()
            return
        }

        self.settings = liveSettings
        guard GhostBaseGlassStyle.allowsTransparentSurfaces else {
            self.tearDownForDisabledSettings()
            return
        }
        let resolveTiming = self.beginPerformanceSpan(.bgResolve)
        let source = self.resolveSource(
            peer: peer,
            cachedData: cachedData,
            presentationData: presentationData,
            isSettings: isSettings,
            avatarItem: avatarItem,
            expandedAvatarNode: isSettings ? nil : expandedAvatarNode
        )
        let stateKey = self.stateKey(
            source: source,
            peer: peer,
            presentationData: presentationData
        )
        self.endPerformanceSpan(.bgResolve, resolveTiming)
        guard self.currentStateKey != stateKey else {
            return
        }
        if let previous = self.currentStateKey, previous.peerId != stateKey.peerId {
            self.imageView.image = nil
            self.clearAnimatedMedia()
        }
        self.currentStateKey = stateKey
        let applyTiming = self.beginPerformanceSpan(.bgApply)
        defer { self.endPerformanceSpan(.bgApply, applyTiming) }
        self.apply(
            source: source,
            stateKey: stateKey,
            presentationData: presentationData
        )
    }

    private func placeholderColors(
        peer: EnginePeer,
        presentationData _: PresentationData
    ) -> (UIColor, UIColor, String) {
        // Telegram legacy avatar-placeholder palette.
        let palette:
            [(UInt32, UInt32)] = [
                (0xff516a, 0xff885e),
                (0xffa85c, 0xffcd6a),
                (0x665fff, 0x82b1ff),
                (0x54cb68, 0xa0de7e),
                (0x4acccd, 0x00fcfd),
                (0x2a9ef1, 0x72d5fd),
                (0xd669ed, 0xe0a2f3)
            ]

        let rawId =
            peer.id.id
                ._internalGetInt64Value()

        let absoluteId: UInt64 =
            rawId == Int64.min
            ? UInt64(Int64.max)
            : UInt64(
                Swift.abs(rawId)
            )

        let index =
            Int(
                absoluteId
                % UInt64(
                    palette.count
                )
            )

        let pair =
            palette[index]

        return (
            UIColor(rgb: pair.0),
            UIColor(rgb: pair.1),
            "legacy:\(index)"
        )
    }

    private static func colorLuminance(
        _ color: UIColor
    ) -> CGFloat {
        var red: CGFloat = 0.0
        var green: CGFloat = 0.0
        var blue: CGFloat = 0.0
        var alpha: CGFloat = 0.0

        guard color.getRed(
            &red,
            green: &green,
            blue: &blue,
            alpha: &alpha
        ) else {
            return 0.5
        }

        return
            red * 0.2126
            + green * 0.7152
            + blue * 0.0722
    }

    private func resolveSource(
        peer: EnginePeer?,
        cachedData: EngineCachedPeerData?,
        presentationData: PresentationData,
        isSettings: Bool,
        avatarItem: PeerInfoAvatarListItem?,
        expandedAvatarNode: PeerInfoAvatarListItemNode?
    ) -> GhostBaseProfileBackgroundSource {
        if !isSettings {
            if let cachedData = cachedData as? CachedUserData,
               let wallpaper = cachedData.wallpaper {

                return .wallpaper(
                    wallpaper,
                    .personalWallpaper
                )
            }

            if let cachedData = cachedData as? CachedChannelData,
               let wallpaper = cachedData.wallpaper {

                return .wallpaper(
                    wallpaper,
                    .personalWallpaper
                )
            }

        }

        if let peer {
            // Existing toggle becomes a real source selector.
            //
            // ON:
            // avatar -> Premium
            //
            // OFF:
            // Premium -> avatar fallback

            if self.settings.avatarBlurInProfile,
               let avatar = self.avatarSource(peer: peer, compactItem: avatarItem, expandedNode: expandedAvatarNode) {
                return avatar
            }

            if let status = peer.emojiStatus,
               case let .starGift(
                    _,
                    _,
                    _,
                    _,
                    _,
                    innerColor,
                    outerColor,
                    _,
                    _
               ) = status.content {

                let main =
                    UIColor(
                        rgb:
                            UInt32(
                                bitPattern:
                                    innerColor
                            )
                    )

                let secondary =
                    UIColor(
                        rgb:
                            UInt32(
                                bitPattern:
                                    outerColor
                            )
                    )

                return .premium(
                    main,
                    secondary,
                    "gift:\(innerColor):\(outerColor)"
                )
            }

            if let profileColor =
                peer.effectiveProfileColor {

                let colors =
                    self.context
                        .peerNameColors
                        .getProfile(
                            profileColor,
                            dark:
                                presentationData
                                    .theme
                                    .overallDarkAppearance
                        )

                return .premium(
                    colors.main,
                    colors.secondary
                        ?? colors.main,
                    "profile:\(String(describing: profileColor)):\(presentationData.theme.overallDarkAppearance)"
                )
            }

            if let avatar = self.avatarSource(peer: peer, compactItem: avatarItem, expandedNode: expandedAvatarNode) {
                return avatar
            }

            // No photo at all: never reuse an old image buffer and never wait
            // for an avatar signal. Build the profile scene synchronously from
            // the same Telegram placeholder color family as the letter avatar.
            let placeholder =
                self.placeholderColors(
                    peer: peer,
                    presentationData:
                        presentationData
                )

            return .placeholder(
                peer,
                placeholder.0,
                placeholder.1,
                placeholder.2
            )
        }

        return .telegramTheme
    }

    private func avatarSource(peer: EnginePeer, compactItem: PeerInfoAvatarListItem?, expandedNode: PeerInfoAvatarListItemNode?) -> GhostBaseProfileBackgroundSource? {
        if let expandedNode, let item = expandedNode.item {
            let representations: [ImageRepresentationWithReference]
            switch item {
            case .custom:
                representations = []
            case let .topImage(images, _, _), let .image(_, images, _, _, _, _):
                representations = images
            }
            if let representation = representations.last?.representation {
                return .avatar(peer, representation, String(describing: representation.resource.id),
                    self.animatedAvatarSource(peer: peer, item: item), expandedNode)
            }
        }
        guard let representation = peer.profileImageRepresentations.last else { return nil }
        return .avatar(peer, representation, String(describing: representation.resource.id),
            self.animatedAvatarSource(peer: peer, item: compactItem), nil)
    }

    private func animatedAvatarSource(peer: EnginePeer, item: PeerInfoAvatarListItem?) -> GhostBaseAnimatedMediaSource? {
        guard
            self.settings.animatedBackgroundEnabled,
            !self.settings.reducedBlur,
            !UIAccessibility.isReduceTransparencyEnabled,
            !ProcessInfo.processInfo.isLowPowerModeEnabled,
            let item
        else {
            return nil
        }

        let videoRepresentations: [VideoRepresentationWithReference]

        switch item {
        case .custom:
            return nil
        case let .topImage(_, values, _):
            videoRepresentations = values
        case let .image(_, _, values, _, _, _):
            videoRepresentations = values
        }

        guard let video = videoRepresentations.last else {
            return nil
        }

        return GhostBaseAnimatedMediaSource(
            identity: "video:\(peer.id.toInt64()):\(String(describing: video.representation.resource.id)):\(video.representation.startTimestamp ?? 0.0)"
        )
    }

    private func stateKey(
        source: GhostBaseProfileBackgroundSource,
        peer: EnginePeer?,
        presentationData: PresentationData
    ) -> GhostBaseProfileBackgroundStateKey {
        let peerId = peer?.id.toInt64()
        let themeIdentity = ObjectIdentifier(presentationData.theme)
        switch source {
        case let .wallpaper(wallpaper, kind):
            return GhostBaseProfileBackgroundStateKey(
                peerId: peerId,
                kind: kind,
                wallpaper: wallpaper,
                avatarResourceId: nil,
                animatedIdentity: nil,
                premiumIdentity: nil,
                themeIdentity: themeIdentity
            )
        case let .premium(_, _, identity):
            return GhostBaseProfileBackgroundStateKey(
                peerId: peerId,
                kind: .premiumProfile,
                wallpaper: nil,
                avatarResourceId: nil,
                animatedIdentity: nil,
                premiumIdentity: identity,
                themeIdentity: themeIdentity
            )
        case let .avatar(
            _,
            _,
            resourceId,
            animatedSource,
            expandedAvatarNode
        ):
            return GhostBaseProfileBackgroundStateKey(
                peerId: peerId,
                kind: .avatar,
                wallpaper: nil,
                avatarResourceId: resourceId,
                animatedIdentity:
                    animatedSource?.identity,
                premiumIdentity: nil,
                themeIdentity: themeIdentity,
                expandedAvatarOwner: expandedAvatarNode.map { ObjectIdentifier($0) }
            )
        case let .placeholder(
            _,
            _,
            _,
            identity
        ):
            return GhostBaseProfileBackgroundStateKey(
                peerId: peerId,
                kind: .placeholder,
                wallpaper: nil,
                avatarResourceId: nil,
                animatedIdentity: nil,
                premiumIdentity: identity,
                themeIdentity: themeIdentity
            )

        case .telegramTheme:
            return GhostBaseProfileBackgroundStateKey(
                peerId: peerId,
                kind: .telegramTheme,
                wallpaper: nil,
                avatarResourceId: nil,
                animatedIdentity: nil,
                premiumIdentity: nil,
                themeIdentity: themeIdentity
            )
        }
    }

    private func clearAnimatedMedia() {
        self.applyAnimatedMedia(nil)
    }

    private func applyAnimatedMedia(_ source: GhostBaseAnimatedMediaSource?) {
        let identity = source?.identity
        guard self.desiredVideoIdentity != identity else { return }

        self.desiredVideoIdentity = identity
        self.lastAvatarVideoNode = nil
        self.settingsPlaybackSession?.invalidate()
        self.settingsPlaybackSession = nil
        for backdrop in self.settingsBackdrops.allObjects { backdrop.setPlaybackSession(nil) }
        if let mirrorVideoView = self.mirrorVideoView {
            mirrorVideoView.isHidden = true
            self.scheduleAnimatedVideoOutputUpdate()
        }
    }

    func refreshAnimatedVideoOwner(_ videoNode: UniversalVideoNode?) {
        guard self.desiredVideoIdentity != nil else { return }
        self.lastAvatarVideoNode = videoNode
        if self.attachedAvatarVideoNode !== videoNode {
            self.mirrorVideoView?.isHidden = true
        }
        if let videoNode, self.attachedAvatarVideoNode === videoNode, self.mirrorVideoView?.isHidden == false {
            return
        }
        if videoNode != nil || self.mirrorVideoView != nil {
            self.scheduleAnimatedVideoOutputUpdate()
        }
    }

    private func scheduleAnimatedVideoOutputUpdate() {
        guard !self.videoOutputUpdatePending else { return }
        self.videoOutputUpdatePending = true
        // Source and layout callbacks can arrive before the native avatar pager finishes binding.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.videoOutputUpdatePending = false
            self.updateAnimatedVideoOutput()
        }
    }

    private func updateAnimatedVideoOutput() {
        self.settingsPlaybackSession?.updateSource(self.lastAvatarVideoNode)
        guard self.isSceneActive, self.window != nil, self.desiredVideoIdentity != nil, let videoNode = self.lastAvatarVideoNode else {
            self.detachAnimatedVideoOutput()
            return
        }
        if self.attachedAvatarVideoNode === videoNode, let mirrorVideoView = self.mirrorVideoView {
            mirrorVideoView.isHidden = false
            return
        }

        self.detachAnimatedVideoOutput()
        // A removed layer may still be associated with the previous synchronizer.
        let mirrorVideoView = GhostBaseProfileMirrorVideoView(frame: self.bounds)
        self.insertSubview(mirrorVideoView, belowSubview: self.blurView)
        self.mirrorVideoView = mirrorVideoView
        self.attachedAvatarVideoNode = videoNode
        self.performanceProbe.outputIdentity = String(describing: ObjectIdentifier(mirrorVideoView.videoLayer))
        let timing = self.beginPerformanceSpan(.attach)
        self.secondaryVideoDisposable = videoNode.registerSecondaryVideoLayer(mirrorVideoView.videoLayer)
        self.endPerformanceSpan(.attach, timing)
        mirrorVideoView.isHidden = self.secondaryVideoDisposable == nil
    }

    private func detachAnimatedVideoOutput() {
        self.mirrorVideoView?.removeFromSuperview()
        self.mirrorVideoView = nil
        self.attachedAvatarVideoNode = nil
        let disposable = self.secondaryVideoDisposable
        self.secondaryVideoDisposable = nil
        disposable?.dispose()
    }

    private func apply(
        source: GhostBaseProfileBackgroundSource,
        stateKey: GhostBaseProfileBackgroundStateKey,
        presentationData: PresentationData
    ) {
        defer {
            self.isHidden = false
            self.updateSettingsBackdrops()
        }
        self.setSourceSubscription(nil)
        self.currentLoadKey = nil

        let isDark = presentationData.theme.overallDarkAppearance
        let reduced = self.settings.reducedBlur
            || UIAccessibility.isReduceTransparencyEnabled
            || ProcessInfo.processInfo.isLowPowerModeEnabled
        // Keep wallpaper/avatar structure visible instead of flattening
        // the scene into a dark material field.
        let effectStyle: UIBlurEffect.Style = isDark
            ? .systemUltraThinMaterialDark
            : .systemUltraThinMaterialLight
        // Build 183 applied this material to the decoded wallpaper in the
        // profile, independently of the wallpaper's settings in the chat.
        self.setMaterialStyle(effectStyle)
        if case .wallpaper = source {
        } else {
            self.setChatWallpaper(nil)
        }

        switch source {
        case let .wallpaper(wallpaper, _):
            self.clearAnimatedMedia()
            self.usesCustomBackground = true
            self.imageView.image = nil
            let fallback = presentationData.theme.list.itemBlocksBackgroundColor
            let metadataTint = Self.wallpaperTint(wallpaper, fallback: fallback)
            self.backgroundColor = metadataTint
            self.applyTint(metadataTint, fallback: fallback, isDark: isDark, reduced: reduced)
            if case let .emoticon(emoticon) = wallpaper {
                self.setChatWallpaper(nil)
                let baseTheme = presentationData.theme.referenceTheme.baseTheme
                self.setSourceSubscription((self.context.engine.themes.getChatThemes(accountManager: self.context.sharedContext.accountManager, onlyCached: true)
                |> deliverOnMainQueue).start(next: { [weak self] themes in
                    guard let self, self.currentStateKey == stateKey,
                          let theme = themes.first(where: { $0.emoticon?.strippedEmoji == emoticon.strippedEmoji }),
                          let resolved = (theme.settings?.first(where: { $0.baseTheme == baseTheme }) ?? theme.settings?.first)?.wallpaper else { return }
                    if case .emoticon = resolved { return }
                    self.setChatWallpaper(resolved)
                    self.updateSettingsBackdrops()
                }))
            } else {
                self.setChatWallpaper(wallpaper)
            }

        case let .premium(main, secondary, identity):
            self.clearAnimatedMedia()
            self.usesCustomBackground = true
            self.backgroundColor = main
            self.applyTint(main, fallback: main, isDark: isDark, reduced: reduced)

            let cacheKey = "premium:\(identity)" as NSString
            if let cached = Self.imageCache.object(forKey: cacheKey) {
                self.imageView.image = cached.image
                self.applyTint(cached.tint, fallback: main, isDark: isDark, reduced: reduced)
                return
            }

            self.imageView.image = nil
            let loadKey = cacheKey as String
            self.currentLoadKey = loadKey
            self.setSourceSubscription((deferred { () -> Signal<GhostBaseProfileBackgroundCacheEntry?, NoError> in
                guard let image = Self.generatedGradientImage(
                    colors: [main, secondary]
                ) else {
                    return .single(nil)
                }
                return .single(
                    GhostBaseProfileBackgroundCacheEntry(
                        image: image,
                        tint: main.mixedWith(secondary, alpha: 0.35)
                    )
                )
            }
            |> runOn(Queue.concurrentDefaultQueue())
            |> deliverOnMainQueue).start(next: { [weak self] entry in
                guard let self, self.currentLoadKey == loadKey, let entry else {
                    return
                }
                self.recordSourceReady()
                Self.imageCache.setObject(entry, forKey: cacheKey)
                self.imageView.image = entry.image
                self.applyTint(entry.tint, fallback: main, isDark: isDark, reduced: reduced)
                self.requestSceneUpdate()
            }))

        case let .avatar(
            peer,
            representation,
            resourceId,
            animatedSource,
            expandedAvatarNode
        ):
            self.usesCustomBackground = true

            let fallback =
                presentationData
                    .theme
                    .list
                    .itemBlocksBackgroundColor

            if let expandedAvatarNode {
                self.applyAnimatedMedia(animatedSource)
                if expandedAvatarNode.imageNode.image == nil || self.imageView.image == nil {
                    self.updateExpandedAvatarImage(nil, reduced: reduced)
                    self.backgroundColor = fallback
                    self.applyTint(fallback, fallback: fallback, isDark: isDark, reduced: reduced)
                }
                self.bindExpandedAvatar(expandedAvatarNode, stateKey: stateKey, fallback: fallback, isDark: isDark, reduced: reduced)
                return
            }

            let cacheKey =
                "avatar:\(peer.id.toInt64()):\(resourceId)"
                as NSString

            // Ignore disk entries written from the old blurred-thumbnail
            // pipeline; RAM is process-local and naturally starts clean.
            let loadKey =
                "avatar-final-v2:" + (cacheKey as String)

            let immediateTint =
                fallback

            self.backgroundColor =
                fallback

            self.applyTint(
                fallback,
                fallback:
                    fallback,
                isDark:
                    isDark,
                reduced:
                    reduced
            )

            self.applyAnimatedMedia(
                animatedSource
            )

            // Final avatar RAM hit: immutable resource identity, no new subscription.
            if let cached = Self.imageCache.object(forKey: cacheKey) {
                self.performanceProbe.ramHits += 1
                self.imageView.image = cached.image
                self.applyTint(
                    cached.tint,
                    fallback: fallback,
                    isDark: isDark,
                    reduced: reduced
                )
                return
            } else {
                self.imageView.image = nil
            }

            self.currentLoadKey = loadKey

            guard let signal =
                self.avatarEntrySignal(
                    peer: peer,
                    representation:
                        representation,
                    identity: loadKey,
                    fallback:
                        immediateTint
                )
            else {
                return
            }

            self.setSourceSubscription((signal
            |> deliverOnMainQueue).start(next: { [weak self] entry in
                guard let self, self.currentLoadKey == loadKey, let entry else {
                    return
                }
                self.recordSourceReady()
                Self.imageCache.setObject(
                    entry,
                    forKey: cacheKey
                )
                self.imageView.image = entry.image
                self.applyTint(
                    entry.tint,
                    fallback: fallback,
                    isDark: isDark,
                    reduced: reduced
                )
                self.requestSceneUpdate()
            }))

        case let .placeholder(
            peer,
            main,
            secondary,
            identity
        ):
            self.clearAnimatedMedia()
            self.setSourceSubscription(nil)
            self.currentLoadKey = nil

            self.usesCustomBackground =
                true

            let cacheKey =
                "placeholder:\(peer.id.toInt64()):\(identity)"
                as NSString

            if let cached =
                Self.imageCache.object(
                    forKey: cacheKey
                ) {

                self.imageView.image =
                    cached.image
            } else {
                let image =
                    Self.generatedGradientImage(
                        colors: [
                            main,
                            secondary
                        ]
                    )

                if let image {
                    let entry =
                        GhostBaseProfileBackgroundCacheEntry(
                            image:
                                image,
                            tint:
                                main
                        )

                    Self.imageCache.setObject(
                        entry,
                        forKey:
                            cacheKey
                    )

                    self.imageView.image =
                        image
                } else {
                    self.imageView.image =
                        nil
                }
            }

            self.backgroundColor =
                main

            let luminance =
                max(
                    Self.colorLuminance(
                        main
                    ),
                    Self.colorLuminance(
                        secondary
                    )
                )

            // Keep Telegram's circular placeholder brighter than the scene.
            // Very bright yellow/green avatars receive a stronger dark scrim.
            let scrimAlpha =
                min(
                    isDark
                    ? 0.34
                    : 0.24,
                    max(
                        isDark
                        ? 0.16
                        : 0.09,
                        (
                            isDark
                            ? 0.12
                            : 0.06
                        )
                        + luminance
                        * (
                            isDark
                            ? 0.22
                            : 0.16
                        )
                    )
                )

            self.tintView
                .backgroundColor =
                UIColor.black
                    .withAlphaComponent(
                        scrimAlpha
                    )

        case .telegramTheme:
            self.clearAnimatedMedia()
            self.usesCustomBackground = false
            self.imageView.image = nil
            self.tintView.backgroundColor = .clear
            self.backgroundColor = .clear
        }
    }

    private func applyTint(
        _ color: UIColor,
        fallback: UIColor,
        isDark: Bool,
        reduced: Bool
    ) {
        defer { self.updateSettingsBackdrops() }
        //
        // The fullscreen background stays visible, but the single existing
        // tint layer now also provides adaptive contrast. This is deliberately
        // one scene-wide layer, not per-cell blur/glass.
        let sourceColor = color
        let luminance = Self.colorLuminance(sourceColor)
        // Read-only bridge for Links readability.
        // It does NOT alter profile tint / blur / source.
        UserDefaults.standard.set(
            Double(luminance),
            forKey: "Jerkgram.ProfileBackdrop.SourceLuminance"
        )

        let contrastColor: UIColor
        let contrastAlpha: CGFloat

        if isDark {
            let brightBoost = max(
                0.0,
                min(
                    1.0,
                    (luminance - 0.32) / 0.68
                )
            )

            contrastColor = sourceColor.mixedWith(
                UIColor.black,
                alpha: 0.72
            )

            contrastAlpha = min(
                reduced ? 0.24 : 0.32,
                (reduced ? 0.10 : 0.14)
                    + brightBoost
                    * (reduced ? 0.12 : 0.17)
            )
        } else {
            let darkBoost = max(
                0.0,
                min(
                    1.0,
                    (0.48 - luminance) / 0.48
                )
            )

            contrastColor = sourceColor.mixedWith(
                UIColor.white,
                alpha: 0.70
            )

            contrastAlpha = min(
                reduced ? 0.17 : 0.23,
                (reduced ? 0.055 : 0.075)
                    + darkBoost
                    * (reduced ? 0.10 : 0.14)
            )
        }

        if self.settings.tintEnabled {
            self.tintView.backgroundColor =
                contrastColor.withAlphaComponent(
                    contrastAlpha
                )
        } else {
            self.tintView.backgroundColor =
                (isDark ? UIColor.black : UIColor.white)
                    .withAlphaComponent(
                        contrastAlpha
                    )
        }
    }

    private func bindExpandedAvatar(_ node: PeerInfoAvatarListItemNode, stateKey: GhostBaseProfileBackgroundStateKey, fallback: UIColor, isDark: Bool, reduced: Bool) {
        self.expandedAvatarGeneration &+= 1
        let generation = self.expandedAvatarGeneration
        let subscriptions = DisposableSet()
        subscriptions.add((node.jerkgramBackdropVideo |> deliverOnMainQueue).start(next: { [weak self] video in
            guard let self, self.currentStateKey == stateKey, self.expandedAvatarGeneration == generation else { return }
            self.refreshAnimatedVideoOwner(video)
        }))
        subscriptions.add((node.jerkgramBackdropImage
        |> distinctUntilChanged(isEqual: { $0 === $1 })
        |> deliverOn(Queue.concurrentDefaultQueue())
        |> map { image -> GhostBaseProfileBackgroundCacheEntry? in
            guard let image else { return nil }
            return GhostBaseProfileBackgroundCacheEntry(image: image, tint: Self.sampledTint(from: image, fallback: fallback))
        }
        |> deliverOnMainQueue).start(next: { [weak self] entry in
            guard let self, self.currentStateKey == stateKey, self.expandedAvatarGeneration == generation, let entry else { return }
            self.recordSourceReady()
            self.updateExpandedAvatarImage(entry.image, reduced: reduced)
            self.backgroundColor = fallback
            self.applyTint(entry.tint, fallback: fallback, isDark: isDark, reduced: reduced)
        }))
        self.setSourceSubscription(subscriptions)
    }

    private func updateExpandedAvatarImage(_ image: UIImage?, reduced: Bool) {
        guard self.imageView.image !== image else { return }
        if !reduced, !UIAccessibility.isReduceMotionEnabled, self.imageView.window != nil {
            UIView.transition(with: self.imageView, duration: 0.2, options: [.transitionCrossDissolve, .beginFromCurrentState, .allowUserInteraction], animations: {
                self.imageView.image = image
            })
        } else {
            self.imageView.image = image
        }
    }

    private func avatarEntrySignal(
        peer: EnginePeer,
        representation: TelegramMediaImageRepresentation,
        identity: String,
        fallback: UIColor
    ) -> Signal<GhostBaseProfileBackgroundCacheEntry?, NoError>? {
        let context = self.context
        return deferred { () -> Signal<GhostBaseProfileBackgroundCacheEntry?, NoError> in
            // Disk read/decode/tint and AvatarNode subscription all start off main.
            if let image = Self.ghostBaseLoadAvatarDiskCache(identity: identity) {
                return .single(GhostBaseProfileBackgroundCacheEntry(
                    image: image,
                    tint: Self.sampledTint(from: image, fallback: fallback)
                ))
            }
            // produces a 360x360 unclipped presentation. Do not decode the raw
            // MediaBox resource as UIImage and do not request the 720px V11S path.
            guard let signal = peerAvatarImage(
                account: context.account,
                peerReference: PeerReference(peer),
                authorOfMessage: nil,
                representation: representation,
                displayDimensions: CGSize(width: 360.0, height: 360.0),
                clipStyle: .none,
                blurred: false,
                inset: 0.0,
                emptyColor: nil,
                synchronousLoad: false,
                completeOnly: true
            ) else {
                return .single(nil)
            }

            return signal
            |> deliverOn(Queue.concurrentDefaultQueue())
            |> map { versions -> GhostBaseProfileBackgroundCacheEntry? in
                // AvatarNode has already rejected every .blurred typed emission.
                guard let image = versions?.0 else {
                    return nil
                }

                let tint = Self.sampledTint(
                    from: image,
                    fallback: fallback
                )

                Self.ghostBaseStoreAvatarDiskCache(
                    image,
                    identity: identity
                )

                return GhostBaseProfileBackgroundCacheEntry(
                    image: image,
                    tint: tint
                )
            }
        }
        |> runOn(Queue.concurrentDefaultQueue())
    }

    private static func wallpaperColors(_ wallpaper: TelegramWallpaper) -> [UInt32] {
        switch wallpaper {
        case let .color(value):
            return [value]
        case let .gradient(value):
            return value.colors
        case let .image(_, settings):
            return settings.colors
        case let .file(value):
            return value.settings.colors
        case .builtin:
            return []
        case .emoticon:
            return []
        }
    }

    private static func wallpaperTint(_ wallpaper: TelegramWallpaper, fallback: UIColor) -> UIColor {
        let colors = self.wallpaperColors(wallpaper)
        guard var result = colors.first.map({ UIColor(argb: $0) }) else {
            return fallback
        }
        if colors.count > 1 {
            for (index, value) in colors.dropFirst().enumerated() {
                let count = CGFloat(index + 2)
                result = result.mixedWith(UIColor(argb: value), alpha: 1.0 / count)
            }
        }
        return result
    }

    private static func generatedGradientImage(colors: [UIColor]) -> UIImage? {
        let perfStart = JerkgramPerformanceDiagnostics.shared.isRecording ? ProcessInfo.processInfo.systemUptime : nil
        defer { if let perfStart { JerkgramPerformanceDiagnostics.shared.measure((Thread.isMainThread ? "main." : "worker.") + "gradientImage", milliseconds: (ProcessInfo.processInfo.systemUptime - perfStart) * 1000.0) } }
        let resolved = colors.isEmpty ? [UIColor.black, UIColor.black] : colors
        return generateImage(
            CGSize(width: 64.0, height: 64.0),
            contextGenerator: { size, context in
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                var locations: [CGFloat] = resolved.indices.map { index in
                    if resolved.count <= 1 {
                        return 0.0
                    }
                    return CGFloat(index) / CGFloat(resolved.count - 1)
                }
                guard let gradient = CGGradient(
                    colorsSpace: colorSpace,
                    colors: resolved.map { $0.cgColor } as CFArray,
                    locations: &locations
                ) else {
                    context.setFillColor(resolved[0].cgColor)
                    context.fill(CGRect(origin: .zero, size: size))
                    return
                }
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0.0, y: 0.0),
                    end: CGPoint(x: size.width, y: size.height),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            },
            opaque: true,
            scale: 1.0
        )
    }

    private static func sampledTint(from image: UIImage, fallback: UIColor) -> UIColor {
        let perfStart = JerkgramPerformanceDiagnostics.shared.isRecording ? ProcessInfo.processInfo.systemUptime : nil
        defer { if let perfStart { JerkgramPerformanceDiagnostics.shared.measure((Thread.isMainThread ? "main." : "worker.") + "sampledTint", milliseconds: (ProcessInfo.processInfo.systemUptime - perfStart) * 1000.0) } }
        guard let cgImage = image.cgImage else {
            return fallback
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        let rendered = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress,
                  let context = CGContext(
                    data: baseAddress,
                    width: 1,
                    height: 1,
                    bitsPerComponent: 8,
                    bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
            return true
        }
        guard rendered, pixel[3] > 8 else {
            return fallback
        }
        return UIColor(
            red: CGFloat(pixel[0]) / 255.0,
            green: CGFloat(pixel[1]) / 255.0,
            blue: CGFloat(pixel[2]) / 255.0,
            alpha: 1.0
        )
    }
}


public func jerkgramProfileCardTint(isDark: Bool, darkBackgroundAlpha: CGFloat? = nil) -> UIColor {
    return UIColor(white: isDark ? 0.0 : 1.0, alpha: isDark ? (darkBackgroundAlpha ?? 0.26) : 0.18)
}

public final class JerkgramProfileBackdrop {
    private let background: GhostBaseProfileBackgroundView
    private weak var avatarNode: PeerInfoAvatarListItemNode?
    private let avatarVideoDisposable = MetaDisposable()

    deinit { self.avatarVideoDisposable.dispose() }

    public var view: UIView { self.background }
    public var usesCustomBackground: Bool { self.background.usesCustomBackground }

    public init(context: AccountContext, settings: GhostBaseProfileBlurSettings, requestUpdate: @escaping () -> Void) {
        self.background = GhostBaseProfileBackgroundView(context: context, settings: settings)
        self.background.requestUpdate = requestUpdate
    }

    public func setVisible(_ visible: Bool) {
        self.background.setSceneActive(visible)
    }

    public func update(peer: EnginePeer?, cachedData: EngineCachedPeerData?, presentationData: PresentationData, isSettings: Bool, avatarNode: PeerInfoAvatarListItemNode?, isAvatarExpanded: Bool = false) {
        let compactNode = isAvatarExpanded ? nil : avatarNode
        self.background.update(peer: peer, cachedData: cachedData, presentationData: presentationData, isSettings: isSettings,
            avatarItem: compactNode?.item, expandedAvatarNode: isAvatarExpanded ? avatarNode : nil)
        if self.avatarNode !== compactNode {
            self.avatarNode = compactNode
            self.avatarVideoDisposable.set(compactNode.map { itemNode in
                return (itemNode.jerkgramBackdropVideo |> deliverOnMainQueue).start(next: { [weak self, weak itemNode] videoNode in
                    guard let self, let itemNode, self.avatarNode === itemNode else { return }
                    self.background.refreshAnimatedVideoOwner(videoNode)
                })
            })
        }
        if !isAvatarExpanded {
            self.background.refreshAnimatedVideoOwner(compactNode?.jerkgramBackdropVideoNode)
        }
    }

    public func makeSettingsBackdropView(existing: UIView?) -> UIView? {
        return self.background.makeSettingsBackdropView(existing: existing)
    }
}
