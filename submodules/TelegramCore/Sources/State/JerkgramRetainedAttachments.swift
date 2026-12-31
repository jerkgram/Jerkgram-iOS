import Foundation
import Postbox
import SwiftSignalKit

let jerkgramAttachmentQueue = DispatchQueue(label: "org.jerkgram.retained-media", qos: .utility)

/// Synchronization can invalidate a cache entry while an earlier committed
/// capture is still copying it. Keep both operations on the same serial queue.
/// No filesystem changes are scheduled by a rolled back transaction.
func jerkgramRemoveSynchronizedMediaAfterCommit(transaction: Transaction, mediaBox: MediaBox,
                                                resources: Set<MediaResourceId>, force: Bool) {
    guard !resources.isEmpty else { return }
    transaction.afterCommit {
        jerkgramAttachmentQueue.async {
            let _ = mediaBox.removeCachedResources(Array(resources), force: force).start()
        }
    }
}

private func attachmentRoot(_ mediaBox: MediaBox) -> URL {
    JerkgramRetainedMediaDirectory.root(in: URL(fileURLWithPath: mediaBox.basePath, isDirectory: true).resolvingSymlinksInPath())
}

private func prepareAttachmentDirectory(_ mediaBox: MediaBox, token: JerkgramLegacyProfileHistoryToken,
                                        audit: Bool = false, allowed: () -> Bool) -> Bool {
    JerkgramRetainedMediaDirectory.prepare(basePath: mediaBox.basePath, audit: audit, canMove: { legacy, name in
        if name.hasPrefix("jg2_") {
            return JerkgramRetainedMedia.read(root: legacy, name: name,
                owner: token.accountPeerId, record: token.recordId) != nil
        }
        // Explicit copies are keyed by a cloud user and message. Only
        // relocate the intact directory; the Postbox digest still decides
        // whether any file in it may be read, shared or exported.
        let parts = name.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 3, let peer = Int64(parts[0]), peer > 0, peer < 1 << 59,
              (peer >> 32) & 7 == 0, peer != token.accountPeerId, let id = Int32(parts[2]), id > 0 else { return false }
        return name == "\(peer)_0_\(id)"
    }, allowed: allowed)
}

private func attachmentResource(_ media: Media) -> MediaResource? {
    if let file = media as? TelegramMediaFile { return file.resource }
    if let image = media as? TelegramMediaImage { return largestImageRepresentation(image.representations)?.resource }
    return nil
}

private func attachmentId(_ token: JerkgramLegacyProfileHistoryToken, message: Message, observed: Int64,
                          resource: MediaResource) -> JerkgramRetainedMediaId {
    return JerkgramRetainedMediaId(owner: token.accountPeerId, record: token.recordId, chat: message.id.peerId.toInt64(),
        namespace: message.id.namespace, message: message.id.id, stable: message.stableId,
        observation: observed, resource: resource.id.stringRepresentation)
}

private func active(_ token: JerkgramLegacyProfileHistoryToken) -> Bool {
    !token.testingEnvironment && JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(token)
}

private func attachmentPlan(_ token: JerkgramLegacyProfileHistoryToken, message: Message, observed: Int64)
    -> [(JerkgramRetainedMediaId, MediaResource, Media)] {
    let inventory = jerkgramConversationInventory(message, nativeCapture: true)
    guard inventory.valid else { return [] }
    return inventory.items.enumerated().compactMap { ordinal, item in
        guard let resource = jerkgramConversationResource(item) else { return nil }
        var id = attachmentId(token, message: message, observed: observed, resource: resource)
        if ordinal != 0 { id.ordinal = ordinal }
        return (id, resource, item)
    }
}

@discardableResult
func captureJerkgramAttachment(transaction: Transaction, mediaBox: MediaBox, options: JerkgramOptions,
                               message: Message, observed: Int64) -> Set<MediaResourceId> {
    guard let generation = options.retainedMediaGeneration,
          let rules = options.retention.state, rules.permitsMedia(chat: message.id.peerId.toInt64()),
          let account = transaction.getState() as? AuthorizedAccountState, !account.isTestingEnvironment,
          let token = jerkgramLegacyProfileHistoryToken(transaction: transaction, accountPeerId: account.peerId),
          token.accountPeerId == options.accountId else { return [] }
    let plan = attachmentPlan(token, message: message, observed: observed)
    guard !plan.isEmpty else { return [] }
    transaction.afterCommit {
        jerkgramAttachmentQueue.async {
            let allowed = {
                active(token) && options.retainedMediaGeneration == generation && options.retention.state == rules
            }
            guard prepareAttachmentDirectory(mediaBox, token: token, allowed: allowed) else { return }
            let root = attachmentRoot(mediaBox)
            var stored = false
            for (id, resource, _) in plan {
                guard allowed() else { return }
                guard let path = mediaBox.completedResourceStoragePath(resource),
                      let reader = MediaBoxContent.reader(path: path), reader.contentSize > 0 else { continue }
                if let expected = resource.size, expected > 0 && reader.contentSize != expected { continue }
                // Copy the original storage bytes, including encryption if present.
                let source = URL(fileURLWithPath: path)
                if JerkgramRetainedMedia.capture(root: root, id: id,
                    source: source.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(source.lastPathComponent),
                    allowed: allowed) != nil { stored = true }
            }
            if stored { scheduleAttachmentMaintenance(token: token, mediaBox: mediaBox, options: options) }
        }
    }
    return Set(plan.map { $0.1.id })
}

// Confined to jerkgramAttachmentQueue. Coalesce one burst of replay operations into
// a single age/size pass. No recurring timer and no scan on the Postbox queue.
private var pendingMaintenance = Set<UUID>()

private func scheduleAttachmentMaintenance(token: JerkgramLegacyProfileHistoryToken, mediaBox: MediaBox,
                                             options: JerkgramOptions, force: Bool = false) {
    // Match Build203's five-minute minimum interval during continuous
    // downloads. Account open and an explicit policy change bypass it.
    if !force, let previous = options.lastAttachmentMaintenance,
       ProcessInfo.processInfo.systemUptime - previous < 300 { return }
    guard let policy = options.retention.state, policy.historyConfirmed || policy.mediaConfirmed,
          pendingMaintenance.insert(token.instance).inserted else { return }
    jerkgramAttachmentQueue.async {
        pendingMaintenance.remove(token.instance)
        guard let state = options.retention.state, options.retention.stillAuthorized(state), active(token),
              JerkgramRetainedMedia.maintenancePolicy(state.policy,
                  historyAuthorized: state.historyConfirmed, mediaAuthorized: state.mediaConfirmed) != nil else { return }
        let root = attachmentRoot(mediaBox)
        let allowed = { active(token) && options.retention.state == state }
        guard prepareAttachmentDirectory(mediaBox, token: token, allowed: allowed),
              let files = JerkgramRetainedMedia.review(root: root, owner: token.accountPeerId,
            record: token.recordId, allowed: allowed) else { return }
        let expired = JerkgramRetainedMedia.expired(files, policy: state.policy, history: state.historyConfirmed,
            media: state.mediaConfirmed, now: Int64(Date().timeIntervalSince1970 * 1000))
        for file in expired {
            guard file.remove(root: root, allowed: { allowed() && options.retention.stillAuthorized(state) }) else { return }
        }
        options.lastAttachmentMaintenance = ProcessInfo.processInfo.systemUptime
    }
}

func managedJerkgramAttachments(postbox: Postbox, options: JerkgramOptions, peerId: PeerId) -> Disposable {
    let instance = postbox.jerkgramHistoryOwnerInstance
    let mediaBox = postbox.mediaBox
    // Explicit copies also exist when passive capture is disabled.
    jerkgramAttachmentQueue.async {
        guard let token = JerkgramLegacyProfileHistoryLifecycle.shared.token(instance: instance, accountPeerId: peerId.toInt64()) else { return }
        guard prepareAttachmentDirectory(mediaBox, token: token, allowed: { active(token) }) else { return }
        JerkgramRetainedMedia.resumeRemovals(root: attachmentRoot(mediaBox), owner: token.accountPeerId,
            record: token.recordId, allowed: { active(token) })
    }
    return options.retention.changes.start(next: { _ in
        guard let state = options.retention.state, state.historyConfirmed || state.mediaConfirmed,
              let token = JerkgramLegacyProfileHistoryLifecycle.shared.token(instance: instance, accountPeerId: peerId.toInt64()),
              active(token) else { return }
        jerkgramAttachmentQueue.async {
            scheduleAttachmentMaintenance(token: token, mediaBox: mediaBox, options: options, force: true)
        }
    })
}

func removeJerkgramAttachment(transaction: Transaction, mediaBox: MediaBox, options: JerkgramOptions, message: Message) {
    guard let marker = message.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute,
          let account = transaction.getState() as? AuthorizedAccountState, !account.isTestingEnvironment,
          let token = jerkgramLegacyProfileHistoryToken(transaction: transaction, accountPeerId: account.peerId),
          token.accountPeerId == options.accountId else { return }
    let ids = marker.deletedObservedAtMs.map { attachmentPlan(token, message: message, observed: $0).map { $0.0 } } ?? []
    if marker.isLocalHistoryCopy {
        jerkgramRemoveVerifiedConversationMedia(transaction: transaction, mediaBox: mediaBox, message: message,
                                               marker: marker, token: token)
    }
    guard !ids.isEmpty else { return }
    transaction.afterCommit {
        jerkgramAttachmentQueue.async {
            guard prepareAttachmentDirectory(mediaBox, token: token, allowed: { active(token) }) else { return }
            let root = attachmentRoot(mediaBox)
            for id in ids {
                guard active(token), let file = JerkgramRetainedMedia.read(root: root, name: id.directory,
                    owner: id.owner, record: id.record), file.id == id else { continue }
                _ = file.remove(root: root, allowed: { active(token) })
            }
        }
    }
}

/// Read only the captured observation. A cache hit for a previously deleted
/// resource is not authorization to create a new retained copy on reply.
func jerkgramRetainedAttachment(transaction: Transaction, mediaBox: MediaBox, options: JerkgramOptions,
                                source: Message, peer: Peer) -> AnyMediaReference? {
    guard source.id.peerId == peer.id, source.permitsDeletedHistoryTransfer,
          let account = transaction.getState() as? AuthorizedAccountState, !account.isTestingEnvironment,
          jerkgramPermitsConversationCopy(transaction: transaction, peer: peer.id, owner: account.peerId),
          source.media.count == 1, let resource = attachmentResource(source.media[0]),
          let observed = (source.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute)?.deletedObservedAtMs,
          let token = jerkgramLegacyProfileHistoryToken(transaction: transaction, accountPeerId: account.peerId),
          token.accountPeerId == options.accountId, active(token) else { return nil }
    let media = source.media[0]
    let right: TelegramChatBannedRightsFlags
    if let file = media as? TelegramMediaFile {
        if file.isSticker { right = .banSendStickers }
        else if file.isAnimated { right = .banSendGifs }
        else if file.isInstantVideo { right = .banSendInstantVideos }
        else if file.isVideo { right = .banSendVideos }
        else if file.isVoice { right = .banSendVoice }
        else if file.isMusic { right = .banSendMusic }
        else { right = .banSendFiles }
    } else {
        right = .banSendPhotos
    }
    guard (peer as? TelegramGroup)?.hasBannedPermission(right) != true,
          (peer as? TelegramChannel)?.hasBannedPermission(right) == nil else { return nil }
    let id = attachmentId(token, message: source, observed: observed, resource: resource)
    let root = attachmentRoot(mediaBox)
    guard let proof = JerkgramRetainedMedia.read(root: root, name: id.directory, owner: id.owner, record: id.record),
          proof.id == id else { return nil }
    let path = root.appendingPathComponent(id.directory).appendingPathComponent(JerkgramRetainedMedia.payload).path
    guard let reader = MediaBoxContent.reader(path: path), reader.contentSize > 0, active(token) else { return nil }
    let fileSize = reader.contentSize
    let randomId = Int64.random(in: Int64.min ... Int64.max)
    let localResource = LocalFileReferenceMediaResource(
        localFilePath: path,
        randomId: randomId,
        isUniquelyReferencedTemporaryFile: false,
        size: fileSize
    )

    if let file = media as? TelegramMediaFile {
        let localFile = TelegramMediaFile(
            fileId: MediaId(
                namespace: Namespaces.Media.LocalFile,
                id: randomId
            ),
            partialReference: nil,
            resource: localResource,
            previewRepresentations: [],
            videoThumbnails: [],
            videoCover: nil,
            immediateThumbnailData: file.immediateThumbnailData,
            mimeType: file.mimeType,
            size: fileSize,
            attributes: file.attributes,
            alternativeRepresentations: []
        )
        return .standalone(media: localFile)
    }

    if let image = media as? TelegramMediaImage,
       let largest = largestImageRepresentation(image.representations) {
        let localRepresentation = TelegramMediaImageRepresentation(
            dimensions: largest.dimensions,
            resource: localResource,
            progressiveSizes: [],
            immediateThumbnailData: nil,
            hasVideo: false,
            isPersonal: false,
            typeHint: .generic
        )
        let localImage = TelegramMediaImage(
            imageId: MediaId(
                namespace: Namespaces.Media.LocalImage,
                id: randomId
            ),
            representations: [localRepresentation],
            videoRepresentations: [],
            immediateThumbnailData: image.immediateThumbnailData,
            emojiMarkup: nil,
            reference: nil,
            partialReference: nil,
            flags: [],
            video: nil
        )
        return .standalone(media: localImage)
    }

    return nil
}

struct JerkgramAttachmentFetch {
    private let root: URL
    private let token: JerkgramLegacyProfileHistoryToken
    private let proof: JerkgramRetainedMedia
    let path: String

    init?(postbox: Postbox, accountPeerId: PeerId, path: String) {
        let folder = URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent().lastPathComponent
        guard let token = JerkgramLegacyProfileHistoryLifecycle.shared.token(
                instance: postbox.jerkgramHistoryOwnerInstance, accountPeerId: accountPeerId.toInt64()),
              let root = JerkgramRetainedMediaDirectory.referenceRoot(path, basePath: postbox.mediaBox.basePath,
                  folder: folder, payload: JerkgramRetainedMedia.payload, allowed: { active(token) }),
              let proof = JerkgramRetainedMedia.read(root: root, name: folder, owner: token.accountPeerId,
                                                     record: token.recordId), active(token) else { return nil }
        self.root = root
        self.token = token
        self.proof = proof
        self.path = root.appendingPathComponent(proof.name).appendingPathComponent(JerkgramRetainedMedia.payload).path
    }

    func isCurrent(path: String) -> Bool {
        active(token) && self.path == path &&
        JerkgramRetainedMedia.read(root: root, name: proof.name, owner: token.accountPeerId, record: token.recordId) == proof
    }
}

/// Only an observation admitted by the same Postbox walk as the text
/// export may request its retained payload. The archive never supplies
/// a MediaBox path or a reusable grant.
public struct JerkgramArchiveAttachment {
    public let relativePath: String
    public let bytes: Int64
    public var owner: Int64 { self.token.accountPeerId }
    public let modified: Double
    private enum Storage {
        case capture(URL, JerkgramRetainedMedia, UInt64)
        case conversation(JerkgramRetainedResource)
    }
    private let storage: Storage
    private let token: JerkgramLegacyProfileHistoryToken
    private let options: JerkgramOptions

    // The exported leaf is the Build203 resource id and extension, not
    // the user's original filename or the on-disk Foundation receipt.
    static func leaf(resource: String, image: Bool, filename: String?, mime: String?) -> String? {
        func component(_ string: String) -> String {
            let separators = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).inverted
            let filtered = string.components(separatedBy: separators).filter { !$0.isEmpty }.joined(separator: "_")
            return filtered.isEmpty ? "resource" : filtered
        }
        let suffix: String
        let ext = ((filename ?? "") as NSString).pathExtension
        if image {
            suffix = "jpg"
        } else if !ext.isEmpty {
            suffix = component(ext)
        } else {
            switch mime?.lowercased() {
            case "video/mp4": suffix = "mp4"
            case "video/webm": suffix = "webm"
            case "application/x-tgsticker": suffix = "tgs"
            case "image/webp": suffix = "webp"
            case "audio/ogg", "audio/opus": suffix = "ogg"
            case "audio/mpeg": suffix = "mp3"
            case "image/gif": suffix = "gif"
            default: suffix = "bin"
            }
        }
        let leaf = component(resource) + "." + suffix
        guard !leaf.hasPrefix("."), leaf.utf8.count <= 255 else { return nil }
        return leaf
    }

    // [] is a valid text-only observation. nil invalidates the entire
    // export, including any files already staged for this archive.
    static func collect(postbox: Postbox, options: JerkgramOptions, source: Message,
                        attribute: JerkgramMessageAttribute) -> [Self]? {
        guard attribute.isDeleted else { return [] }
        guard attribute.localHistoryMediaIntact, source.canDisplayJerkgramHistory else { return nil }
        let explicit = attribute.isLocalHistoryCopy
        if !explicit && (attribute.deletedObservedAtMs == nil || options.retainedMediaGeneration == nil ||
                options.retention.state?.permitsMedia(chat: source.id.peerId.toInt64()) != true) { return [] }
        guard let token = JerkgramLegacyProfileHistoryLifecycle.shared.token(instance: postbox.jerkgramHistoryOwnerInstance,
                  accountPeerId: options.accountId), active(token) else { return nil }
        var result: [Self] = []
        func relative(_ item: Media, _ resource: MediaResource) -> String? {
            let file = item as? TelegramMediaFile
            guard let name = Self.leaf(resource: resource.id.stringRepresentation, image: item is TelegramMediaImage,
                                       filename: file?.fileName, mime: file?.mimeType) else { return nil }
            return "\(source.id.peerId.toInt64())_\(source.id.namespace)_\(source.id.id)/" + name
        }
        if explicit {
            // The user's explicit, verified copy is independent of the
            // passive capture switch. It must travel with every original.
            guard source.id.peerId.namespace == Namespaces.Peer.CloudUser,
                  source.id.peerId.toInt64() != token.accountPeerId,
                  let user = source.peers[source.id.peerId] as? TelegramUser, user.botInfo == nil,
                  jerkgramConversationContentIssue(source, readingStoredCopy: true) == nil else { return nil }
            let inventory = jerkgramConversationInventory(source)
            let digests = attribute.localHistoryDigests
            guard inventory.valid, inventory.complete, inventory.items.count == digests.count,
                  inventory.items.isEmpty || JerkgramRetainedMediaDirectory.isReady(attachmentRoot(postbox.mediaBox)),
                  attribute.localHistoryOrigin != nil || !jerkgramNeedsRawPermission(source, inventory) else { return nil }
            var origin = JerkgramConversationOrigin(owner: token.accountPeerId, testing: token.testingEnvironment, id: source.id)
            for (index, item) in inventory.items.enumerated() {
                guard let resource = jerkgramConversationResource(item), let path = relative(item, resource),
                      let proof = jerkgramArchiveConversationResource(mediaBox: postbox.mediaBox, id: source.id,
                          media: item, digest: digests[index]), let info = proof.archiveMetadata,
                      !MediaBoxContent.isProtected(path: proof.retained),
                      let reader = MediaBoxContent.reader(path: proof.retained), !reader.isEncrypted,
                      reader.contentSize == info.bytes else { return nil }
                origin.add(resource: resource.id.stringRepresentation, length: info.bytes, digest: digests[index])
                result.append(Self(relativePath: path, bytes: info.bytes, modified: info.modified,
                                   storage: .conversation(proof), token: token, options: options))
            }
            if let expected = attribute.localHistoryOrigin, origin.value != expected { return nil }
        } else {
            guard let observed = attribute.deletedObservedAtMs, let generation = options.retainedMediaGeneration else { return nil }
            let root = attachmentRoot(postbox.mediaBox)
            let plan = attachmentPlan(token, message: source, observed: observed)
            // A second directory can still hold an older receipt. Never
            // silently classify an unfinished merge as cache expiry.
            guard plan.isEmpty || JerkgramRetainedMediaDirectory.isReady(root) else { return nil }
            for (id, resource, item) in plan {
                guard id.message > 0 else { return nil }
                // A passive observation does not promise a cached file.
                // Absent files may have expired. Never admit an unknown
                // directory, stale receipt or encrypted storage as a file.
                let proof: JerkgramRetainedMedia
                do {
                    guard let present = try JerkgramRetainedMedia.forArchive(root: root, id: id) else { continue }
                    proof = present
                } catch { return nil }
                let path = root.appendingPathComponent(id.directory).appendingPathComponent(JerkgramRetainedMedia.payload).path
                if MediaBoxContent.isProtected(path: path) { continue }
                guard let reader = MediaBoxContent.reader(path: path), !reader.isEncrypted,
                      reader.contentSize == proof.bytes, let name = relative(item, resource) else { return nil }
                if let size = resource.size, size > 0 && size != proof.bytes { return nil }
                result.append(Self(relativePath: name, bytes: proof.bytes, modified: proof.modified,
                                   storage: .capture(root, proof, generation), token: token, options: options))
            }
        }
        return result
    }

    public var isCurrent: Bool {
        guard active(self.token) else { return false }
        switch self.storage {
        case let .capture(_, proof, generation):
            return self.options.retainedMediaGeneration == generation &&
                self.options.retention.state?.permitsMedia(chat: proof.id.chat) == true
        case let .conversation(proof):
            return proof.isPublished()
        }
    }

    public func stream(cancelled: () -> Bool, consume: (Data) throws -> Void) rethrows -> Bool {
        func allowed() -> Bool { !cancelled() && self.isCurrent }
        guard allowed() else { return false }
        let root: URL
        let proof: JerkgramRetainedMedia
        switch self.storage {
        case let .conversation(file):
            guard !MediaBoxContent.isProtected(path: file.retained) else { return false }
            return try file.streamForArchive(cancelled: { cancelled() || !active(self.token) }, consume: consume)
        case let .capture(folder, receipt, _):
            root = folder
            proof = receipt
        }
        func matches() -> Bool {
            JerkgramRetainedMedia.read(root: root, name: proof.name,
                owner: self.owner, record: self.token.recordId) == proof
        }
        let path = root.appendingPathComponent(proof.name).appendingPathComponent(JerkgramRetainedMedia.payload).path
        guard matches(), !MediaBoxContent.isProtected(path: path),
              let reader = MediaBoxContent.reader(path: path), !reader.isEncrypted,
              reader.contentSize == self.bytes else { return false }
        var offset: Int64 = 0
        while offset < self.bytes {
            guard allowed() else { return false }
            let count = Int(min(262144, self.bytes - offset))
            var bytes = Data(count: count)
            let read = bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
                guard let address = raw.baseAddress else { return 0 }
                return reader.read(address, count: count, at: offset)
            }
            guard read == count, allowed() else { return false }
            try consume(bytes)
            offset += Int64(count)
        }
        return matches() && allowed()
    }
}

public final class JerkgramAttachmentSelection {
    fileprivate let token: JerkgramLegacyProfileHistoryToken
    fileprivate let files: [JerkgramRetainedMedia]
    public let directory: URL
    public let bytes: Int64
    public let complete: Bool
    public var verifiedEmpty: Bool { self.complete && self.files.isEmpty }

    fileprivate init(token: JerkgramLegacyProfileHistoryToken, files: [JerkgramRetainedMedia], directory: URL, bytes: Int64, complete: Bool) {
        self.token = token
        self.files = files
        self.directory = directory
        self.bytes = bytes
        self.complete = complete
    }
}

// An earlier version can write to its directory after a successful upgrade.
// Reconcile once per export or storage review, on the caller's file worker.
func jerkgramPrepareAttachmentSnapshot(_ account: Account, allowed: () -> Bool) -> JerkgramLegacyProfileHistoryToken? {
    guard allowed(), let token = jerkgramLegacyProfileHistoryToken(account: account), active(token),
          prepareAttachmentDirectory(account.postbox.mediaBox, token: token, audit: true,
              allowed: { allowed() && active(token) }), allowed(), active(token) else { return nil }
    return token
}

/// Called by the storage screen's existing worker. A new copy appearing
/// during review is never included retroactively in a deletion.
public func jerkgramReviewAttachments(_ account: Account, allowed: () -> Bool) -> JerkgramAttachmentSelection? {
    guard let token = jerkgramPrepareAttachmentSnapshot(account, allowed: allowed) else { return nil }
    let root = attachmentRoot(account.postbox.mediaBox)
    var complete = true
    guard let files = JerkgramRetainedMedia.review(root: root, owner: token.accountPeerId,
        record: token.recordId, skipped: { complete = false }, allowed: allowed) else { return nil }
    var bytes: Int64 = 0
    for file in files {
        guard allowed(), let size = file.footprint(root: root), bytes <= Int64.max - size else { return nil }
        bytes += size
    }
    guard allowed() && active(token) else { return nil }
    return JerkgramAttachmentSelection(token: token, files: files, directory: root, bytes: bytes, complete: complete)
}

public func jerkgramClearReviewedAttachments(_ account: Account, selection: JerkgramAttachmentSelection,
                                            allowed: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
    jerkgramAttachmentQueue.async {
        let valid = {
            allowed() && active(selection.token) && selection.token.instance == account.postbox.jerkgramHistoryOwnerInstance
        }
        let root = attachmentRoot(account.postbox.mediaBox)
        var success = valid() && selection.directory == root && !selection.files.isEmpty
        for file in selection.files {
            if !success || !file.remove(root: root, allowed: valid) {
                success = false
                break
            }
        }
        let done = success && valid()
        DispatchQueue.main.async { completion(done) }
    }
}
