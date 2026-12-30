import Foundation
import AccountContext
import TelegramCore
import TelegramUIPreferences
import UIKit

/// One operation owned by the expanded screen. No periodic polling and no
/// queue-wide or background prefetch. Permission is separate from lyrics.
@MainActor
final class TideAutomaticArtwork {
    private struct Ticket: Equatable {
        let version: Int
        let key: TideCoverKey
        let revision: UUID?
        let image: ObjectIdentifier?
        let hints: TideSearchHints
        let duration: Double
    }

    private var ticket: Ticket?
    private var operation: Task<Void, Never>?

    func stop() {
        operation?.cancel()
        operation = nil
        ticket = nil
    }

    private static func permitted(_ session: TelegramSession) -> Bool {
        let process = ProcessInfo.processInfo
        return session.metadata.canEditCover && session.mayReadLyrics &&
            session.metadata.coverOrigin != .manual && session.metadata.coverOrigin != .original &&
            UIApplication.shared.applicationState == .active &&
            process.thermalState != .serious && process.thermalState != .critical &&
            !process.isLowPowerModeEnabled && JerkgramMusicPlayer.isEnabled &&
            JerkgramMusicPlayer.automaticCovers(accountId: session.context.account.id.int64)
    }

    func schedule(_ session: TelegramSession) {
        guard let key = session.coverKey, Self.permitted(session) else { stop(); return }
        let current = Ticket(version: session.version, key: key, revision: session.metadata.coverRevision,
                             image: session.image.map(ObjectIdentifier.init), hints: session.metadata.hints,
                             duration: session.clock.duration)
        guard ticket != current else { return }
        stop()
        ticket = current
        let existing = session.image
        let rendered = !session.metadata.usingOriginal && !session.metadata.hasAutomaticImage
        let edge = TideCoverPixels.shortEdge(existing, rendered: rendered)
        guard edge < 960 else { return }
        let title = session.title, artist = session.artist, store = session.coverStore
        operation = Task { [weak self, weak session] in
            @MainActor func eligible() -> Bool {
                guard !Task.isCancelled, self?.ticket == current, let session,
                      session.version == current.version, session.coverKey == key,
                      session.metadata.coverRevision == current.revision,
                      session.metadata.hints == current.hints, session.image === existing else { return false }
                return Self.permitted(session)
            }
            do {
                // Let local tags and Telegram's preview settle. A quick skip
                // cancels before reserving any network budget.
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard eligible(), let request = TideAutomaticRequest(title: title, artist: artist,
                    hints: current.hints, duration: current.duration),
                    try await store.reserve(key, expected: current.revision) else { return }
                for red in edge <= 480 ? [true, false] : [false] {
                    guard eligible() else { return }
                    do {
                        guard let item = try await request.candidate(red: red), eligible() else { continue }
                        let bytes = try await item.fetch(TideCoverCatalog(), large: true)
                        guard eligible(), let picture = try await TideCoverPixels.shared.upgrade(
                            bytes, comparedTo: existing, edge: edge, rendered: rendered) else { continue }
                        guard eligible() else { return }
                        let revision = try await store.replace(key, expected: current.revision, with: bytes, origin: .automatic)
                        // A manual edit, invalidated track or new local image
                        // must never be replaced by a late network completion.
                        guard let revision, eligible() else { return }
                        session?.installAutomaticCover(picture.image, revision: revision, red: item.fromRed)
                        return
                    } catch is TideCoverFailure { return }
                      catch is CancellationError { return }
                      catch { continue }
                }
            } catch { return }
        }
    }

    deinit { operation?.cancel() }
}

extension TideCoverPixels {
    static func shortEdge(_ image: UIImage?, rendered: Bool) -> Int {
        guard let image else { return 0 }
        guard let cg = image.cgImage else { return Int.max }
        // Telegram draws an upscaled screen-sized canvas from its 320px
        // representation. Verify actual detail separately on this path.
        return min(rendered ? 320 : Int.max, min(cg.width, cg.height))
    }

    func upgrade(_ data: Data, comparedTo current: UIImage?, edge: Int, rendered: Bool) throws -> Prepared? {
        let candidate = try decode(data)
        let actual = min(candidate.width, candidate.height, Self.shortEdge(candidate.image, rendered: false))
        guard TideCoverQuality.improves(actual, over: edge) else { return nil }
        guard let current else { return candidate }
        try Task.checkCancellation()
        guard let old = sample(current, side: TideCoverQuality.grid),
              let new = sample(candidate.image, side: TideCoverQuality.grid),
              TideCoverQuality.sameEdition(old, new) else { return nil }
        if rendered {
            // The untrusted Telegram renderer may already have full-size
            // pixels. Require a detail gain on equal-sized canvases too.
            guard let before = sample(current, side: 384), let after = sample(candidate.image, side: 384),
                  TideCoverQuality.detail(after) > TideCoverQuality.detail(before) * 1.08 else { return nil }
        }
        try Task.checkCancellation()
        return candidate
    }

    private func sample(_ image: UIImage, side: Int) -> [UInt8]? {
        guard let cg = image.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var result = [UInt8](repeating: 0, count: side * side * 4)
        let valid = result.withUnsafeMutableBytes { raw -> Bool in
            guard let c = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                    bytesPerRow: side * 4, space: space,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            let scale = CGFloat(side) / CGFloat(min(cg.width, cg.height))
            let width = CGFloat(cg.width) * scale, height = CGFloat(cg.height) * scale
            c.interpolationQuality = .high
            c.draw(cg, in: CGRect(x: (CGFloat(side) - width) / 2, y: (CGFloat(side) - height) / 2,
                                  width: width, height: height))
            return true
        }
        return valid ? result : nil
    }
}
