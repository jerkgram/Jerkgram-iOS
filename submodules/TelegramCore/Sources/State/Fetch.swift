import Foundation
import Postbox
import SwiftSignalKit

#if os(iOS)
import Photos
#endif


private final class MediaResourceDataCopyFile : MediaResourceDataFetchCopyLocalItem {
    let path: String
    private let retained: JerkgramAttachmentFetch?

    private let canCopy: (() -> Bool)?

    init(path: String, retained: JerkgramAttachmentFetch? = nil, canCopy: (() -> Bool)? = nil) {
        self.path = path
        self.retained = retained
        self.canCopy = canCopy
    }

    func copyTo(url: URL) -> Bool {
        guard self.canCopy?() != false else { return false }
        do {
            if let retained = self.retained {
                // A captured resource may already be encrypted by this MediaBox.
                // The fetch consumer expects the original bytes before encryption.
                guard retained.isCurrent(path: self.path) else { return false }
                try MediaBoxContent.copyItem(atPath: self.path, toPath: url.path)
            } else {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: self.path), to: url)
            }
            return true
        } catch {
            return false
        }
    }
}

func fetchCloudMediaLocation(
    accountPeerId: PeerId,
    postbox: Postbox,
    network: Network,
    mediaReferenceRevalidationContext: MediaReferenceRevalidationContext,
    networkStatsContext: NetworkStatsContext,
    resource: TelegramMediaResource,
    datacenterId: Int,
    size: Int64?,
    intervals: Signal<[(Range<Int64>, MediaBoxFetchPriority)], NoError>,
    parameters: MediaResourceFetchParameters?
) -> Signal<MediaResourceDataFetchResult, MediaResourceDataFetchError> {
    return multipartFetch(
        accountPeerId: accountPeerId,
        postbox: postbox,
        network: network,
        mediaReferenceRevalidationContext: mediaReferenceRevalidationContext,
        networkStatsContext: networkStatsContext,
        resource: resource,
        datacenterId: datacenterId,
        size: size,
        intervals: intervals,
        parameters: parameters
    )
}

private func fetchLocalFileResource(path: String, move: Bool, retained: JerkgramAttachmentFetch?) -> Signal<MediaResourceDataFetchResult, NoError> {
    return Signal { subscriber in
        if move {
            subscriber.putNext(.moveLocalFile(path: path))
            subscriber.putCompletion()
        } else {
            subscriber.putNext(.copyLocalItem(MediaResourceDataCopyFile(path: path, retained: retained)))
            subscriber.putCompletion()
        }
        return EmptyDisposable
    }
}

func fetchResource(account: Account, resource: MediaResource, intervals: Signal<[(Range<Int64>, MediaBoxFetchPriority)], NoError>, parameters: MediaResourceFetchParameters?) -> Signal<MediaResourceDataFetchResult, MediaResourceDataFetchError>? {
    let original = fetchResource(
        accountPeerId: account.peerId,
        postbox: account.postbox,
        network: account.network,
        mediaReferenceRevalidationContext: account.mediaReferenceRevalidationContext,
        networkStatsContext: account.networkStatsContext,
        isTestingEnvironment: account.testingEnvironment,
        resource: resource,
        intervals: intervals,
        parameters: parameters
    )
    guard let original, let info = parameters?.info as? TelegramCloudMediaResourceFetchInfo,
          case let .media(.message(reference, _), requested) = info.reference,
          requested.id == resource.id, let id = reference.id, reference.isSecret == false,
          id.peerId.namespace == Namespaces.Peer.CloudUser, id.namespace == Namespaces.Message.Cloud else {
        return original
    }
    if let a = requested.size, let b = resource.size, a != 0, b != 0, a != b { return original }

    // Offline multipart fetches can wait indefinitely instead of failing.
    // Read a verified local copy first, subscribing to the original signal
    // only on a miss. Never race cache writes from two different producers.
    return jerkgramLocalConversationResource(account: account, id: id,
        resource: (resource.size ?? 0) > 0 ? resource : requested, timestamp: reference.timestamp)
    |> castError(MediaResourceDataFetchError.self)
    |> mapToSignal { path -> Signal<MediaResourceDataFetchResult, MediaResourceDataFetchError> in
        guard let path, account.jerkgramArchiveAccessAllowed,
              let canCopy = jerkgramRetainedConversationCopyGuard(account: account, path: path),
              canCopy() else { return original }
        return .single(.copyLocalItem(MediaResourceDataCopyFile(path: path, canCopy: canCopy)))
    }
}
    
func fetchResource(
    accountPeerId: PeerId,
    postbox: Postbox,
    network: Network,
    mediaReferenceRevalidationContext: MediaReferenceRevalidationContext,
    networkStatsContext: NetworkStatsContext,
    isTestingEnvironment: Bool,
    resource: MediaResource,
    intervals: Signal<[(Range<Int64>, MediaBoxFetchPriority)], NoError>,
    parameters: MediaResourceFetchParameters?
) -> Signal<MediaResourceDataFetchResult, MediaResourceDataFetchError>? {
    if let _ = resource as? EmptyMediaResource {
        return .single(.reset)
        |> then(.never())
    } else if let secretFileResource = resource as? SecretFileMediaResource {
        return .single(.dataPart(resourceOffset: 0, data: Data(), range: 0 ..< 0, complete: false))
        |> then(fetchSecretFileResource(
            accountPeerId: accountPeerId,
            postbox: postbox,
            network: network,
            mediaReferenceRevalidationContext: mediaReferenceRevalidationContext,
            networkStatsContext: networkStatsContext,
            resource: secretFileResource,
            intervals: intervals,
            parameters: parameters
        ))
    } else if let cloudResource = resource as? TelegramMultipartFetchableResource {
        return .single(.dataPart(resourceOffset: 0, data: Data(), range: 0 ..< 0, complete: false))
        |> then(fetchCloudMediaLocation(
            accountPeerId: accountPeerId,
            postbox: postbox,
            network: network,
            mediaReferenceRevalidationContext: mediaReferenceRevalidationContext,
            networkStatsContext: networkStatsContext,
            resource: cloudResource,
            datacenterId: cloudResource.datacenterId,
            size: resource.size == 0 ? nil : resource.size,
            intervals: intervals,
            parameters: parameters
        ))
    } else if let webFileResource = resource as? MediaResourceWithWebFileReference {
        return currentWebDocumentsHostDatacenterId(postbox: postbox, isTestingEnvironment: isTestingEnvironment)
        |> castError(MediaResourceDataFetchError.self)
        |> mapToSignal { datacenterId -> Signal<MediaResourceDataFetchResult, MediaResourceDataFetchError> in
            return .single(.dataPart(resourceOffset: 0, data: Data(), range: 0 ..< 0, complete: false))
            |> then(fetchCloudMediaLocation(
                accountPeerId: accountPeerId,
                postbox: postbox,
                network: network,
                mediaReferenceRevalidationContext: mediaReferenceRevalidationContext,
                networkStatsContext: networkStatsContext,
                resource: webFileResource,
                datacenterId: Int(datacenterId),
                size: resource.size == 0 ? nil : resource.size,
                intervals: intervals,
                parameters: parameters
            ))
        }
    } else if let localFileResource = resource as? LocalFileReferenceMediaResource {
        let path = localFileResource.localFilePath
        if path.hasSuffix("/" + JerkgramRetainedMedia.payload), path.contains("-deleted-media/") {
            guard !isTestingEnvironment, !localFileResource.isUniquelyReferencedTemporaryFile else { return .fail(.generic) }
            // A queued reply can resume before account startup has migrated
            // its retained file. Resolve its path and receipt off Postbox.
            return deferred { () -> Signal<MediaResourceDataFetchResult, MediaResourceDataFetchError> in
                guard let fetch = JerkgramAttachmentFetch(postbox: postbox, accountPeerId: accountPeerId, path: path) else {
                    return .fail(.generic)
                }
                return fetchLocalFileResource(path: fetch.path, move: false, retained: fetch)
                |> castError(MediaResourceDataFetchError.self)
            }
            |> runOn(Queue.concurrentDefaultQueue())
        }
        return fetchLocalFileResource(path: path, move: localFileResource.isUniquelyReferencedTemporaryFile, retained: nil)
        |> castError(MediaResourceDataFetchError.self)
    } else if let httpReference = resource as? HttpReferenceMediaResource {
        return .single(.dataPart(resourceOffset: 0, data: Data(), range: 0 ..< 0, complete: false))
        |> then(fetchHttpResource(url: httpReference.url))
    } else if let wallpaperResource = resource as? WallpaperDataResource {
        return getWallpaper(network: network, slug: wallpaperResource.slug)
        |> mapError { _ -> MediaResourceDataFetchError in
            return .generic
        }
        |> mapToSignal { wallpaper -> Signal<MediaResourceDataFetchResult, MediaResourceDataFetchError> in
            guard case let .file(file) = wallpaper else {
                return .fail(.generic)
            }
            guard let cloudResource = file.file.resource as? TelegramMultipartFetchableResource else {
                return .fail(.generic)
            }
            return .single(.dataPart(resourceOffset: 0, data: Data(), range: 0 ..< 0, complete: false))
            |> then(fetchCloudMediaLocation(
                accountPeerId: accountPeerId,
                postbox: postbox,
                network: network,
                mediaReferenceRevalidationContext: mediaReferenceRevalidationContext,
                networkStatsContext: networkStatsContext,
                resource: cloudResource,
                datacenterId: cloudResource.datacenterId,
                size: resource.size == 0 ? nil : resource.size,
                intervals: intervals,
                parameters: MediaResourceFetchParameters(
                    tag: nil,
                    info: TelegramCloudMediaResourceFetchInfo(reference: .standalone(resource: file.file.resource), preferBackgroundReferenceRevalidation: false, continueInBackground: false),
                    location: nil,
                    contentType: .other,
                    isRandomAccessAllowed: true
                )
            ))
        }
    }
    return nil
}
