import UIKit
import TelegramCore
import SwiftSignalKit
import AccountContext
import MediaResources
import LegacyImpl

/// Only reuse Telegram's prepared local pattern. The chat renderer would
/// start a network fetch on a miss, even with autoFetchFullSize disabled.
/// Until the mask is available the native palette remains visible.
final class ProfilePatternOverlay {
    let imageView = UIImageView()
    let resourceId: String
    let inverted: Bool
    private var observation: Disposable?

    static func intensity(_ settings: WallpaperSettings) -> CGFloat {
        return min(1.0, max(-1.0, CGFloat(settings.intensity ?? 50) / 100.0))
    }

    static func pixelSize(_ dimensions: CGSize) -> CGSize {
        let size = dimensions.width > 0 && dimensions.height > 0 && dimensions.width.isFinite && dimensions.height.isFinite ? dimensions : CGSize(width: 2000, height: 4000)
        let longest = max(size.width, size.height)
        return CGSize(width: max(1, floor(size.width / longest * 512)), height: max(1, floor(size.height / longest * 512)))
    }

    static func decode(size: Int64, read: () -> Data?, dimensions: CGSize, inverted: Bool) -> UIImage? {
        guard size > 8, let data = ProfileWallpaperStill.boundedInput(size: size, read: read),
              let mask = renderPreparedImage(data, self.pixelSize(dimensions), .clear, 1, false) else {
            return nil
        }
        if !inverted { return mask.withRenderingMode(.alwaysTemplate) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rect = CGRect(origin: .zero, size: mask.size)
        return UIGraphicsImageRenderer(size: mask.size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(rect)
            mask.draw(in: rect, blendMode: .destinationOut, alpha: 1.0)
        }
    }

    init(context: AccountContext, file: TelegramWallpaper.File, inverted: Bool) {
        let resource = file.file.resource
        self.resourceId = resource.id.stringRepresentation
        self.inverted = inverted
        self.imageView.contentMode = .scaleAspectFill
        let shared = context.sharedContext.accountManager.mediaBox
        let prepared = CachedPreparedPatternWallpaperRepresentation()
        let dimensions = file.file.dimensions?.cgSize ?? .zero
        let decode: (Int64, () -> Data?) -> UIImage? = { size, read in
            return ProfilePatternOverlay.decode(size: size, read: read, dimensions: dimensions, inverted: inverted)
        }
        self.observation = (ProfileWallpaperStill.firstImage(
            shared: ProfileWallpaperStill.images(shared.cachedResourceRepresentation(resource, representation: prepared, complete: false, fetch: false), read: ProfileWallpaperStill.readComplete, decode: decode),
            account: ProfileWallpaperStill.accountImages(context.engine.resources.cachedRepresentation(resource: EngineMediaResource(resource), representation: prepared, complete: false, fetch: false), decode: decode)
        )
        |> deliverOnMainQueue).startStrict(next: { [weak self] image in
            self?.imageView.image = image
        })
    }

    deinit {
        self.observation?.dispose()
    }
}
