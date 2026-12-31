import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MtProtoKit
import Display
import AccountContext
import Pdf
import LocalMediaResources
import AVFoundation
import LegacyComponents
import ShareItemsImpl
import UIKit
import SSignalKit

public enum UnpreparedShareItemContent {
    case contact(DeviceContactExtendedData)
}

public enum PreparedShareItemContent {
    case text(String)
    case media(StandaloneUploadMediaResult)
}

public enum PreparedShareItem {
    case preparing(Bool)
    case progress(Float)
    case userInteractionRequired(UnpreparedShareItemContent)
    case done(PreparedShareItemContent)
}

public enum PreparedShareItems {
    case preparing(Bool)
    case progress(Float)
    case userInteractionRequired([UnpreparedShareItemContent])
    case done([PreparedShareItemContent])
}

private func validShareDimensions(_ size: CGSize) -> Bool {
    let range = CGFloat(1.0) ... CGFloat(Int32.max)
    return range.contains(size.width) && range.contains(size.height)
}

private func scalePhotoImage(_ image: UIImage, dimensions: CGSize) -> UIImage? {
    guard validShareDimensions(dimensions) else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    let renderer = UIGraphicsImageRenderer(size: dimensions, format: format)
    return renderer.image { _ in
        image.draw(in: CGRect(origin: .zero, size: dimensions))
    }
}

public enum PreparedShareItemError {
    case generic
    case fileTooBig(Int64)
}

// A provider owes one value. An error or completion before that value must stop
// the whole batch, otherwise the next attachment can silently take its place.
private func shareProviderResult<T>(_ source: MTSignal?, decode: @escaping (Any?) -> T?) -> Signal<T, PreparedShareItemError> {
    guard let source else { return .fail(.generic) }
    return Signal { subscriber in
        let finished = Atomic(value: false)
        let resolve: (Any?) -> Void = { value in
            guard !finished.swap(true) else { return }
            guard let result = decode(value) else {
                subscriber.putError(.generic)
                return
            }
            subscriber.putNext(result)
            subscriber.putCompletion()
        }
        let disposable = source.start(next: { resolve($0) }, error: { _ in resolve(nil) }, completed: { resolve(nil) })
        return ActionDisposable {
            let _ = finished.swap(true)
            disposable?.dispose()
        }
    }
}

// A nil preparation rejects a malformed attachment before subscribing to any uploads.
private func preparedShareItem(postbox: Postbox, network: Network, to peerId: PeerId, value: [String: Any]) -> Signal<PreparedShareItem, PreparedShareItemError>? {
    if let imageData = value["scaledImageData"] as? Data, let dimensions = value["scaledImageDimensions"] as? NSValue {
        guard !imageData.isEmpty, strcmp(dimensions.objCType, NSValue(cgSize: .zero).objCType) == 0 else {
            return nil
        }
        let dimensionsSize = dimensions.cgSizeValue
        guard validShareDimensions(dimensionsSize) else { return nil }
        return .single(.preparing(true))
        |> then(
            standaloneUploadedImage(postbox: postbox, network: network, peerId: peerId, text: "", source: .data(imageData), dimensions: PixelDimensions(width: Int32(dimensionsSize.width), height: Int32(dimensionsSize.height)))
            |> mapError { _ -> PreparedShareItemError in
                return .generic
            }
            |> mapToSignal { event -> Signal<PreparedShareItem, PreparedShareItemError> in
                switch event {
                    case let .progress(value):
                        return .single(.progress(value))
                    case let .result(media):
                        return .single(.done(.media(media)))
                }
            }
        )
    } else if let image = value["image"] as? UIImage {
        let nativeImageSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let dimensions = nativeImageSize.fitted(CGSize(width: 1280.0, height: 1280.0))
        if let scaledImage = scalePhotoImage(image, dimensions: dimensions), let imageData = scaledImage.jpegData(compressionQuality: 0.52), !imageData.isEmpty {
            return .single(.preparing(true))
            |> then(
                standaloneUploadedImage(postbox: postbox, network: network, peerId: peerId, text: "", source: .data(imageData), dimensions: PixelDimensions(width: Int32(dimensions.width), height: Int32(dimensions.height)))
                |> mapError { _ -> PreparedShareItemError in
                    return .generic
                }
                |> mapToSignal { event -> Signal<PreparedShareItem, PreparedShareItemError> in
                    switch event {
                        case let .progress(value):
                            return .single(.progress(value))
                        case let .result(media):
                            return .single(.done(.media(media)))
                    }
                }
            )
        } else {
            return nil
        }
    } else if let asset = value["video"] as? AVURLAsset {
        var flags: TelegramMediaVideoFlags = [.supportsStreaming]
        let sendAsInstantRoundVideo = value["isRoundMessage"] as? Bool ?? false
        var adjustments: TGVideoEditAdjustments? = nil
        if sendAsInstantRoundVideo {
            flags.insert(.instantRoundVideo)
            
            if let width = value["width"] as? CGFloat, let height = value["height"] as? CGFloat {
                let size = CGSize(width: width, height: height)
                guard validShareDimensions(size) else { return nil }
                
                var cropRect = CGRect(origin: CGPoint(), size: size)
                if abs(width - height) < CGFloat.ulpOfOne {
                    cropRect = cropRect.insetBy(dx: 13.0, dy: 13.0)
                    cropRect = cropRect.offsetBy(dx: 2.0, dy: 3.0)
                } else {
                    let shortestSide = min(size.width, size.height)
                    cropRect = CGRect(x: (size.width - shortestSide) / 2.0, y: (size.height - shortestSide) / 2.0, width: shortestSide, height: shortestSide)
                }

                adjustments = TGVideoEditAdjustments(originalSize: size, cropRect: cropRect, cropOrientation: .up, cropRotation: 0.0, cropLockedAspectRatio: 1.0, cropMirrored: false, trimStartValue: 0.0, trimEndValue: 0.0, toolValues: nil, paintingData: nil, sendAsGif: false, preset: TGMediaVideoConversionPresetVideoMessage)
            }
        }

        func loadValues(_ avAsset: AVURLAsset) -> Signal<AVURLAsset, PreparedShareItemError> {
            return Signal { subscriber in
                avAsset.loadValuesAsynchronously(forKeys: ["tracks", "duration", "playable"]) {
                    guard avAsset.statusOfValue(forKey: "tracks", error: nil) == .loaded,
                          avAsset.statusOfValue(forKey: "duration", error: nil) == .loaded else {
                        subscriber.putError(.generic)
                        return
                    }
                    subscriber.putNext(avAsset)
                    subscriber.putCompletion()
                }
                return EmptyDisposable
            }
        }
        
        func getThumbnail(_ avAsset: AVURLAsset) -> Signal<UIImage?, NoError> {
            return Signal { subscriber in
                let imageGenerator = AVAssetImageGenerator(asset: asset)
                imageGenerator.appliesPreferredTrackTransform = true
                imageGenerator.maximumSize = CGSize(width: 640, height: 640)
                imageGenerator.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: 0, preferredTimescale: CMTimeScale(30.0)))]) { _, image, _, _, _ in
                    subscriber.putNext(image.flatMap { UIImage(cgImage: $0) })
                    subscriber.putCompletion()
                }
                return ActionDisposable {
                    imageGenerator.cancelAllCGImageGeneration()
                }
            }
            
        }
        
        return .single(.preparing(true))
        |> then(
            loadValues(asset)
            |> mapToSignal { asset -> Signal<PreparedShareItem, PreparedShareItemError> in
                return getThumbnail(asset)
                |> castError(PreparedShareItemError.self)
                |> mapToSignal { thumbnail -> Signal<PreparedShareItem, PreparedShareItemError> in
                    let preset = adjustments?.preset ?? TGMediaVideoConversionPresetCompressedMedium
                    let originalSize = asset.originalSize
                    guard validShareDimensions(originalSize) else { return .fail(.generic) }
                    let finalDimensions = TGMediaVideoConverter.dimensions(for: originalSize, adjustments: adjustments, preset: preset)
                    var finalDuration = CMTimeGetSeconds(asset.duration)
                    
                    var resourceAdjustments: VideoMediaResourceAdjustments?
                    if let adjustments = adjustments {
                        if adjustments.trimApplied() {
                            finalDuration = adjustments.trimEndValue - adjustments.trimStartValue
                        }
                        
                        if let dict = adjustments.dictionary(), let data = try? NSKeyedArchiver.archivedData(withRootObject: dict, requiringSecureCoding: false) {
                            let adjustmentsData = MemoryBuffer(data: data)
                            let digest = MemoryBuffer(data: adjustmentsData.md5Digest())
                            resourceAdjustments = VideoMediaResourceAdjustments(data: adjustmentsData, digest: digest, isStory: false)
                        }
                    }
                    
                    guard validShareDimensions(finalDimensions), finalDuration.isFinite, finalDuration > 0 else {
                        return .fail(.generic)
                    }
                    let estimatedSize = TGMediaVideoConverter.estimatedSize(for: preset, duration: finalDuration, hasAudio: true)
                    
                    let thumbnailData = thumbnail?.jpegData(compressionQuality: 0.6)
                    
                    let resource = LocalFileVideoMediaResource(randomId: Int64.random(in: Int64.min ... Int64.max), path: asset.url.path, adjustments: resourceAdjustments)
                    return standaloneUploadedFile(postbox: postbox, network: network, peerId: peerId, text: "", source: .resource(.standalone(resource: resource)), thumbnailData: thumbnailData, mimeType: "video/mp4", attributes: [.Video(duration: finalDuration, size: PixelDimensions(width: Int32(finalDimensions.width), height: Int32(finalDimensions.height)), flags: flags, preloadSize: nil, coverTime: 0.0, videoCodec: nil)], hintFileIsLarge: estimatedSize > 10 * 1024 * 1024)
                    |> mapError { _ -> PreparedShareItemError in
                        return .generic
                    }
                    |> mapToSignal { event -> Signal<PreparedShareItem, PreparedShareItemError> in
                        switch event {
                            case let .progress(value):
                                return .single(.progress(value))
                            case let .result(media):
                                return .single(.done(.media(media)))
                        }
                    }
                }
            }
        )
    } else if let data = value["data"] as? Data {
        guard !data.isEmpty else { return nil }
        let fileName = value["fileName"] as? String
        let mimeType = (value["mimeType"] as? String) ?? "application/octet-stream"
        
        var treatAsFile = false
        if let boolValue = value["treatAsFile"] as? Bool, boolValue {
            treatAsFile = true
        }
        
        if !treatAsFile, let image = UIImage(data: data) {
            var isGif = false
            if data.count >= 10 {
                data.withUnsafeBytes { buffer -> Void in
                    guard let bytes = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return
                    }
                    if bytes.advanced(by: 0).pointee == 71 // G
                    && bytes.advanced(by: 1).pointee == 73 // I
                    && bytes.advanced(by: 2).pointee == 70 // F
                    && bytes.advanced(by: 3).pointee == 56 // 8
                    {
                        isGif = true
                    }
                }
            }
            if isGif {
                guard validShareDimensions(image.size) else { return nil }
                #if DEBUG
                let signal = SSignal(generator: { _ in
                    return SBlockDisposable(block: {})
                })
                let _ = signal.start(next: nil, error: nil, completed: nil)
                #endif
                
                let convertedData = Signal<(Data, CGSize, Double, Bool), NoError> { subscriber in
                    let useOriginal = {
                        subscriber.putNext((data, image.size, 0, false))
                        subscriber.putCompletion()
                    }
                    let signalDisposable = TGGifConverter.convertGif(toMp4: data).start(next: { next in
                        if let result = next as? NSDictionary, let path = result["path"] as? String,
                           let convertedData = try? Data(contentsOf: URL(fileURLWithPath: path)), !convertedData.isEmpty,
                           let duration = result["duration"] as? Double, duration.isFinite, duration > 0 {
                            subscriber.putNext((convertedData, image.size, duration, true))
                            subscriber.putCompletion()
                        } else {
                            useOriginal()
                        }
                    }, error: { _ in useOriginal() }, completed: useOriginal)
                    return ActionDisposable {
                        signalDisposable?.dispose()
                    }
                }
                
                return .single(.preparing(true))
                |> then(
                    convertedData
                    |> castError(PreparedShareItemError.self)
                    |> mapToSignal { data, dimensions, duration, converted in
                        var attributes: [TelegramMediaFileAttribute] = []
                        let mimeType: String
                        if converted {
                            mimeType = "video/mp4"
                            attributes = [.Video(duration: duration, size: PixelDimensions(width: Int32(dimensions.width), height: Int32(dimensions.height)), flags: [.supportsStreaming], preloadSize: nil, coverTime: nil, videoCodec: nil), .Animated, .FileName(fileName: "animation.mp4")]
                        } else {
                            mimeType = "animation/gif"
                            attributes = [.ImageSize(size: PixelDimensions(width: Int32(dimensions.width), height: Int32(dimensions.height))), .Animated, .FileName(fileName: fileName ?? "animation.gif")]
                        }
                        return standaloneUploadedFile(postbox: postbox, network: network, peerId: peerId, text: "", source: .data(data), mimeType: mimeType, attributes: attributes, hintFileIsLarge: data.count > 10 * 1024 * 1024)
                        |> mapError { _ -> PreparedShareItemError in
                            return .generic
                        }
                        |> mapToSignal { event -> Signal<PreparedShareItem, PreparedShareItemError> in
                            switch event {
                                case let .progress(value):
                                    return .single(.progress(value))
                                case let .result(media):
                                    return .single(.done(.media(media)))
                            }
                        }
                    }
                )
            } else {
                let dimensions = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale).fitted(CGSize(width: 1280.0, height: 1280.0))
                guard let scaledImage = scalePhotoImage(image, dimensions: dimensions),
                      let imageData = scaledImage.jpegData(compressionQuality: 0.54), !imageData.isEmpty else {
                    return nil
                }
                return .single(.preparing(true))
                |> then(
                    standaloneUploadedImage(postbox: postbox, network: network, peerId: peerId, text: "", source: .data(imageData), dimensions: PixelDimensions(width: Int32(scaledImage.size.width), height: Int32(scaledImage.size.height)))
                    |> mapError { _ -> PreparedShareItemError in
                        return .generic
                    }
                    |> mapToSignal { event -> Signal<PreparedShareItem, PreparedShareItemError> in
                        switch event {
                            case let .progress(value):
                                return .single(.progress(value))
                            case let .result(media):
                                return .single(.done(.media(media)))
                        }
                    }
                )
            }
        } else {
            var thumbnailData: Data?
            if mimeType == "application/pdf", let image = generatePdfPreviewImage(data: data, size: CGSize(width: 256.0, height: 256.0)), let jpegData = image.jpegData(compressionQuality: 0.5) {
                thumbnailData = jpegData
            }
            
            let long = data.count > Int32(1.5 * 1024 * 1024)
            return .single(.preparing(long))
            |> then(
                standaloneUploadedFile(postbox: postbox, network: network, peerId: peerId, text: "", source: .data(data), thumbnailData: thumbnailData, mimeType: mimeType, attributes: [.FileName(fileName: fileName ?? "file")], hintFileIsLarge: data.count > 10 * 1024 * 1024)
                |> mapError { _ -> PreparedShareItemError in
                    return .generic
                }
                |> mapToSignal { event -> Signal<PreparedShareItem, PreparedShareItemError> in
                    switch event {
                        case let .progress(value):
                            return .single(.progress(value))
                        case let .result(media):
                            return .single(.done(.media(media)))
                    }
                }
            )
        }
    } else if let url = value["audio"] as? URL {
        if let audioData = try? Data(contentsOf: url, options: [.mappedIfSafe]), !audioData.isEmpty {
            let fileName = url.lastPathComponent
            let duration = (value["duration"] as? NSNumber)?.doubleValue ?? 0.0
            guard duration >= 0.0, duration < Double(Int.max) else { return nil }
            let isVoice = ((value["isVoice"] as? NSNumber)?.boolValue ?? false)
            let title = value["title"] as? String
            let artist = value["artist"] as? String
            let mimeType = value["mimeType"] as? String ?? "audio/ogg"
            
            var waveform: MemoryBuffer?
            if let waveformData = TGItemProviderSignals.audioWaveform(url) {
                waveform = MemoryBuffer(data: waveformData)
            }
            
            let long = audioData.count > Int32(1.5 * 1024 * 1024)
            return .single(.preparing(long))
            |> then(
                standaloneUploadedFile(postbox: postbox, network: network, peerId: peerId, text: "", source: .data(audioData), mimeType: mimeType, attributes: [.Audio(isVoice: isVoice, duration: Int(duration), title: title, performer: artist, waveform: waveform?.makeData()), .FileName(fileName: fileName)], hintFileIsLarge: audioData.count > 10 * 1024 * 1024)
                |> mapError { _ -> PreparedShareItemError in
                    return .generic
                }
                |> mapToSignal { event -> Signal<PreparedShareItem, PreparedShareItemError> in
                    switch event {
                        case let .progress(value):
                            return .single(.progress(value))
                        case let .result(media):
                            return .single(.done(.media(media)))
                    }
                }
            )
        } else {
            return nil
        }
    } else if let text = value["text"] as? String {
        guard !text.isEmpty else { return nil }
        return .single(.preparing(false))
        |> then(
            .single(.done(.text(text)))
        )
    } else if let url = value["url"] as? URL {
        guard !url.absoluteString.isEmpty else { return nil }
        if TGShareLocationSignals.isLocationURL(url) {
            let location = shareProviderResult(TGShareLocationSignals.locationMessageContent(for: url)) { value -> PreparedShareItem? in
                if let value = value as? TGShareLocationResult {
                    let venue = value.title.map { MapVenue(title: $0, address: value.address, provider: value.provider, id: value.venueId, type: value.venueType) }
                    let media = TelegramMediaMap(latitude: value.latitude, longitude: value.longitude, heading: nil, accuracyRadius: nil, venue: venue, liveBroadcastingTimeout: nil, liveProximityNotificationRadius: nil)
                    return .done(.media(.media(.standalone(media: media))))
                } else if let text = value as? String, !text.isEmpty {
                    return .done(.text(text))
                }
                return nil
            }
            return .single(.preparing(false)) |> then(location)
        } else {
            return .single(.preparing(false))
            |> then(
                .single(.done(.text(url.absoluteString)))
            )
        }
    } else if let vcard = value["contact"] as? Data, let contactData = DeviceContactExtendedData(vcard: vcard) {
        return .single(.userInteractionRequired(.contact(contactData)))
    } else {
        return nil
    }
}

public func preparedShareItems(postbox: Postbox, network: Network, to peerId: PeerId, dataItems: [MTSignal]) -> Signal<PreparedShareItems, PreparedShareItemError> {
    guard !dataItems.isEmpty else { return .fail(.generic) }
    // Queue providers in selection order without building a nested chain of
    // subscriptions or copying every preceding attachment on each response.
    let requests = Signal<Signal<[String: Any], PreparedShareItemError>, PreparedShareItemError> { subscriber in
        for dataItem in dataItems {
            subscriber.putNext(shareProviderResult(dataItem) { value in
                guard let item = value as? [String: Any], !item.isEmpty else { return nil }
                return item
            })
        }
        subscriber.putCompletion()
        return EmptyDisposable
    }
    let shareItems = Signal<[[String: Any]], PreparedShareItemError> { subscriber in
        var items: [[String: Any]] = []
        items.reserveCapacity(dataItems.count)
        return (requests |> queue).start(next: { items.append($0) }, error: subscriber.putError, completed: {
            guard items.count == dataItems.count else {
                subscriber.putError(.generic)
                return
            }
            subscriber.putNext(items)
            subscriber.putCompletion()
        })
    }
    |> mapToSignal { items -> Signal<[PreparedShareItem], PreparedShareItemError> in
        // The confirmation screen handles one contact. Never send just that
        // contact when the user selected other attachments as well.
        if items.count > 1 && items.contains(where: { $0["contact"] != nil }) {
            return .fail(.generic)
        }
        var preparations: [Signal<PreparedShareItem, PreparedShareItemError>] = []
        preparations.reserveCapacity(items.count)
        for value in items {
            guard let preparation = preparedShareItem(postbox: postbox, network: network, to: peerId, value: value) else {
                return .fail(.generic)
            }
            preparations.append(Signal { subscriber in
                return preparation.start(next: { item in
                    subscriber.putNext(item)
                    switch item {
                    case .done, .userInteractionRequired:
                        subscriber.putCompletion()
                    case .preparing, .progress:
                        break
                    }
                }, error: subscriber.putError, completed: {
                    // A finished upload with no result must not end the share successfully.
                    subscriber.putError(.generic)
                })
            })
        }
        return combineLatest(preparations)
    }
        
    return shareItems
    |> map { items -> PreparedShareItems in
        var result: [PreparedShareItemContent] = []
        var progresses: [Float] = []
        for item in items {
            switch item {
            case .preparing:
                // One status stands for all items: any item that shows upload progress makes it the long one.
                return .preparing(items.contains(where: { item in
                    if case .preparing(true) = item {
                        return true
                    } else {
                        return false
                    }
                }))
            case let .progress(value):
                progresses.append(value)
            case let .userInteractionRequired(value):
                return .userInteractionRequired([value])
            case let .done(content):
                result.append(content)
                progresses.append(1.0)
            }
        }
        if result.count == items.count {
            return .done(result)
        } else {
            let value = progresses.reduce(0.0, +) / Float(progresses.count)
            return .progress(value)
        }
    }
    |> distinctUntilChanged(isEqual: { lhs, rhs in
        if case .preparing = lhs, case .preparing = rhs {
            return true
        } else {
            return false
        }
    })
}

/// What a shared item counts as when deciding whether the items go out as albums.
enum ShareItemGroupingKind: Equatable {
    /// A photo or a video.
    case visualMedia
    case music
    case file
    /// A round video message, voice message, GIF, sticker or non-file media (a location): never part of an album.
    case standalone
    case text
}

func shareItemGroupingKind(_ item: PreparedShareItemContent) -> ShareItemGroupingKind {
    switch item {
    case .text:
        return .text
    case let .media(.media(reference)):
        if reference.media is TelegramMediaImage {
            return .visualMedia
        } else if let file = reference.media as? TelegramMediaFile {
            // A GIF is converted to an animated mp4, which is a video as well: check for it first.
            if file.isInstantVideo || file.isVoice || file.isAnimated || file.isSticker {
                return .standalone
            } else if file.isVideo {
                return .visualMedia
            } else if file.isMusic {
                return .music
            } else if let fileName = file.fileName?.lowercased(), fileName.hasSuffix(".mp3") || fileName.hasSuffix(".m4a") {
                return .music
            } else {
                return .file
            }
        } else {
            return .standalone
        }
    }
}

/// The grouping key of each item: several photos and videos (no music or files among them), several music files, or
/// several other files go out as albums of up to 10, in order; any other mix has no keys. Text and standalone items
/// (a GIF, sticker, round video…) never have one and are sent alone; an album does not span them, the items after one
/// start a new album.
func shareItemGroupingKeys(kinds: [ShareItemGroupingKind], makeKey: () -> Int64) -> [Int64?] {
    var visualMediaCount = 0
    var musicCount = 0
    var fileCount = 0
    for kind in kinds {
        switch kind {
        case .visualMedia:
            visualMediaCount += 1
        case .music:
            musicCount += 1
        case .file:
            fileCount += 1
        case .standalone, .text:
            break
        }
    }
    
    let isGrouped: Bool
    if visualMediaCount > 1 && musicCount == 0 && fileCount == 0 {
        isGrouped = true
    } else if visualMediaCount == 0 && ((musicCount > 1 && fileCount == 0) || (musicCount == 0 && fileCount > 1)) {
        isGrouped = true
    } else {
        isGrouped = false
    }
    
    var result: [Int64?] = []
    guard isGrouped else {
        return kinds.map { _ in nil }
    }
    var groupingKey = makeKey()
    var albumCount = 0
    for kind in kinds {
        switch kind {
        case .text, .standalone:
            result.append(nil)
            if albumCount != 0 {
                groupingKey = makeKey()
                albumCount = 0
            }
        case .visualMedia, .music, .file:
            if albumCount == 10 {
                groupingKey = makeKey()
                albumCount = 0
            }
            result.append(groupingKey)
            albumCount += 1
        }
    }
    return result
}

public func sentShareItems(accountPeerId: PeerId, postbox: Postbox, network: Network, stateManager: AccountStateManager, auxiliaryMethods: AccountAuxiliaryMethods, to peerIds: [PeerId], threadIds: [PeerId: Int64], requireStars: [PeerId: StarsAmount], items: [PreparedShareItemContent], silently: Bool, additionalText: String) -> Signal<Float, Void> {
    var messages: [StandaloneSendEnqueueMessage] = []
    let groupingKeys = shareItemGroupingKeys(kinds: items.map(shareItemGroupingKind), makeKey: {
        return Int64.random(in: Int64.min ... Int64.max)
    })
    
    var consumedText = false
    var captionAssigned = false
    for (item, groupingKey) in zip(items, groupingKeys) {
        switch item {
        case let .text(text):
            var message = StandaloneSendEnqueueMessage(
                content: .text(text: StandaloneSendEnqueueMessage.Text(
                    string: text,
                    entities: []
                )),
                replyToMessageId: nil
            )
            message.isSilent = silently
            messages.append(message)
        case let .media(media):
            switch media {
            case let .media(reference):
                let captionText: String
                if !captionAssigned {
                    if let file = reference.media as? TelegramMediaFile, file.isInstantVideo {
                        captionText = ""
                    } else {
                        captionText = additionalText
                        captionAssigned = true
                    }
                } else {
                    captionText = ""
                }
                var message = StandaloneSendEnqueueMessage(
                    content: .arbitraryMedia(
                        media: reference,
                        text: StandaloneSendEnqueueMessage.Text(
                            string: captionText,
                            entities: []
                        )
                    ),
                    replyToMessageId: nil
                )
                consumedText = true
                message.isSilent = silently
                message.groupingKey = groupingKey
                messages.append(message)
            }
        }
    }
    
    if !consumedText && !additionalText.isEmpty {
        var message = StandaloneSendEnqueueMessage(
            content: .text(text: StandaloneSendEnqueueMessage.Text(
                string: additionalText,
                entities: []
            )),
            replyToMessageId: nil
        )
        message.isSilent = silently
        messages.append(message)
    }
    
    var peerSignals: Signal<Float, StandaloneSendMessagesError> = .single(0.0)
    for peerId in peerIds {
        var peerMessages = messages
        if let amount = requireStars[peerId] {
            var updatedMessages: [StandaloneSendEnqueueMessage] = []
            for message in peerMessages {
                var message = message
                message.sendPaidMessageStars = amount
                updatedMessages.append(message)
            }
            peerMessages = updatedMessages
        }
        peerSignals = peerSignals |> then(standaloneSendEnqueueMessages(
            accountPeerId: accountPeerId,
            postbox: postbox,
            network: network,
            stateManager: stateManager,
            auxiliaryMethods: auxiliaryMethods,
            peerId: peerId,
            threadId: threadIds[peerId],
            messages: peerMessages
        )
        |> mapToSignal { status -> Signal<Float, StandaloneSendMessagesError> in
            switch status {
            case let .progress(progress):
                //return .single(progress)
                let _ = progress
                return .complete()
            case .done:
                return .complete()
            }
        })
    }
    return peerSignals
    |> mapError { _ -> Void in
        return Void()
    }
}
