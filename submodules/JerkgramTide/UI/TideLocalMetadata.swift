import AccountContext
import Display
import Foundation
import SwiftSignalKit
import TelegramCore
import UIKit

/// One local MediaBox observer per visible, access-checked track. The
/// lyric permission controls network access, never the local cover read.
@MainActor
final class TideLocalMetadata {
    private static let work = DispatchQueue(label: "Jerkgram.Tide.Metadata", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let watch = MetaDisposable()
    private let scan = TideRenderSlot()
    private var epoch = 0
    private var restore: Task<Void, Never>?
    private(set) var coverRevision: UUID?
    private(set) var coverOrigin: TideCoverOrigin?
    private var automaticEdge = 0
    var hasAutomaticImage: Bool { automaticEdge > 0 }

    func installedAutomatic(_ image: UIImage, revision: UUID, red: Bool) {
        coverRevision = revision
        coverOrigin = .automatic
        redCover = red
        automaticEdge = TideCoverPixels.shortEdge(image, rendered: false)
        usingOriginal = false
    }
    private(set) var redCover = false
    private(set) var canEditCover = false
    private(set) var usingOriginal = false
    private(set) var hints = TideSearchHints()
    private(set) var resolved = TideResolvedMetadata()

    func configure(filename: String?, title: String, artist: String, tags: TideEmbeddedTags = TideEmbeddedTags()) {
        let next = TideSearchHints(filename: filename, title: tags.title, artist: tags.artist,
                                   documentArtist: artist, documentTitle: title, isrc: tags.isrc)
        guard hints != next else { return }
        hints = next
        resolved = next.resolve(title: title, artist: artist)
    }

    // Only the foreground session that actually installed a cover can
    // suppress previews on resume. A ticket alone is insufficient.
    func didInstallOriginal() {
        usingOriginal = true
    }

    func suspend() {
        epoch &+= 1
        restore?.cancel()
        restore = nil
        watch.set(nil)
        scan.cancel()
    }

    func cancel() {
        suspend()
        canEditCover = false
        coverRevision = nil
        coverOrigin = nil
        automaticEdge = 0
        redCover = false
        hints = TideSearchHints()
        resolved = TideResolvedMetadata()
        usingOriginal = false
    }

    /// Avoid the second, recompressed artwork path for a complete local
    /// file. Streaming tracks may immediately use the standard preview.
    func read(_ file: TelegramMediaFile, context: AccountContext, thumbnail: Bool, fallback: @escaping () -> Void,
              completion: @escaping (TideEmbeddedTags, UIImage?) -> Void) {
        suspend()
        usingOriginal = false
        canEditCover = false
        coverRevision = nil
        coverOrigin = nil
        automaticEdge = 0
        redCover = false
        let stamp = epoch
        let key = TideCoverKey(namespace: file.fileId.namespace, id: file.fileId.id)
        let store = TideCoverStore(account: URL(fileURLWithPath: context.account.basePath, isDirectory: true))
        restore = Task { [weak self] in
            let entry: TideCoverFile?
            let readable: Bool
            do {
                entry = try await store.read(key)
                readable = true
            } catch {
                entry = nil
                readable = false
            }
            var restored: UIImage?
            if let entry, entry.origin != .original {
                restored = try? await TideCoverPixels.shared.decode(entry.data, thumbnail: thumbnail).image
            }
            guard let self, self.epoch == stamp, !Task.isCancelled else { return }
            self.coverRevision = entry?.revision
            self.coverOrigin = entry?.origin
            if entry?.origin == .automatic, let restored {
                self.automaticEdge = TideCoverPixels.shortEdge(restored, rendered: false)
            }
            self.redCover = restored != nil && entry.map { TideCoverStore.redImage($0.data) } == true
            self.canEditCover = readable
            self.restore = nil
            // Publish readiness even for a miss so the menu can become active.
            completion(TideEmbeddedTags(), restored)
            guard self.epoch == stamp else { return }
            self.inspectFile(file, context: context, stamp: stamp, thumbnail: thumbnail, includePicture: restored == nil,
                             fallback: fallback, completion: completion)
        }
    }

    func reloadChoice() {
        suspend()
        usingOriginal = false
        canEditCover = false
        coverRevision = nil
        coverOrigin = nil
        automaticEdge = 0
        redCover = false
    }

    private func inspectFile(_ file: TelegramMediaFile, context: AccountContext, stamp: Int, thumbnail: Bool,
                             includePicture: Bool, fallback: @escaping () -> Void,
                             completion: @escaping (TideEmbeddedTags, UIImage?) -> Void) {
        // An automatic pick made during streaming is not a permanent
        // override of a higher resolution picture discovered later.
        let inspectPicture = includePicture || (!thumbnail && coverOrigin == .automatic && automaticEdge < 1152)
        var started = false
        var requested = false
        let startFallback: () -> Void = { [weak self] in
            guard let self, includePicture, !requested, self.automaticEdge == 0 else { return }
            requested = true
            fallback()
        }
        let signal = context.engine.resources.data(id: EngineMediaResource.Id(file.resource.id))
            |> distinctUntilChanged(isEqual: { $0.isComplete == $1.isComplete })
            |> deliverOnMainQueue
        watch.set(signal.startStrict(next: { [weak self] data in
            guard let self, self.epoch == stamp, !started else { return }
            guard data.isComplete else { startFallback(); return }
            started = true
            self.scan.submit(on: Self.work) { [weak self] ticket in
                let result = Self.inspect(data, ticket: ticket, includePicture: inspectPicture, thumbnail: thumbnail)
                guard ticket.current else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.epoch == stamp, ticket.current else { return }
                    var picture = result.1
                    if self.automaticEdge > 0, let available = picture {
                        if TideCoverPixels.shortEdge(available, rendered: false) <= self.automaticEdge {
                            picture = nil
                        } else {
                            self.redCover = false
                            self.automaticEdge = 0
                        }
                    }
                    completion(result.0, picture)
                    if self.epoch == stamp && picture == nil && self.automaticEdge == 0 { startFallback() }
                }
            }
        }, completed: { [weak self] in
            if self?.epoch == stamp && !started { startFallback() }
        }))
        guard includePicture && !started && !requested else { return }
        // A suspended MediaBox can produce neither a first value nor an end.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            if self?.epoch == stamp && !started { startFallback() }
        }
    }

    private nonisolated static func inspect(_ resource: EngineMediaResource.ResourceData,
                                           ticket: TideRenderSlot.Ticket, includePicture: Bool, thumbnail: Bool) -> (TideEmbeddedTags, UIImage?) {
        guard ticket.current, let reader = resource.reader() else { return (TideEmbeddedTags(), nil) }
        let interval = TideProbe.begin("LocalTags")
        func bytes(_ offset: Int64, _ count: Int) -> Data {
            guard ticket.current, offset >= 0, count > 0, offset <= reader.contentSize - Int64(count) else { return Data() }
            var buffer = Data(count: count)
            let n = buffer.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) -> Int in
                guard let address = b.baseAddress else { return 0 }
                return reader.read(address, count: count, at: offset)
            }
            return n == count ? buffer : Data()
        }
        let tags = TideEmbeddedTags.read(size: reader.contentSize, findCover: includePicture, bytes: bytes)
        TideProbe.end("LocalTags", interval)
        guard ticket.current, let picture = tags.picture else { return (tags, nil) }
        let decode = TideProbe.begin("EmbeddedCover")
        defer { TideProbe.end("EmbeddedCover", decode) }
        guard let data = picture.read(bytes: bytes), ticket.current,
              let size = untrustedImagePixelSize(data),
              let target = TideEmbeddedPicture.target(for: size),
              let image = decodeUntrustedImage(data, fittingPixelSize: thumbnail ? CGSize(width: 128, height: 128) : target), ticket.current else { return (tags, nil) }
        return (tags, UIImage(cgImage: image))
    }

    deinit { restore?.cancel(); watch.dispose() }
}
