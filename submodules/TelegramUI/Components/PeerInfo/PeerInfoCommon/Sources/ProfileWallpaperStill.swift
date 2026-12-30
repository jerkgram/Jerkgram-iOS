import UIKit
import Display
import AccountContext
import TelegramCore
import SwiftSignalKit
import Emoji

/// Chat themes are already synchronized by the account. Observe only a
/// visible emoticon wallpaper, including late arrivals in an empty cache.
final class ProfileWallpaperTheme {
    let peerId: EnginePeer.Id
    let emoticon: String
    let base: TelegramBaseTheme
    private(set) var wallpaper: TelegramWallpaper?
    private var observation: Disposable?

    static func resolve(_ themes: [TelegramTheme], emoticon: String, base: TelegramBaseTheme) -> TelegramWallpaper? {
        let key = emoticon.strippedEmoji
        guard !key.isEmpty, let settings = themes.first(where: { $0.emoticon?.strippedEmoji == key })?.settings,
              let value = (settings.first(where: { $0.baseTheme == base }) ?? settings.first)?.wallpaper else { return nil }
        if case .emoticon = value { return nil }
        return value
    }

    // TelegramWallpaper.File equality intentionally ignores the underlying
    // resource and size. A visible profile also owns a bounded fetch and
    // must release it when a cached theme changes download eligibility.
    private static func equivalent(_ lhs: TelegramWallpaper?, _ rhs: TelegramWallpaper?) -> Bool {
        guard lhs == rhs else { return false }
        guard case let .file(a)? = lhs, case let .file(b)? = rhs else { return true }
        return a.file.resource.id == b.file.resource.id &&
            ProfileWallpaperStill.downloadKey(.file(a)) == ProfileWallpaperStill.downloadKey(.file(b))
    }

    init(context: AccountContext, peerId: EnginePeer.Id, emoticon: String, base: TelegramBaseTheme, refresh: @escaping () -> Void) {
        self.peerId = peerId
        self.emoticon = emoticon
        self.base = base
        self.observation = (context.engine.themes.observeCachedChatThemes(accountManager: context.sharedContext.accountManager)
        |> map { themes -> TelegramWallpaper? in
            return Self.resolve(themes, emoticon: emoticon, base: base)
        }
        |> distinctUntilChanged(isEqual: Self.equivalent)
        |> deliverOnMainQueue).startStrict(next: { [weak self] value in
            guard let self, self.wallpaper != nil || value != nil else { return }
            self.wallpaper = value
            refresh()
        })
    }

    deinit { self.observation?.dispose() }
}

/// One visible profile owns one resource. Replacing it cancels observation and
/// a queued completion can only publish through the still-current owner.
final class ProfileWallpaperStill {
    struct Download: Equatable {
        let slug: String
        let size: Int64
    }

    let peerId: EnginePeer.Id
    let resourceId: String
    let download: Download?
    private(set) var image: UIImage?
    private var observation: Disposable?
    private var startFetch: (() -> Disposable)?
    private var fetch: MetaDisposable?
    private var needsFile = false
    private var allowsFetch = false

    static func resource(_ wallpaper: TelegramWallpaper) -> TelegramMediaResource? {
        switch wallpaper {
        case let .image(representations, _):
            return largestImageRepresentation(representations)?.resource
        case let .file(file) where !file.isPattern:
            return file.file.resource
        default:
            return nil
        }
    }

    // One encoded input per surface, at most 16 MiB. Both the native
    // photograph and the prepared pattern have a separate raster cap.
    static let maxInputBytes: Int64 = 16 * 1024 * 1024

    // Match the chat's slug reference only for a bounded photo. Patterns,
    // local images and anonymous or unknown-sized resources stay local.
    static func downloadKey(_ wallpaper: TelegramWallpaper) -> Download? {
        guard case let .file(file) = wallpaper, !file.isPattern, !file.slug.isEmpty,
              let resource = file.file.resource as? CloudDocumentMediaResource,
              let size = file.file.size, size > 0, size <= self.maxInputBytes,
              resource.size == nil || resource.size == size else { return nil }
        return Download(slug: file.slug, size: size)
    }

    func setFetchAllowed(_ allowed: Bool) {
        self.allowsFetch = allowed
        guard allowed, self.needsFile, self.image == nil, let start = self.startFetch else { return }
        self.startFetch = nil
        let token = MetaDisposable()
        self.fetch = token
        token.set(start())
    }

    private func cacheMiss() {
        guard self.startFetch != nil else { return }
        self.needsFile = true
        self.setFetchAllowed(self.allowsFetch)
    }

    private func fileAvailable() {
        self.startFetch = nil
        self.needsFile = false
        self.fetch?.dispose()
        self.fetch = nil
    }

    static func boundedInput(size: Int64, read: () -> Data?) -> Data? {
        guard size > 0, size <= self.maxInputBytes, let data = read(), Int64(data.count) == size else {
            return nil
        }
        return data
    }

    static func decode(size: Int64, read: () -> Data?) -> UIImage? {
        guard let data = self.boundedInput(size: size, read: read),
              let image = decodeUntrustedImage(data, fittingPixelSize: CGSize(width: 512, height: 512)) else {
            return nil
        }
        return UIImage(cgImage: image)
    }

    // A shared hit needs no account subscription. A miss can become a
    // complete shared resource later, while the account is also waiting.
    static func firstImage(shared: Signal<UIImage?, NoError>, account: Signal<UIImage?, NoError>) -> Signal<UIImage?, NoError> {
        return shared
        |> distinctUntilChanged(isEqual: { $0 == nil && $1 == nil })
        |> mapToSignal { image -> Signal<UIImage?, NoError> in
            if let image { return .single(image) }
            return account
        }
        |> filter { $0 != nil }
        |> take(1)
    }

    static func images(_ events: Signal<EngineRawMediaResourceData, NoError>, read: @escaping (EngineRawMediaResourceData) -> Data?, decode: @escaping (Int64, () -> Data?) -> UIImage?) -> Signal<UIImage?, NoError> {
        return events
        |> mapToSignal { data -> Signal<UIImage?, NoError> in
            guard data.complete else { return .single(nil) }
            // Run the entire read and decode as one worker task. Delivering
            // next/completion independently on a concurrent queue can race.
            return Signal<UIImage?, NoError> { subscriber in
                let cancelled = Atomic(value: false)
                Queue.concurrentDefaultQueue().async {
                    guard !cancelled.with({ $0 }) else { return }
                    let image = decode(data.size, {
                        let bytes = read(data)
                        // The surface can disappear during the synchronous read.
                        // Both decoders require non-nil bytes to start rasterizing.
                        return cancelled.with({ $0 }) ? nil : bytes
                    })
                    subscriber.putNext(image)
                    subscriber.putCompletion()
                }
                return ActionDisposable { _ = cancelled.swap(true) }
            }
        }
    }

    static func readComplete(_ data: EngineRawMediaResourceData) -> Data? {
        // A replaced file can have a prefix matching the size notification.
        // Require the whole opened file in both registered MediaBoxes.
        guard data.complete, data.offset == 0, data.size > 0, data.size <= self.maxInputBytes,
              let reader = data.reader(), reader.contentSize == data.size else { return nil }
        return reader.readAll()
    }

    static func accountImages(_ events: Signal<EngineMediaResource.ResourceData, NoError>, decode: @escaping (Int64, () -> Data?) -> UIImage?) -> Signal<UIImage?, NoError> {
        return self.images(events |> map { $0.mediaResourceData }, read: self.readComplete, decode: decode)
    }

    init(context: AccountContext, peerId: EnginePeer.Id, resource: TelegramMediaResource, wallpaper: TelegramWallpaper, refresh: @escaping () -> Void) {
        self.peerId = peerId
        self.resourceId = resource.id.stringRepresentation
        self.download = Self.downloadKey(wallpaper)
        var shared = context.sharedContext.accountManager.mediaBox.resourceData(resource)
        var account = context.engine.resources.data(resource: EngineMediaResource(resource))
        if let slug = self.download?.slug {
            // MediaBox can finish on a worker just before main processes a
            // power-mode notification. Retire demand on the source queue.
            let available = Atomic(value: false)
            let completed: () -> Void = { [weak self] in
                if !available.swap(true) {
                    Queue.mainQueue().async { [weak self] in self?.fileAvailable() }
                }
            }
            self.startFetch = {
                guard !available.with({ $0 }) else { return EmptyDisposable }
                return context.engine.resources.fetch(
                    reference: .wallpaper(wallpaper: .slug(slug), resource: resource),
                    userLocation: .other, userContentType: .other
                ).start()
            }
            // Only a missing shared resource can open the account branch.
            // Retire deferred demand before decoding a completed file. A
            // corrupt file or a power-mode change must not restart a fetch.
            shared = shared |> beforeNext { data in
                if data.complete { completed() }
            }
            account = account |> beforeNext { [weak self] data in
                if data.mediaResourceData.complete {
                    completed()
                } else {
                    Queue.mainQueue().async { [weak self] in self?.cacheMiss() }
                }
            }
        }
        self.observation = (Self.firstImage(
            shared: Self.images(shared, read: Self.readComplete, decode: Self.decode),
            account: Self.accountImages(account, decode: Self.decode)
        )
        |> deliverOnMainQueue).startStrict(next: { [weak self] image in
            guard let self, let image else { return }
            self.image = image
            refresh()
        })
    }

    deinit {
        self.observation?.dispose()
        self.fetch?.dispose()
    }
}
