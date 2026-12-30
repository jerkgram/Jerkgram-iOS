import Display
import Foundation
import UIKit

/// A serial decoding lane keeps catalog thumbnails, file imports and restored
/// overrides out of the compositor and bounds simultaneous ImageIO allocations.
actor TideCoverPixels {
    static let shared = TideCoverPixels()

    struct Prepared: @unchecked Sendable {
        let image: UIImage
        let width: Int
        let height: Int
    }

    func decode(_ data: Data, thumbnail: Bool = false) throws -> Prepared {
        try Task.checkCancellation()
        guard TideCoverStore.supported(data),
              let size = untrustedImagePixelSize(data),
              let target = TideEmbeddedPicture.target(for: size) else { throw TideCoverFailure.invalid }
        let edge = thumbnail ? min(192, target.width) : target.width
        guard let cg = decodeUntrustedImage(data, fittingPixelSize: CGSize(width: edge, height: edge)) else {
            throw TideCoverFailure.invalid
        }
        try Task.checkCancellation()
        return Prepared(image: UIImage(cgImage: cg), width: Int(size.width), height: Int(size.height))
    }

    // An iCloud document provider may take minutes to materialize a file.
    // Coordinate away from both the cooperative pool and the decode actor.
    private static let imports = DispatchQueue(label: "Jerkgram.Tide.CoverImport", qos: .utility)

    static func selectedFile(_ url: URL) async throws -> Data {
        let file = TideFileRead()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let data: Data = try await withCheckedThrowingContinuation { pending in
                imports.async {
                    pending.resume(with: Result { try file.read(url) })
                }
            }
            try Task.checkCancellation()
            return data
        }, onCancel: { file.cancel() })
    }
}

private final class TideFileRead: @unchecked Sendable {
    private let coordinator = NSFileCoordinator(filePresenter: nil)
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        coordinator.cancel()
    }

    private func check() throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
    }

    func read(_ url: URL) throws -> Data {
        try check()
        guard url.isFileURL else { throw TideCoverFailure.unavailable }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var read: Result<Data, Error> = .failure(TideCoverFailure.unavailable)
        coordinator.coordinate(readingItemAt: url, options: [], error: &error) { selected in
            read = Result {
                try self.check()
                let attributes = try FileManager.default.attributesOfItem(atPath: selected.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let size = attributes[.size] as? NSNumber, (12...TideCoverStore.maxBytes).contains(size.intValue) else {
                    throw TideCoverFailure.invalid
                }
                let handle = try FileHandle(forReadingFrom: selected)
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: size.intValue + 1), data.count == size.intValue else {
                    throw TideCoverFailure.unavailable
                }
                return data
            }
        }
        if let error { throw error }
        try check()
        let data = try read.get()
        guard TideCoverStore.supported(data), !TideCoverStore.redImage(data) else { throw TideCoverFailure.invalid }
        return data
    }
}
