import XCTest
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
@testable import PeerInfoCommon

final class ProfileMaterialSurfaceTests: XCTestCase {
    @MainActor
    func testSettingsRowsProjectTheCurrentThemeAndRestoreNativeCorners() throws {
        for dark in [false, true] {
            let base = makeDefaultPresentationTheme(reference: dark ? .neutralNight : .dayClassic, serviceBackgroundColor: nil)
            let native = base.list.itemBlocksBackgroundColor
            let theme = base.jerkgramSettingsSurfaceTheme()
            XCTAssertFalse(base.jerkgramTranslucentList)
            XCTAssertTrue(theme.jerkgramTranslucentList)
            XCTAssertTrue(theme.jerkgramSettingsSurfaceTheme() === theme)
            XCTAssertEqual(base.list.itemBlocksBackgroundColor, native)
            XCTAssertEqual(theme.list.itemBlocksBackgroundColor.cgColor.alpha, dark ? 0.34 : 0.26, accuracy: 0.001)
            XCTAssertEqual(theme.list.blocksBackgroundColor.cgColor.alpha, 0)
            XCTAssertEqual(theme.list.plainBackgroundColor.cgColor.alpha, 0)
            XCTAssertNil(PresentationResourcesItemList.cornersImage(base, top: false, bottom: false))
            let row = ASDisplayNode()
            row.frame = CGRect(x: 0, y: 0, width: 300, height: 56)
            let mask = ASImageNode()
            mask.frame = row.bounds.insetBy(dx: 12, dy: 0)
            row.addSubnode(mask)
            let customMask = CALayer()
            for top in [false, true] {
                for bottom in [false, true] {
                    mask.image = try XCTUnwrap(PresentationResourcesItemList.cornersImage(theme, top: top, bottom: bottom, glass: true))
                    PresentationResourcesItemList.updateTranslucentRowCorners(row)
                    let shape = try XCTUnwrap(row.layer.mask as? CAShapeLayer)
                    let path = try XCTUnwrap(shape.path)
                    XCTAssertTrue(path.contains(CGPoint(x: 150, y: 24)))
                    XCTAssertFalse(path.contains(CGPoint(x: 4, y: 24)))
                    XCTAssertEqual(path.contains(CGPoint(x: 13, y: 1)), !top)
                    XCTAssertEqual(path.contains(CGPoint(x: 13, y: 55)), !bottom)
                    XCTAssertTrue(mask.isHidden)
                    mask.image = PresentationResourcesItemList.cornersImage(base, top: top, bottom: bottom)
                    PresentationResourcesItemList.updateTranslucentRowCorners(row)
                    XCTAssertNil(row.layer.mask)
                    XCTAssertFalse(mask.isHidden)
                }
            }
            row.layer.mask = customMask
            mask.image = PresentationResourcesItemList.cornersImage(theme, top: true, bottom: true)
            PresentationResourcesItemList.updateTranslucentRowCorners(row)
            XCTAssertTrue(row.layer.mask === customMask)
        }
    }

    func testReplacedWallpaperSizeIsCheckedOnOpen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(ProfileWallpaperStill.readComplete(EngineRawMediaResourceData(path: url.path, offset: 1, size: 2, complete: true)))
        XCTAssertNil(ProfileWallpaperStill.readComplete(EngineRawMediaResourceData(path: url.path, offset: 0, size: 2, complete: false)))
        for size in [Int64(1), Int64(2)] {
            let resource = EngineMediaResource.ResourceData(path: url.path, availableSize: size, isComplete: true)
            XCTAssertEqual(ProfileWallpaperStill.readComplete(resource.mediaResourceData), size == 2 ? Data([1, 2]) : nil)
            let returned = DispatchSemaphore(value: 0)
            let token = ProfileWallpaperStill.accountImages(.single(resource), decode: { _, bytes in
                XCTAssertEqual(bytes(), size == 2 ? Data([1, 2]) : nil)
                return nil
            }).startStrict(next: { _ in returned.signal() })
            XCTAssertEqual(returned.wait(timeout: .now() + 5), .success)
            token.dispose()
        }
    }

    func testWallpaperDisposalDuringReadSkipsRasterization() {
        let resource = EngineRawMediaResourceData(path: "unused", offset: 0, size: 1, complete: true)
        let reading = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let token = ProfileWallpaperStill.images(.single(resource), read: { _ in
            reading.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            return Data([1])
        }, decode: { _, bytes in
            XCTAssertNil(bytes())
            returned.signal()
            return nil
        }).startStrict(next: { _ in XCTFail("Disposed surface received an image") })
        XCTAssertEqual(reading.wait(timeout: .now() + 5), .success)
        token.dispose()
        resume.signal()
        XCTAssertEqual(returned.wait(timeout: .now() + 5), .success)
    }

    @MainActor
    func testReusedSurfaceMovesBelowCurrentNativeContent() {
        let old = UIView()
        let surface = UIView()
        old.addSubview(surface)
        let host = UIView(frame: CGRect(x: 2, y: 3, width: 120, height: 240))
        let anchor = UIView()
        host.addSubview(anchor)
        ProfilePrimaryMaterial.mount(surface, in: host, below: anchor)
        XCTAssertTrue(old.subviews.isEmpty)
        XCTAssertEqual(surface.frame, host.bounds)
        XCTAssertEqual(host.subviews, [surface, anchor])
        host.sendSubviewToBack(anchor)
        ProfilePrimaryMaterial.mount(surface, in: host, below: anchor)
        ProfilePrimaryMaterial.mount(surface, in: host, below: anchor)
        XCTAssertEqual(host.subviews, [surface, anchor])
    }

    @MainActor
    func testSettingsImageUpdatesAreIsolatedAndDisappearWithTheList() {
        let first = ProfileSettingsImageSource()
        let other = ProfileSettingsImageSource()
        var updates = 0
        XCTAssertFalse(first.isObserved)
        let token = first.observe { updates += 1 }
        XCTAssertTrue(first.isObserved)
        other.changed()
        XCTAssertEqual(updates, 0)
        first.changed()
        XCTAssertEqual(updates, 1)
        token.dispose()
        XCTAssertFalse(first.isObserved)
        first.changed()
        XCTAssertEqual(updates, 1)
    }

    @MainActor
    func testOverlappingListsAndDetachedSettingsSource() {
        var source: ProfileSettingsImageSource? = ProfileSettingsImageSource()
        weak var weakSource = source
        var outgoing = 0
        var incoming = 0
        let first = source?.observe { outgoing += 1 }
        let second = source?.observe { incoming += 1 }
        source?.changed()
        first?.dispose()
        source?.changed()
        XCTAssertEqual(incoming, 2)
        source = nil
        XCTAssertNil(weakSource)
        XCTAssertEqual(outgoing, 1)
        XCTAssertEqual(incoming, 3)
        second?.dispose()
    }

    @MainActor
    func testLateSharedWallpaperOrAccountCanWinOnce() {
        let photo = UIImage()
        let other = UIImage()
        for sharedFirst in [false, true] {
            let shared = ValuePipe<UIImage?>()
            let account = ValuePipe<UIImage?>()
            var frames: [UIImage] = []
            let token = ProfileWallpaperStill.firstImage(shared: shared.signal(), account: account.signal()).startStrict(next: { image in
                if let image { frames.append(image) }
            })
            shared.putNext(nil)
            account.putNext(nil)
            XCTAssertTrue(frames.isEmpty)
            (sharedFirst ? shared : account).putNext(photo)
            (sharedFirst ? account : shared).putNext(other)
            XCTAssertEqual(frames.count, 1)
            XCTAssertTrue(frames.first === photo)
            token.dispose()
        }
    }

    @MainActor
    func testSharedHitSkipsAccountAndDismissalIgnoresLateImages() {
        let photo = UIImage()
        let token = ProfileWallpaperStill.firstImage(shared: .single(photo), account: Signal { _ in
            XCTFail("No account read for a shared hit")
            return EmptyDisposable
        }).startStrict(next: { XCTAssertTrue($0 === photo) })
        token.dispose()
        let shared = ValuePipe<UIImage?>()
        let account = ValuePipe<UIImage?>()
        let pending = ProfileWallpaperStill.firstImage(shared: shared.signal(), account: account.signal()).startStrict(next: { _ in
            XCTFail("Disposed observation must not present an image")
        })
        shared.putNext(nil)
        pending.dispose()
        account.putNext(photo)
        shared.putNext(photo)
    }

    func testPreparedPatternBudgetsAndSignedIntensity() {
        XCTAssertEqual(ProfilePatternOverlay.pixelSize(.zero), CGSize(width: 256, height: 512))
        XCTAssertEqual(ProfilePatternOverlay.pixelSize(CGSize(width: 2000, height: 1000)), CGSize(width: 512, height: 256))
        XCTAssertEqual(ProfilePatternOverlay.pixelSize(CGSize(width: 1, height: 99999)), CGSize(width: 1, height: 512))
        XCTAssertEqual(ProfilePatternOverlay.intensity(WallpaperSettings()), 0.5)
        for intensity: Int32 in [.min, -70, 0, 40, .max] {
            let settings = WallpaperSettings(intensity: intensity)
            XCTAssertEqual(ProfilePatternOverlay.intensity(settings), CGFloat(max(-100, min(100, intensity))) / 100)
        }
        let sizes: [Int64] = [-1, 0, 8, 16 * 1024 * 1024 + 1, .max]
        for size in sizes {
            XCTAssertNil(ProfilePatternOverlay.decode(size: size, read: {
                XCTFail("No storage access for invalid prepared sizes")
                return nil
            }, dimensions: .zero, inverted: true))
        }
        XCTAssertNil(ProfilePatternOverlay.decode(size: 12, read: { Data([0]) }, dimensions: .zero, inverted: false))
    }

    func testLocalWallpaperRejectsEmptyOversizedAndTruncatedData() {
        let sizes: [Int64] = [-1, 0, 16 * 1024 * 1024 + 1, .max]
        for size in sizes {
            XCTAssertNil(ProfileWallpaperStill.decode(size: size, read: {
                XCTFail("No storage access for invalid sizes")
                return nil
            }))
        }
        XCTAssertNil(ProfileWallpaperStill.decode(size: 12, read: { Data([0]) }))
        XCTAssertNil(ProfileWallpaperStill.decode(size: 1, read: { Data([0]) }))
        XCTAssertNil(ProfileWallpaperStill.resource(.image([], WallpaperSettings())))
        XCTAssertNil(ProfileWallpaperStill.resource(.color(0)))
    }

    @MainActor
    func testWallpaperOnlyKeepsABoundedThumbnail() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 512), format: format)
        let bytes = renderer.jpegData(withCompressionQuality: 0.9) { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1024, height: 512))
        }
        let image = try XCTUnwrap(ProfileWallpaperStill.decode(size: Int64(bytes.count), read: { bytes }))
        XCTAssertLessThanOrEqual(image.size.width, 512)
        XCTAssertEqual(image.size.width, image.size.height * 2, accuracy: 1)
    }

    @MainActor
    func testGeneratedWallpaperPreservesPaletteAndDoesNotMutateSource() throws {
        let solid = TelegramWallpaper.color(0x123456)
        XCTAssertEqual(ProfileWallpaperSurface.generated(solid, staticOnly: true), solid)
        let settings = WallpaperSettings(blur: true, motion: true, rotation: 45)
        var value = TelegramWallpaper.Gradient(id: nil, colors: [], settings: settings)
        XCTAssertNil(ProfileWallpaperSurface.generated(.gradient(value), staticOnly: false))
        for colors: [UInt32] in [[1], [1, 2], [1, 2, 3, 4]] {
            value.colors = colors
            let wallpaper = try XCTUnwrap(ProfileWallpaperSurface.generated(.gradient(value), staticOnly: true))
            guard case let .gradient(result) = wallpaper else { return XCTFail("missing gradient") }
            XCTAssertEqual(result.colors, colors)
            XCTAssertEqual(result.settings.rotation, 45)
            XCTAssertFalse(result.settings.motion)
            XCTAssertFalse(result.settings.blur)
            XCTAssertTrue(value.settings.motion)
        }
    }

    @MainActor
    func testAvatarAnimationNeedsBothAPosterAndFullEffects() {
        for mask in 0 ..< 16 {
            XCTAssertEqual(ProfileMaterialSurface.allowsAnimation(enabled: mask & 1 != 0, hasPoster: mask & 2 != 0, reduced: mask & 4 != 0, reduceMotion: mask & 8 != 0), mask == 3)
        }
    }

    @MainActor
    func testPosterOwnsTintIncludingTheFirstFrameAndReplacement() throws {
        let surface = ProfileMaterialSurface(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        let theme = makeDefaultPresentationTheme(reference: .neutralNight, serviceBackgroundColor: nil)
        let renderer = UIGraphicsImageRenderer(size: surface.bounds.size)
        func image(_ color: UIColor) -> UIImage {
            renderer.image { context in
                color.setFill()
                context.fill(surface.bounds)
            }
        }
        let gray = image(.gray), red = image(.red), blue = image(.blue)
        func update(_ photo: UIImage, _ palette: UIColor, tint: Bool = true) {
            surface.update(photo: photo, colors: (palette, palette), theme: theme, tint: tint, reduced: false)
        }
        func overlay() throws -> (CGFloat, CGFloat, CGFloat) {
            let effect = try XCTUnwrap(surface.subviews.compactMap { $0 as? UIVisualEffectView }.first)
            let ink = try XCTUnwrap(effect.contentView.backgroundColor)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            XCTAssertTrue(ink.getRed(&r, green: &g, blue: &b, alpha: &a))
            return (r, g, b)
        }
        func finishSamples() {
            let delivered = expectation(description: "Applied current poster")
            ProfilePhotoTone.queue.async {
                DispatchQueue.main.async { delivered.fulfill() }
            }
            wait(for: [delivered], timeout: 3)
        }
        for accent in [UIColor.red, .blue] {
            update(gray, accent)
            for phase in 0...1 {
                if phase == 1 { finishSamples() }
                let (r, g, b) = try overlay()
                XCTAssertEqual(r, g, accuracy: 0.003)
                XCTAssertEqual(g, b, accuracy: 0.003)
            }
        }
        update(red, .blue)
        update(blue, .red)
        finishSamples()
        let (r, _, b) = try overlay()
        XCTAssertGreaterThan(b, r)
        update(blue, .red, tint: false)
        let off = try overlay()
        XCTAssertEqual(off.0, off.2, accuracy: 0.003)
    }

    @MainActor
    func testReducedMaterialAndPageReplacement() throws {
        let surface = ProfileMaterialSurface(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        let image = try XCTUnwrap(surface.subviews.compactMap { $0 as? UIImageView }.first)
        let renderer = UIGraphicsImageRenderer(size: surface.bounds.size)
        let first = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(surface.bounds)
        }
        let second = renderer.image { context in
            UIColor.red.setFill()
            context.fill(surface.bounds)
        }
        func update(_ photo: UIImage?, reduced: Bool) {
            surface.update(photo: photo, colors: (.blue, .green), theme: defaultPresentationTheme, tint: true, reduced: reduced)
        }
        func blurCount() -> Int {
            return surface.subviews.filter { $0 is UIVisualEffectView }.count
        }

        update(first, reduced: false)
        XCTAssertTrue(image.image === first)
        XCTAssertEqual(blurCount(), 1)
        update(first, reduced: true)
        XCTAssertEqual(blurCount(), 0)
        let small = try XCTUnwrap(image.image)
        XCTAssertEqual(small.size, CGSize(width: 3, height: 3))
        update(first, reduced: true)
        XCTAssertTrue(image.image === small)
        update(second, reduced: true)
        XCTAssertFalse(image.image === small)
        XCTAssertEqual(image.image?.size, small.size)
        update(second, reduced: false)
        XCTAssertTrue(image.image === second)
        XCTAssertEqual(blurCount(), 1)
        update(nil, reduced: false)
        XCTAssertNil(image.image)
        XCTAssertEqual(blurCount(), 0)
        XCTAssertEqual(surface.layer.sublayers?.compactMap { $0 as? CAGradientLayer }.first?.isHidden, false)
    }
}
