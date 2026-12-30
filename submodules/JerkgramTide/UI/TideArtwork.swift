import AccountContext
import Display
import PeerMessagesMediaPlaylist
import PhotoResources
import SwiftSignalKit
import TelegramCore
import UIKit

/// Same renderer and MediaBox resources as Telegram's Now Playing. No
/// metadata service, file extraction, account-global artwork or disk cache.
enum TideArtwork {
    private static let decode = Queue(name: "Jerkgram.Tide.Covers")

    static func images(engine: TelegramEngine, item: MessageMediaPlaylistItem,
                       file: FileMediaReference, thumbnail: Bool, allowAlbum: Bool = true) -> Signal<UIImage?, NoError> {
        let album: SharedMediaPlaybackAlbumArt?
        if allowAlbum, case let .music(_, _, art, _, _)? = item.displayData { album = art } else { album = nil }
        func render(small: Bool) -> Signal<UIImage?, NoError> {
            let side: CGFloat = small ? 48 : 384
            let size = CGSize(width: side, height: side)
            return playerAlbumArt(engine: engine, fileReference: file, albumArt: album,
                                  thumbnail: small, drawPlaceholderWhenEmpty: false)
            |> deliverOn(decode)
            |> map { generator -> UIImage? in
                let args = TransformImageArguments(corners: ImageCorners(), imageSize: size,
                                                   boundingSize: size, intrinsicInsets: .zero)
                return generator(args)?.generateImage()
            }
        }
        if thumbnail { return render(small: true) }
        let large = render(small: false)
        // The large renderer may ignore a preview (no album metadata, or
        // full-size fetch pending). Never let a late preview replace full art.
        guard !file.media.previewRepresentations.isEmpty else { return large }
        let preview = Signal<UIImage?, NoError>.single(nil) |> then(render(small: true))
        let primary = Signal<UIImage?, NoError>.single(nil) |> then(large)
        return combineLatest(primary, preview)
        |> map { cover, small in cover ?? small }
        |> distinctUntilChanged(isEqual: { $0 === $1 })
    }
}
