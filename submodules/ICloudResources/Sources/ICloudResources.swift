import Foundation
import UIKit
import TelegramCore
import SwiftSignalKit
import Display
import Pdf
import AVFoundation
import ImageIO

public struct ICloudFileResourceId {
    public let urlData: String
    public let thumbnail: Bool
    
    public var uniqueId: String {
        if self.thumbnail {
            return "icloud-thumb-\(enginePersistentHash32(self.urlData))"
        } else {
            return "icloud-\(enginePersistentHash32(self.urlData))"
        }
    }
    
    public var hashValue: Int {
        return self.uniqueId.hashValue
    }
}

public class ICloudFileResource: TelegramMediaResource {
    public let urlData: String
    public let thumbnail: Bool
    fileprivate let expectedSize: Int64?
    
    public var size: Int64? {
        return nil
    }
    
    public init(urlData: String, thumbnail: Bool, expectedSize: Int64? = nil) {
        self.urlData = urlData
        self.thumbnail = thumbnail
        self.expectedSize = expectedSize
    }
    
    public required init(decoder: EnginePostboxDecoder) {
        self.urlData = decoder.decodeStringForKey("url", orElse: "")
        self.thumbnail = decoder.decodeBoolForKey("thumb", orElse: false)
        self.expectedSize = decoder.decodeOptionalInt64ForKey("pickedSize")
    }
    
    public func encode(_ encoder: EnginePostboxEncoder) {
        encoder.encodeString(self.urlData, forKey: "url")
        encoder.encodeBool(self.thumbnail, forKey: "thumb")
        if let expectedSize { encoder.encodeInt64(expectedSize, forKey: "pickedSize") }
    }
    
    public var id: EngineRawMediaResourceId {
        let key = ICloudFileResourceId(urlData: self.urlData, thumbnail: self.thumbnail).uniqueId
        return EngineRawMediaResourceId(key + (self.expectedSize.map { "-\($0)" } ?? ""))
    }

    public func isEqual(to: EngineRawMediaResource) -> Bool {
        if let to = to as? ICloudFileResource {
            if self.urlData != to.urlData || self.thumbnail != to.thumbnail || self.expectedSize != to.expectedSize {
                return false
            }
            return true
        } else {
            return false
        }
    }
}

public struct ICloudFileDescription {
    public struct AudioMetadata {
        public let title: String?
        public let performer: String?
        public let duration: Int
        public let hasAudioArtwork: Bool
    }
    
    public let urlData: String
    public let fileName: String
    public let fileSize: Int
    public let audioMetadata: AudioMetadata?
}

private let audioFileExtensions: Set<String> = ["mp3", "m4a", "aac", "flac"]

private func validatedAudioArtworkData(_ data: Data?) -> Data? {
    guard let data, UIImage(data: data) != nil else {
        return nil
    }
    return data
}

private func audioArtworkData(from metadataItem: AVMetadataItem) -> Data? {
    if let data = validatedAudioArtworkData(metadataItem.value(forKey: "dataValue") as? Data) {
        return data
    }
    if let data = metadataItem.value(forKey: "value") as? Data {
        return validatedAudioArtworkData(data)
    }
    if let data = metadataItem.value(forKey: "value") as? NSData {
        return validatedAudioArtworkData(data as Data)
    }
    return nil
}

private func audioArtworkData(from asset: AVURLAsset, operation: ICloudReadOperation) -> Data? {
    func firstArtworkData(in metadataItems: [AVMetadataItem]) -> Data? {
        for item in metadataItems {
            guard !operation.isCancelled else { return nil }
            if item.commonKey == AVMetadataKey.commonKeyArtwork, let data = audioArtworkData(from: item) {
                return data
            }
        }
        return nil
    }

    if let data = firstArtworkData(in: asset.commonMetadata) {
        return data
    }

    for format in asset.availableMetadataFormats {
        guard !operation.isCancelled else { return nil }
        if let data = firstArtworkData(in: asset.metadata(forFormat: format)) {
            return data
        }
    }

    return nil
}

private func needsProviderDownload(_ url: URL) -> Bool {
    guard let status = (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus else {
        return false
    }
    return status != .current
}

private func descriptionWithUrl(_ url: URL, original: URL, maximumBytes: Int64?, operation: ICloudReadOperation) -> ICloudFileDescription? {
    if #available(iOSApplicationExtension 9.0, iOS 9.0, *) {
        // The URL in the accessor may only live until the accessor returns.
        // Persist the picker URL, not a provider's transient read location.
        guard !operation.isCancelled, url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile != false, values.isSymbolicLink != true, let fileSize = values.fileSize, fileSize >= 0,
              let urlData = (try? original.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil))
                ?? (try? original.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)) else {
            return nil
        }
        let fileName = original.lastPathComponent
        var audioMetadata: ICloudFileDescription.AudioMetadata?
        let fileExtension = original.pathExtension.lowercased()
        var hasAudioArtwork = false
        let audioAsset: AVURLAsset?
        // Return the size for the existing Premium limit alert without
        // parsing an attachment the account cannot send.
        defer { operation.releaseAsset() }
        if audioFileExtensions.contains(fileExtension), fileExtension != "aac",
           maximumBytes.map({ fileSize <= $0 }) ?? true {
            guard let asset = operation.openAsset(url) else { return nil }
            audioAsset = asset
            hasAudioArtwork = audioArtworkData(from: asset, operation: operation) != nil
            guard !operation.isCancelled else { return nil }
        } else {
            audioAsset = nil
        }
        if ["mp3", "m4a"].contains(fileExtension), let asset = audioAsset {
            let title = AVMetadataItem.metadataItems(from: asset.commonMetadata, withKey: AVMetadataKey.commonKeyTitle, keySpace: AVMetadataKeySpace.common).first?.stringValue
            let performer = AVMetadataItem.metadataItems(from: asset.commonMetadata, withKey: AVMetadataKey.commonKeyArtist, keySpace: AVMetadataKeySpace.common).first?.stringValue
            let duration = CMTimeGetSeconds(asset.duration)
            if duration.isFinite && duration > 0 && duration < Double(Int.max) {
                audioMetadata = ICloudFileDescription.AudioMetadata(title: title, performer: performer, duration: Int(duration), hasAudioArtwork: hasAudioArtwork)
            }
        } else if fileExtension == "flac", let asset = audioAsset {
            var title: String?
            var performer: String?
            let vorbisComment = AVMetadataFormat(rawValue: "org.xiph.vorbis-comment")
            if asset.availableMetadataFormats.contains(vorbisComment) {
                let items = asset.metadata(forFormat: vorbisComment)
                for item in items {
                    if item.commonKey == AVMetadataKey.commonKeyTitle {
                        title = item.stringValue
                    }
                    if item.commonKey == AVMetadataKey.commonKeyArtist {
                        performer = item.stringValue
                    }
                }
            }
            let duration = CMTimeGetSeconds(asset.duration)
            if duration.isFinite && duration > 0 && duration < Double(Int.max) {
                audioMetadata = ICloudFileDescription.AudioMetadata(title: title, performer: performer, duration: Int(duration), hasAudioArtwork: hasAudioArtwork)
            }
        }
        
        let result = ICloudFileDescription(
            urlData: urlData.base64EncodedString(),
            fileName: fileName,
            fileSize: fileSize,
            audioMetadata: audioMetadata
        )
        
        return result
    } else {
        return nil
    }
}

// A provider can wait for iCloud, and even a resident audio file can take
// time to parse. Keep both paths off the caller's queue. A blocked copy
// must not prevent local metadata or a thumbnail for another selection.
private func iCloudQueue(_ name: String, limit: Int) -> OperationQueue {
    let queue = OperationQueue()
    queue.name = name
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = limit
    return queue
}

private let fileDescriptionQueue = iCloudQueue("Telegram.iCloud.Metadata", limit: 3)
private let fileTransferQueue = iCloudQueue("Telegram.iCloud.Copy", limit: 2)

private final class ICloudReadOperation: Operation, @unchecked Sendable {
    private let task: Atomic<((ICloudReadOperation) -> Void)?>
    private let coordinator = Atomic<NSFileCoordinator?>(value: nil)
    private let asset = Atomic<AVURLAsset?>(value: nil)

    init(_ body: @escaping (ICloudReadOperation) -> Void) {
        self.task = Atomic(value: body)
        super.init()
    }

    override func main() {
        autoreleasepool {
            guard let body = self.task.swap(nil), !self.isCancelled else { return }
            body(self)
        }
    }

    override func cancel() {
        super.cancel()
        // Drop queued subscribers immediately, even behind a stalled provider.
        _ = self.task.swap(nil)
        self.asset.with { $0 }?.cancelLoading()
        self.coordinator.with { $0 }?.cancel()
    }

    func openAsset(_ url: URL) -> AVURLAsset? {
        guard !self.isCancelled else { return nil }
        let source = AVURLAsset(url: url)
        _ = self.asset.swap(source)
        guard !self.isCancelled else { source.cancelLoading(); return nil }
        return source
    }

    func releaseAsset() {
        _ = self.asset.swap(nil)
    }

    func read<T>(_ url: URL, stale: Bool = false, requireAccess: Bool = false, _ body: @escaping (URL) -> T?) -> T? {
        guard url.isFileURL, !self.isCancelled else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let download = needsProviderDownload(url)
        // A description can yield a valid bookmark without passing access(2).
        // Fetch still requires the original permission or a provider download.
        guard !self.isCancelled, !requireAccess || scoped || download || FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        if !stale, !download, let result = body(url) {
            return self.isCancelled ? nil : result
        }
        let reader = NSFileCoordinator(filePresenter: nil)
        _ = self.coordinator.swap(reader)
        defer { _ = self.coordinator.swap(nil) }
        guard !self.isCancelled else { return nil }
        var error: NSError?
        var result: T?
        reader.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { readable in
            guard readable.isFileURL, !self.isCancelled else { return }
            // Never retain an accessor URL after the provider relinquishes it.
            result = body(readable)
        }
        return error == nil && !self.isCancelled ? result : nil
    }
}

public func iCloudFileDescription(_ url: URL, maximumBytes: Int64? = nil) -> Signal<ICloudFileDescription?, NoError> {
    return Signal { subscriber in
        let work = ICloudReadOperation { operation in
            let description = operation.read(url) { readable in
                descriptionWithUrl(readable, original: url, maximumBytes: maximumBytes, operation: operation)
            }
            guard !operation.isCancelled else { return }
            // Always settle a failed element so the ordered batch can fail as a whole.
            subscriber.putNext(description)
            subscriber.putCompletion()
        }
        fileDescriptionQueue.addOperation(work)
        return ActionDisposable { work.cancel() }
    }
}

private func thumbnailData(_ url: URL, original: URL, operation: ICloudReadOperation) -> Data? {
    guard !operation.isCancelled else { return nil }
    let source: CGImageSource?
    let audio = audioFileExtensions.contains(original.pathExtension.lowercased())
    if audio {
        defer { operation.releaseAsset() }
        guard let asset = operation.openAsset(url),
              let data = audioArtworkData(from: asset, operation: operation) else { return nil }
        source = CGImageSourceCreateWithData(data as CFData, nil)
    } else {
        source = CGImageSourceCreateWithURL(url as CFURL, nil)
    }
    guard !operation.isCancelled else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 256
    ]
    if let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
        guard !operation.isCancelled else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.5)
    }
    if !audio, !operation.isCancelled, let image = generatePdfPreviewImage(url: url, size: CGSize(width: 256, height: 256)) {
        return image.jpegData(compressionQuality: 0.5)
    }
    return nil
}

// Open an empty private destination exclusively. No source path, bookmark,
// hard link or provider callback is passed on to the MediaBox data queue.
private func stagedICloudFile(_ name: String, size: Int64, operation: ICloudReadOperation, writeContents: (Int32) -> Bool) -> EngineTempBoxFile? {
    guard !operation.isCancelled, let file = EngineTempBox.shared.protectedTempFile(fileName: name) else { return nil }
    let output = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard output >= 0 else { return nil }
    var ready = false
    do {
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
        ready = !operation.isCancelled && writeContents(output)
    } catch {
        ready = false
    }
    var held = stat(), current = stat()
    let intact = ready && fstat(output, &held) == 0 && held.st_size == size && held.st_nlink == 1 &&
        lstat(file.path, &current) == 0 && current.st_mode & S_IFMT == S_IFREG &&
        current.st_dev == held.st_dev && current.st_ino == held.st_ino
    guard close(output) == 0, intact, !operation.isCancelled else { return nil }
    return file
}

private func writeICloudBytes(_ bytes: UnsafeRawBufferPointer, to output: Int32, operation: ICloudReadOperation) -> Bool {
    guard let base = bytes.baseAddress else { return bytes.isEmpty }
    var index = 0
    while index < bytes.count {
        guard !operation.isCancelled else { return false }
        let count = write(output, base.advanced(by: index), bytes.count - index)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { return false }
        index += count
    }
    return true
}

private func copyICloudBytes(_ input: Int32, to output: Int32, size: Int64, operation: ICloudReadOperation) -> Bool {
    var remaining = size
    var buffer = Data(count: Int(min(size, 1_048_576)))
    return buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
        while remaining > 0 {
            guard !operation.isCancelled, let address = bytes.baseAddress else { return false }
            let count = read(input, address, Int(min(remaining, Int64(bytes.count))))
            if count < 0 && errno == EINTR { continue }
            guard count > 0,
                  writeICloudBytes(UnsafeRawBufferPointer(start: address, count: count), to: output, operation: operation) else { return false }
            remaining -= Int64(count)
        }
        var info = stat()
        return fstat(input, &info) == 0 && info.st_size == size
    }
}

private enum ICloudPreparation {
    case ready(EngineTempBoxFile)
    case failed
}

private func prepareICloudFile(_ url: URL, original: URL, resource: ICloudFileResource, operation: ICloudReadOperation) -> ICloudPreparation? {
    // Retry an inaccessible source through its provider. Do not retry an
    // oversized file, failed write or failed file protection as a download.
    let input = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard input >= 0 else { return nil }
    defer { _ = close(input) }
    var info = stat()
    guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { return .failed }
    let size = Int64(info.st_size)
    if let expected = resource.expectedSize, expected != size { return .failed }
    let result: EngineTempBoxFile?
    if resource.thumbnail {
        // A readable document (e.g. a locked PDF) may have no preview.
        // Preserve the empty-thumbnail result expected by older uploads.
        let data = thumbnailData(url, original: original, operation: operation) ?? Data()
        result = stagedICloudFile("thumb.jpg", size: Int64(data.count), operation: operation) { output in
            data.withUnsafeBytes { writeICloudBytes($0, to: output, operation: operation) }
        }
    } else {
        result = stagedICloudFile("document", size: size, operation: operation) { output in
            copyICloudBytes(input, to: output, size: size, operation: operation)
        }
    }
    return result.map(ICloudPreparation.ready) ?? .failed
}

public func fetchICloudFileResource(resource: ICloudFileResource) -> Signal<EngineMediaResourceDataFetchResult, EngineMediaResourceDataFetchError> {
    return Signal { subscriber in
        subscriber.putNext(.reset)
        let work = ICloudReadOperation { operation in
            var stale = false
            guard let data = Data(base64Encoded: resource.urlData),
                  let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else {
                subscriber.putError(.generic)
                return
            }
            let prepared = operation.read(url, stale: stale, requireAccess: true) { readable in
                prepareICloudFile(readable, original: url, resource: resource, operation: operation)
            }
            guard !operation.isCancelled else { return }
            guard case let .ready(file)? = prepared else {
                subscriber.putError(.generic)
                return
            }
            subscriber.putNext(.moveTempFile(file: file))
            subscriber.putCompletion()
        }
        (resource.thumbnail ? fileDescriptionQueue : fileTransferQueue).addOperation(work)
        return ActionDisposable { work.cancel() }
    }
}
