import Foundation
import Postbox
import SwiftSignalKit

// One writer per account across Settings, local exports and revoke delivery.
// The lease outlives asynchronous callbacks and can only release its own slot.
public enum JerkgramLocalStorageOperations {
    private static let lock = NSLock()
    private static var leases: [Int64: UUID] = [:]

    public static func begin(accountPeerId: Int64) -> UUID? {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.leases[accountPeerId] == nil, self.leases.count < 64 else { return nil }
        let lease = UUID()
        self.leases[accountPeerId] = lease
        return lease
    }

    public static func end(accountPeerId: Int64, lease: UUID) {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self.leases[accountPeerId] == lease { self.leases.removeValue(forKey: accountPeerId) }
    }
}

enum JerkgramConversationDigest {
    static func hex(_ bytes: Data) -> String {
        sha256Digest(bytes).map { String(format: "%02x", $0) }.joined()
    }
}

private enum JerkgramRetainedMediaReadLookup {
    public static func existingPath(root: URL, file: URL) -> String? {
        let root = root.standardizedFileURL
        let file = file.standardizedFileURL
        let directory = file.deletingLastPathComponent()
        guard directory.deletingLastPathComponent().path == root.path else { return nil }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        for folder in [root, directory] {
            guard let metadata = try? folder.resourceValues(forKeys: keys),
                  metadata.isDirectory == true, metadata.isSymbolicLink == false else { return nil }
        }
        guard let metadata = try? file.resourceValues(forKeys: keys),
              metadata.isRegularFile == true, metadata.isSymbolicLink == false,
              let size = metadata.fileSize, size > 0 else { return nil }
        return file.path
    }
}

// Keep storage, identity checks and post-eviction reads on the same list.
// The enclosing Postbox row retains structured metadata. Fetch only actual
// media, never a paid preview, story contents or a dynamic external stream.
func jerkgramConversationAttachments(_ media: [Media]) -> [Media] {
    let inventory = JerkgramConversationInventory(media)
    return inventory.valid ? inventory.items : []
}

// A single download may serve several positions, including different options
// of one poll. Preserve every binding for the second read and commit checks.
// Do not use a resource id as a graph-visited flag: another occurrence of
// the same file can have its own cover.
struct JerkgramConversationInventory {
    enum Slot: Equatable {
        case item(Int), preview(MediaId), full(MediaId)
        case liveVideo, cover, alternative(Int), image, file, attribute(Int, Int), instant(MediaId)
        case paid(Int), attached, option(Int, Data), solution
        case addedOption(Data), deletedOption(Data)
    }
    struct Binding: Equatable {
        let path: [Slot]
        let resource: MediaResourceId
        let pathExtension: String?
        let fileName: String?
        let attributes: [TelegramMediaFileAttribute]?
        let mimeType: Data?
        let webURL: Data?
        let webSize: Int32?
        let webAccessHash: Int64?

        // Postbox stores these fields at Float32 precision. Compare both the
        // server row and its decoded copy at that precision, without changing
        // any file, playback value, or the inventory's resource identifiers.
        static func storedAttributes(_ attributes: [TelegramMediaFileAttribute]?) -> [TelegramMediaFileAttribute]? {
            guard var result = attributes else { return nil }
            func stored(_ value: Double) -> Double {
                let rounded = Float32(value)
                return rounded.isFinite ? Double(rounded) : value
            }
            for index in result.indices {
                switch result[index] {
                case let .Video(duration, size, flags, preloadSize, coverTime, codec):
                    let seconds = stored(duration)
                    let cover = coverTime.map(stored)
                    if seconds != duration || cover != coverTime {
                        result[index] = .Video(duration: seconds, size: size, flags: flags, preloadSize: preloadSize, coverTime: cover, videoCodec: codec)
                    }
                case let .Sticker(text, pack, mask?):
                    let coords = StickerMaskCoords(n: mask.n, x: stored(mask.x), y: stored(mask.y), zoom: stored(mask.zoom))
                    if coords != mask {
                        result[index] = .Sticker(displayText: text, packReference: pack, maskData: coords)
                    }
                default:
                    break
                }
            }
            return result
        }
    }

    // A legacy copy may have local originals alongside a preview. Allow
    // access to those originals without admitting an incomplete new snapshot.
    private(set) var complete = true
    private(set) var valid = true
    private(set) var items: [Media] = []
    private(set) var sizes: [MediaResourceId: Int64] = [:]
    private(set) var bindings: [Binding] = []
    private var webLocations: [MediaResourceId: Data] = [:]
    private var active = Set<ObjectIdentifier>()
    private var path: [Slot] = []
    private var visits = 0
    private let nativeCapture: Bool

    init(_ media: [Media], nativeCapture: Bool = false) {
        self.nativeCapture = nativeCapture
        for (index, item) in media.enumerated() {
            include(item, at: .item(index))
        }
    }

    mutating func include(_ item: Media?, at slot: Slot) {
        guard valid, let item else { return }
        if nativeCapture {
            // Postbox does not carry the expiration timer of nested
            // MessageMedia inside polls, actions or extended media.
            // Exclude the whole nested branch, including covers and files.
            switch slot {
            case .paid, .attached, .option, .solution, .addedOption, .deletedOption:
                return
            case .item, .preview, .full, .liveVideo, .cover, .alternative,
                 .image, .file, .attribute, .instant:
                break
            }
        }
        // Reject malformed cyclic, deep, or explosively shared graphs before
        // asking Telegram's recursive Media equality or encoders to visit them.
        let identity = ObjectIdentifier(item)
        guard path.count < 32, visits < 8192, active.insert(identity).inserted,
              !(item is TelegramMediaUnsupported), !(item is TelegramMediaExpiredContent),
              !(item is TelegramMediaPaidContent) else {
            valid = false
            return
        }
        visits += 1
        path.append(slot)
        defer {
            path.removeLast()
            active.remove(identity)
        }

        if item is TelegramMediaFile || item is TelegramMediaImage || item is TelegramMediaWebFile {
            guard let spec = ConversationMediaFiles.spec(media: item) else { valid = false; return }
            let resource = spec.resource
            let size = resource.size ?? 0
            if let existing = sizes[resource.id] {
                guard existing == size else { valid = false; return }
            } else {
                sizes[resource.id] = size
                items.append(item)
            }
            // The retained filename also depends on the extension derived
            // from fileName or MIME type, which semantic equality can omit.
            let file = item as? TelegramMediaFile
            // Invoice equality omits its photo. WebFile equality also
            // skips attributes, and its cache key only hashes the URL.
            let webFile = item as? TelegramMediaWebFile
            let web = resource as? WebFileReferenceMediaResource
            let webURL = web.map { Data($0.url.utf8) }
            if let webFile, web == nil || webFile.size <= 0 || Int64(webFile.size) != size {
                // A direct HTTP resource cannot be confirmed by Telegram.
                // Keep old local reads available but do not approve a clear.
                complete = false
            }
            if let webURL {
                guard !webURL.isEmpty, webLocations[resource.id].map({ $0 == webURL }) ?? true else {
                    valid = false
                    return
                }
                webLocations[resource.id] = webURL
            }
            bindings.append(Binding(path: path, resource: resource.id, pathExtension: spec.pathExtension,
                fileName: file?.fileName, attributes: Binding.storedAttributes(file?.attributes ?? webFile?.attributes),
                mimeType: (file?.mimeType ?? webFile?.mimeType).map { Data($0.utf8) },
                webURL: webURL, webSize: webFile?.size, webAccessHash: web?.accessHash))
            if let image = item as? TelegramMediaImage { include(image.video, at: .liveVideo) }
            if let file {
                include(file.videoCover, at: .cover)
                for (index, alternative) in file.alternativeRepresentations.enumerated() {
                    include(alternative, at: .alternative(index))
                }
            }
        } else if let poll = item as? TelegramMediaPoll {
            include(poll.attachedMedia, at: .attached)
            for (index, option) in poll.options.enumerated() {
                include(option.media, at: .option(index, option.opaqueIdentifier))
            }
            include(poll.results.solution?.media, at: .solution)
        } else if let page = item as? TelegramMediaWebpage {
            guard case let .Loaded(content) = page.content else { complete = false; return }
            if content.story != nil { complete = false }
            include(content.image, at: .image)
            include(content.file, at: .file)
            for (index, attr) in content.attributes.enumerated() {
                let files: [TelegramMediaFile]
                switch attr {
                case let .theme(theme):
                    files = theme.files
                    if case let .file(wallpaper)? = theme.settings?.wallpaper {
                        include(wallpaper.file, at: .attribute(index, -1))
                    }
                case let .stickerPack(pack): files = pack.files
                case let .giftCollection(collection): files = collection.files
                case let .starGift(info): files = Self.files(in: info.gift)
                case let .giftAuction(info): files = Self.files(in: info.gift)
                case .unsupported: complete = false; continue
                default: continue
                }
                for (offset, file) in files.enumerated() {
                    include(file, at: .attribute(index, offset))
                }
            }
            if let instant = content.instantPage?._parse() {
                if !instant.isComplete { complete = false }
                for key in instant.rawMedia.keys.sorted() {
                    include(instant.rawMedia[key], at: .instant(key))
                }
            }
        } else if let game = item as? TelegramMediaGame {
            include(game.image, at: .image)
            include(game.file, at: .file)
        } else if let invoice = item as? TelegramMediaInvoice {
            include(invoice.photo, at: .image)
            if let extended = invoice.extendedMedia {
                guard case let .full(full) = extended else { complete = false; return }
                include(full, at: .paid(0))
            }
        } else if let service = item as? TelegramMediaAction {
            switch service.action {
            case let .photoUpdated(image), let .suggestedProfilePhoto(image):
                if image?.videoRepresentations.isEmpty == false { complete = false }
                include(image, at: .image)
            case let .pollOptionAppended(option): include(option.media, at: .addedOption(option.opaqueIdentifier))
            case let .pollOptionDeleted(option): include(option.media, at: .deletedOption(option.opaqueIdentifier))
            case let .setChatWallpaper(wallpaper, _), let .setSameChatWallpaper(wallpaper):
                if case let .file(file) = wallpaper { include(file.file, at: .file) }
            case let .starGift(gift, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _),
                 let .starGiftUnique(gift, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _),
                 let .starGiftPurchaseOffer(gift, _, _, _, _),
                 let .starGiftPurchaseOfferDeclined(gift, _, _):
                includeGift(gift)
            case let .starGiftOnchainOffer(offer):
                includeGift(offer.gift)
            case .unknown: complete = false
            default: break
            }
        } else if !(item is TelegramMediaMap || item is TelegramMediaContact || item is TelegramMediaDice ||
                    item is TelegramMediaTodo || item is TelegramMediaGiveaway || item is TelegramMediaGiveawayResults) {
            // No implicit acceptance of new Media conformers.
            complete = false
        }
    }

    private mutating func includeGift(_ gift: StarGift) {
        for (index, file) in Self.files(in: gift).enumerated() {
            include(file, at: .attribute(0, index))
        }
    }

    private static func files(in gift: StarGift) -> [TelegramMediaFile] {
        switch gift {
        case let .generic(gift): return [gift.file]
        case let .unique(gift):
            return gift.attributes.compactMap { attribute in
                switch attribute {
                case let .model(_, file, _, _), let .pattern(_, file, _): return file
                default: return nil
                }
            }
        }
    }
}

private func jerkgramQuoteMedia(_ message: Message) -> [Media] {
    return message.attributes.compactMap { attribute -> Media? in
        if let reply = attribute as? ReplyMessageAttribute { return reply.quote?.media }
        if let quote = attribute as? QuotedReplyMessageAttribute { return quote.quote?.media }
        return nil
    }
}

func jerkgramConversationInventory(_ message: Message, nativeCapture: Bool = false) -> JerkgramConversationInventory {
    var media = message.media
    // A quoted MessageMedia loses its independent timer during import.
    // Verified snapshots still require the complete raw-checked inventory.
    if !nativeCapture {
        media.append(contentsOf: jerkgramQuoteMedia(message))
    }
    var inventory = JerkgramConversationInventory(media, nativeCapture: nativeCapture)
    if let rich = message.richText {
        for key in rich.instantPage.rawMedia.keys.sorted() {
            inventory.include(rich.instantPage.rawMedia[key], at: .preview(key))
        }
        if let full = rich.fullInstantPage {
            for key in full.rawMedia.keys.sorted() {
                inventory.include(full.rawMedia[key], at: .full(key))
            }
        }
    }
    return inventory
}

func jerkgramConversationAttachments(_ message: Message) -> [Media] {
    let inventory = jerkgramConversationInventory(message)
    return inventory.valid ? inventory.items : []
}

// Both the revoke operation and the backup must bind the same ordered
// list to the owner, environment and message. Keep the v1 byte format.
struct JerkgramConversationOrigin {
    private var data: Data
    init(owner: Int64, testing: Bool, id: MessageId) {
        self.data = Data("v1/\(owner)/\(testing ? 1 : 0)/\(id.peerId.toInt64())/\(id.namespace)/\(id.id)/".utf8)
    }
    mutating func add(resource key: String, length: Int64, digest: String) {
        self.data.append(contentsOf: "\(key.utf8.count):\(key)/\(length)/\(digest)/".utf8)
    }
    var value: String { JerkgramConversationDigest.hex(self.data) }
}

// A DC file hash proves bytes, not whether the original MessageMedia
// carried a timer. Compare paths before deduplication (even if a quote
// shares its id with an otherwise permitted top-level file).
func jerkgramNeedsRawPermission(_ row: Message, _ full: JerkgramConversationInventory) -> Bool {
    guard !full.bindings.isEmpty else { return false }
    let native = jerkgramConversationInventory(row, nativeCapture: true)
    return !native.valid || native.bindings != full.bindings
}

func jerkgramConversationResource(_ media: Media) -> MediaResource? {
    return ConversationMediaFiles.spec(media: media)?.resource
}

private struct ConversationResourceSpec {
    let resource: MediaResource
    let pathExtension: String?
}

private enum ConversationMediaFiles {
    // deliverOn enqueues each event separately. Keep next and completion ordered.
    static let lookupQueue = Queue(name: "Jerkgram.RetainedResource")
    // A large retained video must not hold up the ordinary fetch path when
    // other messages have no local copy. Only a matching file enters this queue.
    static let verificationQueue = Queue(name: "Jerkgram.RetainedResource.Verify", qos: .utility)
    private static let queueKey = DispatchSpecificKey<Bool>()
    private static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "org.jerkgram.conversation-media", qos: .utility)
        queue.setSpecific(key: queueKey, value: true)
        return queue
    }()

    static func root(mediaBox: MediaBox) -> URL {
        return JerkgramRetainedMediaDirectory.root(in: URL(fileURLWithPath: mediaBox.basePath, isDirectory: true))
    }

    private static func safe(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-_.")
        )
        let result = value.components(separatedBy: allowed.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        return result.isEmpty ? "resource" : result
    }

    static func messageDirectory(
        mediaBox: MediaBox,
        messageId: MessageId
    ) -> URL {
        let folder = "\(messageId.peerId.toInt64())_\(messageId.namespace)_\(messageId.id)"
        return self.root(mediaBox: mediaBox).appendingPathComponent(
            self.safe(folder),
            isDirectory: true
        )
    }

    static func spec(media: Media) -> ConversationResourceSpec? {
        if let webFile = media as? TelegramMediaWebFile {
            return ConversationResourceSpec(resource: webFile.resource, pathExtension: nil)
        }
        if let image = media as? TelegramMediaImage,
           let largest = largestImageRepresentation(image.representations) {
            return ConversationResourceSpec(
                resource: largest.resource,
                pathExtension: "jpg"
            )
        }

        if let file = media as? TelegramMediaFile {
            var ext: String?
            if let fileName = file.fileName {
                let value = (fileName as NSString).pathExtension
                if !value.isEmpty {
                    ext = value
                }
            }
            if ext == nil {
                switch file.mimeType.lowercased() {
                case "video/mp4":
                    ext = "mp4"
                case "video/webm":
                    ext = "webm"
                case "application/x-tgsticker":
                    ext = "tgs"
                case "image/webp":
                    ext = "webp"
                case "audio/ogg", "audio/opus":
                    ext = "ogg"
                case "audio/mpeg":
                    ext = "mp3"
                case "image/gif":
                    ext = "gif"
                default:
                    break
                }
            }
            return ConversationResourceSpec(
                resource: file.resource,
                pathExtension: ext
            )
        }
        return nil
    }

    fileprivate static func fileURL(
        mediaBox: MediaBox,
        messageId: MessageId,
        spec: ConversationResourceSpec
    ) -> URL {
        var name = self.safe(spec.resource.id.stringRepresentation)
        if let ext = spec.pathExtension, !ext.isEmpty {
            name += "." + self.safe(ext)
        } else {
            name += ".bin"
        }
        return self.messageDirectory(
            mediaBox: mediaBox,
            messageId: messageId
        ).appendingPathComponent(name, isDirectory: false)
    }

    private static func validFile(at url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(
            atPath: url.path
        ),
        attributes[.type] as? FileAttributeType == .typeRegular,
        let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 0
    }

    /// Apply only to this retained-copy owner; Telegram's app-group root
    /// keeps its own upstream backup boundary. Metadata changes must not
    /// refresh the retention observation timestamp.
    fileprivate static func protectRetained(_ url: URL, backupEligible: Bool = true) throws {
        #if os(iOS)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let type = attributes[.type] as? FileAttributeType, type == .typeRegular || type == .typeDirectory else {
            throw CocoaError(.fileReadUnknown)
        }
        if attributes[.protectionKey] as? FileProtectionType != .completeUntilFirstUserAuthentication {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        }
        if try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != !backupEligible {
            var owned = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = !backupEligible
            try owned.setResourceValues(values)
        }
        #endif
    }

    private static func copyCompleteResource(
        mediaBox: MediaBox,
        messageId: MessageId,
        spec: ConversationResourceSpec,
        pending: URL? = nil,
        requiredDigest: String? = nil
    ) -> String? {
        if DispatchQueue.getSpecific(key: self.queueKey) != true {
            return self.queue.sync { self.copyCompleteResource(mediaBox: mediaBox, messageId: messageId, spec: spec, pending: pending, requiredDigest: requiredDigest) }
        }
        let destination = pending ?? self.fileURL(
            mediaBox: mediaBox,
            messageId: messageId,
            spec: spec
        )
        let fm = FileManager.default

        // An existing retained copy belongs to its original capture;
        // neither duplicate admission nor read access may extend retention.
        if self.validFile(at: destination) {
            for url in [self.root(mediaBox: mediaBox), destination.deletingLastPathComponent(), destination] {
                try? self.protectRetained(url)
            }
            return destination.path
        }

        guard let sourcePath = mediaBox.completedResourceStoragePath(spec.resource),
              !MediaBoxContent.isProtected(path: sourcePath),
              self.validFile(at: URL(fileURLWithPath: sourcePath)) else {
            return nil
        }

        do {
            let folder = destination.deletingLastPathComponent()
            // Do not overwrite an occupied/ambiguous destination, even if it
            // is incomplete. It may be the only existing retained bytes.
            if fm.fileExists(atPath: destination.path) { return nil }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try self.protectRetained(folder.deletingLastPathComponent(), backupEligible: pending == nil)
            try self.protectRetained(folder)
            let stage = folder.appendingPathComponent(".retained-stage-" + UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            try fm.copyItem(at: URL(fileURLWithPath: sourcePath), to: stage)
            try self.protectRetained(stage, backupEligible: false)
            guard self.validFile(at: stage) else { return nil }
            try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: stage.path)
            let handle = try FileHandle(forWritingTo: stage)
            do {
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            try self.protectRetained(stage)
            if let requiredDigest {
                // A missing file of an already committed row may be repaired
                // only with the bytes authenticated by that same row.
                guard let size = try fm.attributesOfItem(atPath: stage.path)[.size] as? NSNumber,
                      JerkgramRetainedResource.checksum(path: stage.path, length: size.int64Value) == requiredDigest else { return nil }
            }
            // A complete stage in the same directory, never destructive
            // replacement of existing retained bytes.
            try fm.moveItem(at: stage, to: destination)
            return destination.path
        } catch {
            return nil
        }
    }

    static func resolvePath(
        accountPeerId: Int64,
        mediaBox: MediaBox,
        messageId: MessageId,
        media: Media
    ) -> String? {
        guard JerkgramLegacyProfileHistoryLifecycle.shared.token(accountPeerId: accountPeerId) != nil,
              let spec = self.spec(media: media) else { return nil }
        // This route reconstructs deleted-reply media automatically. A
        // lookup must never turn ordinary completed cache data into a new
        // retained copy, especially after explicit clear or finite expiry.
        // Missing bytes use the existing portable reply text fallback.
        return self.withExclusiveAccess {
            guard JerkgramLegacyProfileHistoryLifecycle.shared.token(accountPeerId: accountPeerId) != nil else { return nil }
            let retained = self.fileURL(mediaBox: mediaBox, messageId: messageId, spec: spec)
            return JerkgramRetainedMediaReadLookup.existingPath(root: self.root(mediaBox: mediaBox), file: retained)
        }
    }

    static func priorCopy(mediaBox: MediaBox, id: MessageId, media: Media, digest: String?) -> JerkgramRetainedResource? {
        guard let spec = self.spec(media: media) else { return nil }
        let path = self.fileURL(mediaBox: mediaBox, messageId: id, spec: spec).path
        // A digest-less file is only a candidate. The caller must obtain
        // independent proof of the bytes before it can mint a new receipt.
        let original = mediaBox.completedResourceStoragePath(spec.resource)
        if let digest, original != nil, !FileManager.default.fileExists(atPath: path) {
            let restored = self.withExclusiveAccess { () -> Bool in
                let root = self.root(mediaBox: mediaBox)
                do {
                    if try JerkgramRevokeMedia.directory(root) {
                        _ = try JerkgramRevokeMedia.directory(self.messageDirectory(mediaBox: mediaBox, messageId: id))
                    }
                } catch { return false }
                return self.copyCompleteResource(mediaBox: mediaBox, messageId: id, spec: spec, requiredDigest: digest) == path
            }
            guard restored else { return nil }
        }
        // A digest authenticates bytes but does not prove that the local file
        // is independent of the current, purgeable MediaBox resource.
        if let original {
            guard original != path,
                  (try? JerkgramRevokeMedia.sameFile(URL(fileURLWithPath: original), URL(fileURLWithPath: path))) == false else { return nil }
        }
        var receipt = JerkgramRetainedResource(source: path,
            retained: path, expectedBytes: spec.resource.size.flatMap { $0 > 0 ? $0 : nil })
        guard receipt.verifyPublication(), digest == nil || receipt.digest == digest else { return nil }
        return receipt
    }

    static func preserveVerified(mediaBox: MediaBox, messageId: MessageId, media: Media) -> JerkgramRetainedResource? {
        guard let spec = self.spec(media: media),
              let source = mediaBox.completedResourceStoragePath(spec.resource) else { return nil }
        return self.withExclusiveAccess {
            let root = self.root(mediaBox: mediaBox)
            let destination = self.fileURL(mediaBox: mediaBox, messageId: messageId, spec: spec)
            let fm = FileManager.default
            do {
                if try JerkgramRevokeMedia.directory(root) {
                    _ = try JerkgramRevokeMedia.directory(destination.deletingLastPathComponent())
                }
                let pending: URL?
                if fm.fileExists(atPath: destination.path) {
                    guard self.validFile(at: destination) else { return nil }
                    pending = nil
                } else {
                    let stage = JerkgramRevokeMedia.provisional(destination)
                    _ = try JerkgramRevokeMedia.directory(stage.deletingLastPathComponent().deletingLastPathComponent(), create: true)
                    _ = try JerkgramRevokeMedia.directory(stage.deletingLastPathComponent(), create: true)
                    guard self.copyCompleteResource(mediaBox: mediaBox, messageId: messageId, spec: spec, pending: stage) != nil else { return nil }
                    pending = stage
                }
                let receipt = JerkgramRetainedResource(source: source, retained: destination.path, expectedBytes: spec.resource.size.flatMap { $0 > 0 ? $0 : nil }, pending: pending)
                return receipt.isComplete() ? receipt : nil
            } catch { return nil }
        }
    }

    static func publish(_ receipts: [JerkgramRetainedResource]) -> Bool {
        return self.withExclusiveAccess {
            do {
                for receipt in receipts {
                    guard receipt.isComplete() else { return false }
                    guard let pending = receipt.pending else { continue }
                    let file = URL(fileURLWithPath: receipt.retained)
                    let folder = file.deletingLastPathComponent()
                    for url in [folder.deletingLastPathComponent(), folder] {
                        _ = try JerkgramRevokeMedia.directory(url, create: true)
                        try self.protectRetained(url)
                    }
                    // No overwrite, even if a normal capture won the race.
                    try FileManager.default.linkItem(at: pending, to: file)
                    guard try JerkgramRevokeMedia.sameFile(pending, file) else { return false }
                }
                return true
            } catch { return false }
        }
    }

    static func withExclusiveAccess<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: self.queueKey) == true {
            return try body()
        }
        return try self.queue.sync(execute: body)
    }
}

private enum JerkgramRevokeMedia {
    static func staging(_ root: URL) -> URL {
        return root.deletingLastPathComponent().appendingPathComponent(".jg-revoke-v1", isDirectory: true)
    }

    static func provisional(_ destination: URL) -> URL {
        let folder = destination.deletingLastPathComponent()
        return staging(folder.deletingLastPathComponent())
            .appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            .appendingPathComponent(destination.lastPathComponent)
    }

    static func directory(_ url: URL, create: Bool = false) throws -> Bool {
        let fm = FileManager.default
        do {
            guard try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw CocoaError(.fileReadCorruptFile)
            }
        } catch CocoaError.fileReadNoSuchFile {
            if !create { return false }
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
        }
        return true
    }

    static func folders(_ root: URL) throws -> [MessageId: URL] {
        let pending = staging(root)
        guard try directory(pending) else { return [:] }
        var result: [MessageId: URL] = [:]
        for folder in try FileManager.default.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil) {
            let parts = folder.lastPathComponent.split(separator: "_", omittingEmptySubsequences: false)
            guard parts.count == 3, let peer = Int64(parts[0]), peer > 0, peer < (1 << 59), (peer >> 32) & 7 == 0,
                  let ns = Int32(parts[1]), ns == Namespaces.Message.Cloud,
                  let n = Int32(parts[2]), n > 0, folder.lastPathComponent == "\(peer)_\(ns)_\(n)", try directory(folder) else { throw CocoaError(.fileReadCorruptFile) }
            let id = MessageId(peerId: PeerId(peer), namespace: ns, id: n)
            guard id.peerId.namespace == Namespaces.Peer.CloudUser, result[id] == nil else { throw CocoaError(.fileReadCorruptFile) }
            result[id] = folder
        }
        return result
    }

    static func sameFile(_ a: URL, _ b: URL) throws -> Bool {
        let fm = FileManager.default
        let lhs = try fm.attributesOfItem(atPath: a.path)
        guard lhs[.type] as? FileAttributeType == .typeRegular,
              let device = lhs[.systemNumber] as? NSNumber, let inode = lhs[.systemFileNumber] as? NSNumber else {
            throw CocoaError(.fileReadCorruptFile)
        }
        do {
            let rhs = try fm.attributesOfItem(atPath: b.path)
            return rhs[.type] as? FileAttributeType == .typeRegular &&
                rhs[.systemNumber] as? NSNumber == device && rhs[.systemFileNumber] as? NSNumber == inode
        } catch CocoaError.fileReadNoSuchFile { return false }
    }

    typealias CommittedFiles = [MessageId: [String: String]]

    // No disk mutation until every decision is known. Missing bodies with a
    // live index, unknown generations and incomplete receipts require recovery,
    // never a best-effort sweep of the only remaining link.
    static func committedFiles(_ ids: [MessageId], transaction tx: Transaction, mediaBox: MediaBox,
                               settings: JerkgramOptions) -> CommittedFiles? {
        var result: CommittedFiles = [:]
        var ownership = JerkgramHistoryIndexBatch()
        for id in ids {
            guard let row = tx.getMessage(id) else {
                guard tx.confirmedMissingHistoryIndex(id) else { return nil }
                continue
            }
            let records = row.attributes.compactMap { $0 as? JerkgramMessageAttribute }
            guard row.id == id, records.count <= 1 else { return nil }
            guard let record = records.first else { continue }
            guard record.historyGeneration == nil, record.localHistoryMediaIntact else { return nil }
            guard record.isLocalHistoryCopy else { continue }
            guard record.isDeleted, ownership.admit(row, settings: settings, transaction: tx) else { return nil }
            let inventory = jerkgramConversationInventory(row)
            guard inventory.valid, inventory.complete, inventory.items.count == record.localHistoryDigests.count else { return nil }
            var digests: [String: String] = [:]
            for (media, digest) in zip(inventory.items, record.localHistoryDigests) {
                guard let spec = ConversationMediaFiles.spec(media: media), digest.utf8.count == 64,
                      digest.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else { return nil }
                let name = ConversationMediaFiles.fileURL(mediaBox: mediaBox, messageId: id, spec: spec).lastPathComponent
                guard digests[name] == nil else { return nil }
                digests[name] = digest
            }
            result[id] = digests
        }
        // Never install a missing ownership marker from a recovery read.
        return result
    }

    static func settle(root: URL, folders: [MessageId: URL], keep: CommittedFiles) throws {
        let fm = FileManager.default
        for (id, folder) in folders {
            let destination = root.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            let exists = try directory(root) && directory(destination)
            for scratch in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                let target = destination.appendingPathComponent(scratch.lastPathComponent)
                guard try fm.attributesOfItem(atPath: scratch.path)[.type] as? FileAttributeType == .typeRegular else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let names = keep[id] {
                    guard let digest = names[scratch.lastPathComponent] else { throw CocoaError(.fileReadCorruptFile) }
                    if !fm.fileExists(atPath: target.path) {
                        // Only the orphan recovery path needs a second scan.
                        // A normal commit already proved the linked inode.
                        var receipt = JerkgramRetainedResource(source: scratch.path, retained: scratch.path, expectedBytes: nil)
                        guard receipt.verifyPublication(), receipt.digest == digest else { throw CocoaError(.fileReadCorruptFile) }
                        for url in [root, destination] {
                            _ = try directory(url, create: true)
                            try ConversationMediaFiles.protectRetained(url)
                        }
                        guard receipt.isPublished() else { throw CocoaError(.fileReadCorruptFile) }
                        try fm.linkItem(at: scratch, to: target)
                    }
                    guard try sameFile(scratch, target) else { throw CocoaError(.fileReadCorruptFile) }
                } else if exists, try sameFile(scratch, target) {
                    try fm.removeItem(at: target)
                }
                try fm.removeItem(at: scratch)
            }
            try fm.removeItem(at: folder)
        }
    }
}

// Invoked with the account operation lease. After a process interruption
// the committed Postbox rows decide which new links belong to history.
public func jerkgramSettleConversationMedia(account: Account) -> Signal<Bool, NoError> {
    let queue = Queue(name: "Jerkgram.SettleConversation")
    return deferred { () -> Signal<Bool, NoError> in
        guard let revision = account.jerkgramArchiveRevision,
              JerkgramRetainedMediaDirectory.prepare(basePath: account.postbox.mediaBox.basePath,
                  allowed: { account.jerkgramArchiveRevision == revision }) else { return .single(false) }
        let root = ConversationMediaFiles.root(mediaBox: account.postbox.mediaBox)
        guard let folders = try? ConversationMediaFiles.withExclusiveAccess({ try JerkgramRevokeMedia.folders(root) }) else {
            return .single(false)
        }
        guard !folders.isEmpty else { return .single(true) }
        return account.postbox.transaction { tx -> JerkgramRevokeMedia.CommittedFiles? in
            guard let state = tx.getState() as? AuthorizedAccountState, state.peerId == account.peerId,
                  state.isTestingEnvironment == account.testingEnvironment else { return nil }
            return JerkgramRevokeMedia.committedFiles(Array(folders.keys), transaction: tx,
                mediaBox: account.postbox.mediaBox, settings: account.jerkgramOptions)
        }
        |> deliverOn(queue)
        |> map { keep -> Bool in
            guard let keep, account.jerkgramArchiveRevision == revision else { return false }
            do {
                try ConversationMediaFiles.withExclusiveAccess {
                    try JerkgramRevokeMedia.settle(root: root, folders: folders, keep: keep)
                }
                return true
            } catch { return false }
        }
    } |> runOn(queue)
}

func jerkgramPriorConversationMedia(mediaBox: MediaBox, id: MessageId, media: Media, digest: String?) -> JerkgramRetainedResource? {
    return ConversationMediaFiles.priorCopy(mediaBox: mediaBox, id: id, media: media, digest: digest)
}

func jerkgramPublishConversationMedia(_ receipts: [JerkgramRetainedResource]) -> Bool {
    return ConversationMediaFiles.publish(receipts)
}

// No cache, migration or network fallback is permitted while assembling
// a backup. Only the exact published path and the committed digest can
// authorize an explicit attachment. The bytes are checked during staging.
func jerkgramArchiveConversationResource(mediaBox: MediaBox, id: MessageId, media: Media,
                                        digest: String) -> JerkgramRetainedResource? {
    guard let spec = ConversationMediaFiles.spec(media: media) else { return nil }
    let path = ConversationMediaFiles.fileURL(mediaBox: mediaBox, messageId: id, spec: spec).path
    let resource = JerkgramRetainedResource(source: path, retained: path,
        expectedBytes: spec.resource.size.flatMap { $0 > 0 ? $0 : nil })
    return resource.forArchive(digest: digest)
}

struct JerkgramRetainedResource {
    let source: String
    let retained: String
    let expectedBytes: Int64?
    var pending: URL? = nil

    fileprivate struct Identity: Equatable {
        let device: UInt64
        let inode: UInt64
        let length: Int64
        let modified: Date
    }

    fileprivate var witness: Identity? = nil
    private(set) var digest: String? = nil

    // Persist a fixed-block checksum without loading a video into memory.
    // Block boundaries must be identical across short reads and restarts.
    fileprivate static func checksum(path: String, length: Int64) -> String? {
        return checksum(path: path, length: length, receive: { _ in true })
    }

    fileprivate static func checksum(path: String, length: Int64, receive: (Data) throws -> Bool) rethrows -> String? {
        guard let stream = InputStream(fileAtPath: path), length > 0 else { return nil }
        stream.open()
        defer { stream.close() }
        var chunks = Data()
        var left = length
        var block = Data(count: Int(min(left, 1024 * 1024)))
        while left > 0 {
            let count = min(block.count, Int(left))
            let filled = block.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
                guard let address = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                var at = 0
                while at < count {
                    let n = stream.read(address.advanced(by: at), maxLength: count - at)
                    guard n > 0 else { return false }
                    at += n
                }
                return true
            }
            guard filled else { return nil }
            let page = block.prefix(count)
            guard try receive(page) else { return nil }
            chunks.append(contentsOf: JerkgramConversationDigest.hex(page).utf8)
            left -= Int64(count)
        }
        return JerkgramConversationDigest.hex(chunks)
    }

    private func identity() -> Identity? {
        let file = URL(fileURLWithPath: retained)
        let parent = file.deletingLastPathComponent()
        guard (try? JerkgramRevokeMedia.directory(parent.deletingLastPathComponent())) == true,
              (try? JerkgramRevokeMedia.directory(parent)) == true,
              let info = try? FileManager.default.attributesOfItem(atPath: retained),
              info[.type] as? FileAttributeType == .typeRegular,
              let dev = info[.systemNumber] as? NSNumber, let ino = info[.systemFileNumber] as? NSNumber,
              let size = info[.size] as? NSNumber, size.int64Value > 0,
              let modified = info[.modificationDate] as? Date else { return nil }
        // Recheck even after the byte scan and just before dispatch. The
        // only second name we own is the temporary publication journal.
        guard let links = info[.referenceCount] as? NSNumber,
              links.intValue == (pending == nil ? 1 : 2) else { return nil }
        if let pending, (try? JerkgramRevokeMedia.sameFile(pending, file)) != true { return nil }
        return Identity(device: dev.uint64Value, inode: ino.uint64Value, length: size.int64Value, modified: modified)
    }

    fileprivate func forArchive(digest: String) -> Self? {
        guard self.source == self.retained, self.pending == nil, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }),
              let witness = self.identity(), self.expectedBytes == nil || self.expectedBytes == witness.length else { return nil }
        var copy = self
        copy.witness = witness
        copy.digest = digest
        return copy
    }

    var archiveMetadata: (bytes: Int64, modified: Double)? {
        guard let witness, digest != nil else { return nil }
        return (witness.length, witness.modified.timeIntervalSince1970)
    }

    func streamForArchive(cancelled: () -> Bool, consume: (Data) throws -> Void) rethrows -> Bool {
        guard !cancelled(), let witness, let digest, isPublished() else { return false }
        let actual = try Self.checksum(path: retained, length: witness.length) { piece in
            guard !cancelled() else { return false }
            try consume(piece)
            return true
        }
        return actual == digest && !cancelled() && isPublished()
    }

    // Compare bytes on the worker. Only bounded metadata per receipt is
    // inspected in the final Postbox transaction.
    func verifiedStage() -> JerkgramRetainedResource? {
        guard let pending else { return nil }
        var copy = JerkgramRetainedResource(source: pending.path, retained: pending.path, expectedBytes: expectedBytes)
        guard copy.verifyPublication() else { return nil }
        return copy
    }

    mutating func verifyPublication() -> Bool {
        guard let before = identity(), matches(retained), let checksum = Self.checksum(path: retained, length: before.length),
              identity() == before else { return false }
        digest = checksum
        witness = before
        return true
    }

    func isPublished() -> Bool {
        guard let witness else { return false }
        return identity() == witness
    }

    func isComplete() -> Bool {
        return matches(self.pending?.path ?? self.retained)
    }

    private func matches(_ retained: String) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: retained), attrs[.type] as? FileAttributeType == .typeRegular,
              let bytes = attrs[.size] as? NSNumber, bytes.int64Value > 0,
              expectedBytes == nil || expectedBytes == bytes.int64Value else { return false }
        if source == retained { return true } // old originals require independent origin verification
        // A pre-existing path can be an alias of the purgeable original.
        // Independent source and storage inodes are required for new copies too.
        guard (try? JerkgramRevokeMedia.sameFile(URL(fileURLWithPath: source), URL(fileURLWithPath: retained))) == false else { return false }
        return fm.contentsEqual(atPath: source, andPath: retained)
    }
}

public extension Message {
    // The projected message passed by exportHistoryPage includes wire-only
    // restrictions. This check is intentionally repeated before downloads.
    var isEligibleForConversationExport: Bool {
        jerkgramConversationContentIssue(self, readingStoredCopy: true) == nil
    }
}

// Use exactly the same eligibility gate for the API projection, the
// persisted row and retained media reads. Telegram's optional vector can
// be present with zero rules. A nonempty vector is always disqualifying,
// including rules for a different platform. Reject all persisted timers.
func jerkgramConversationContentIssue(_ m: Message, readingStoredCopy: Bool = false) -> String? {
    guard m.id.namespace == Namespaces.Message.Cloud else { return "NAMESPACE" }
    guard m.id.id > 0 else { return "ID" }
    if m.isCopyProtected() || m.media.contains(where: { $0 is TelegramMediaPaidContent }) { return "PROTECTED" }
    if m.media.contains(where: { $0 is TelegramMediaExpiredContent }) { return "EXPIRED" }
    if m.containsSecretMedia { return "SECRET" }
    if m.isSelfExpiring { return "TTL" }
    for attribute in m.attributes {
        if let restriction = attribute as? RestrictedContentMessageAttribute, !restriction.rules.isEmpty { return "RESTRICTED" }
        if attribute is AutoremoveTimeoutMessageAttribute { return "TTL" }
        if attribute is AutoclearTimeoutMessageAttribute { return "AUTOCLEAR" }
        if attribute is EphemeralMessageAttribute { return "EPHEMERAL" }
    }
    let inventory = jerkgramConversationInventory(m)
    if !inventory.valid || (!readingStoredCopy && !inventory.complete) { return "UNSUPPORTED" }
    return nil
}

func jerkgramLocalConversationResource(account: Account, id: MessageId, resource: MediaResource, timestamp: Int32? = nil) -> Signal<String?, NoError> {
    guard let revision = account.jerkgramArchiveRevision,
          id.namespace == Namespaces.Message.Cloud, id.id > 0, id.peerId.namespace == Namespaces.Peer.CloudUser,
          id.peerId != account.peerId, !account.supplementary, account.jerkgramArchiveAccessAllowed else { return .single(nil) }

    func retainedRow(_ tx: Transaction) -> Message? {
        guard account.jerkgramArchiveRevision == revision,
              let state = tx.getState() as? AuthorizedAccountState, state.peerId == account.peerId,
              state.isTestingEnvironment == account.testingEnvironment,
              let user = tx.getPeer(id.peerId) as? TelegramUser, user.botInfo == nil,
              let data = tx.getPeerCachedData(peerId: id.peerId) as? CachedUserData,
              !data.flags.contains(.copyProtectionEnabled), !data.flags.contains(.myCopyProtectionEnabled),
              let row = tx.getMessage(id), row.id == id, jerkgramConversationContentIssue(row, readingStoredCopy: true) == nil,
              // Decoded MessageReferences carry 0 instead of a timestamp.
              timestamp == nil || timestamp == 0 || timestamp == row.timestamp,
              let flag = row.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute,
              flag.isDeleted, flag.isLocalHistoryCopy == true, flag.localHistoryMediaIntact else { return nil }
        return row
    }

    let queue = ConversationMediaFiles.lookupQueue
    let mediaBox = account.postbox.mediaBox
    return deferred { () -> Signal<String?, NoError> in
        // Ordinary fetches normally have no retained folder. Check on a worker
        // before opening a Postbox transaction, without creating directories.
        let directory = ConversationMediaFiles.messageDirectory(mediaBox: mediaBox, messageId: id)
        guard (try? JerkgramRevokeMedia.directory(directory)) == true else { return .single(nil) }
        return account.postbox.transaction { tx -> (Media, UInt32, String)? in
            guard let row = retainedRow(tx), let marker = row.attributes.compactMap({ $0 as? JerkgramMessageAttribute }).first else { return nil }
            let items = jerkgramConversationAttachments(row)
            let saved = marker.localHistoryDigests
            // The same cloud document can be referenced by unrelated chats.
            // Never populate the shared MediaBox key from an unverified legacy
            // copy. Leave the local file untouched and fall back to Telegram.
            guard saved.count == items.count,
                  let index = items.firstIndex(where: { jerkgramConversationResource($0)?.id == resource.id }) else { return nil }
            return (items[index], row.stableVersion, saved[index])
        }
        |> deliverOn(queue)
        |> mapToSignal { result -> Signal<String?, NoError> in
            guard let (media, version, digest) = result else { return .single(nil) }
            let cancelled = Atomic(value: false)
            func active() -> Bool { !cancelled.with({ $0 }) && account.jerkgramArchiveRevision == revision }
            return deferred { () -> Signal<String?, NoError> in
                // resolvePath can wait on publication. Keep it and the entire
                // byte scan off the fast queue, Postbox and the UI thread.
                guard active(), let path = ConversationMediaFiles.resolvePath(accountPeerId: account.peerId.toInt64(),
                          mediaBox: mediaBox, messageId: id, media: media),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let bytes = attrs[.size] as? NSNumber, bytes.int64Value > 0 else { return .single(nil) }
                for size in [resource.size, jerkgramConversationResource(media)?.size] {
                    if let size, size > 0, size != bytes.int64Value { return .single(nil) }
                }
                guard active(), let stillValid = jerkgramRetainedConversationCopyGuard(account: account, path: path),
                      JerkgramRetainedResource.checksum(path: path, length: bytes.int64Value,
                          receive: { _ in active() }) == digest, active() else { return .single(nil) }
                return account.postbox.transaction { tx -> String? in
                    guard let row = retainedRow(tx), row.stableVersion == version,
                          jerkgramConversationInventory(row).sizes[resource.id] != nil else { return nil }
                    return path
                }
                |> deliverOn(queue)
                |> map { verified -> String? in
                    return verified != nil && stillValid() ? verified : nil
                }
            }
            |> runOn(ConversationMediaFiles.verificationQueue)
            |> afterDisposed { _ = cancelled.swap(true) }
        }
    }
    |> runOn(queue)
    |> deliverOn(queue)
}

// MediaBox can consume a copy item after its originating signal completed.
// Recheck the live owner and the exact file again at copy time.
func jerkgramRetainedConversationCopyGuard(account: Account, path: String) -> (() -> Bool)? {
    guard let revision = account.jerkgramArchiveRevision else { return nil }
    let source = URL(fileURLWithPath: path)
    let root = ConversationMediaFiles.root(mediaBox: account.postbox.mediaBox)
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let device = attrs[.systemNumber] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber,
          let size = attrs[.size] as? NSNumber, let modified = attrs[.modificationDate] as? Date else { return nil }
    return { [weak account] in
        guard let account, account.jerkgramArchiveAccessAllowed,
              account.jerkgramArchiveRevision == revision,
              JerkgramRetainedMediaReadLookup.existingPath(root: root, file: source) == path,
              let now = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        return now[.systemNumber] as? NSNumber == device && now[.systemFileNumber] as? NSNumber == inode &&
            now[.size] as? NSNumber == size && now[.modificationDate] as? Date == modified
    }
}

func jerkgramPreserveBeforeRevoke(mediaBox: MediaBox, messageId: MessageId, media: Media) -> JerkgramRetainedResource? {
    return ConversationMediaFiles.preserveVerified(mediaBox: mediaBox, messageId: messageId, media: media)
}

// A user-confirmed local deletion may only remove the independent files
// proved by that row. Never sweep a whole folder, a cache hit or an unknown
// generation. Folder ownership alone is insufficient after a restore.
func jerkgramRemoveVerifiedConversationMedia(transaction: Transaction, mediaBox: MediaBox, message: Message,
                                              marker: JerkgramMessageAttribute, token: JerkgramLegacyProfileHistoryToken) {
    guard marker.isDeleted, marker.isLocalHistoryCopy, marker.localHistoryMediaIntact,
          !marker.localHistoryDigests.isEmpty else { return }
    let items = jerkgramConversationAttachments(message)
    guard items.count == marker.localHistoryDigests.count else { return }
    let id = message.id
    let digests = marker.localHistoryDigests
    transaction.afterCommit {
        // Deleting an owned copy verifies every byte, just like a retained
        // read. Keep ordinary misses independent of both scans and the lock.
        ConversationMediaFiles.verificationQueue.async {
            guard JerkgramRetainedMediaDirectory.prepare(basePath: mediaBox.basePath,
                allowed: { JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(token) }) else { return }
            ConversationMediaFiles.withExclusiveAccess {
                for (media, digest) in zip(items, digests) {
                    guard JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(token),
                          let spec = ConversationMediaFiles.spec(media: media) else { return }
                    let file = ConversationMediaFiles.fileURL(mediaBox: mediaBox, messageId: id, spec: spec)
                    let journal = JerkgramRevokeMedia.provisional(file)
                    // Journal recovery owns any linked pair still in flight.
                    if FileManager.default.fileExists(atPath: journal.path) { continue }
                    var receipt = JerkgramRetainedResource(source: file.path, retained: file.path, expectedBytes: nil)
                    guard receipt.verifyPublication(), receipt.digest == digest,
                          JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(token), receipt.isPublished() else { continue }
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }
}

// Explicit conversation copies share a MediaBox root with passive jg2_ captures,
// but their receipts live in Postbox. A folder name is never a deletion permit.
public struct JerkgramConversationMediaSelection {
    fileprivate struct Entry {
        let stableId: UInt32
        let version: UInt32
        let resource: JerkgramRetainedResource
    }

    fileprivate let instance: UUID
    fileprivate var files: [Data: Entry] = [:]
    public private(set) var owners = Set<MessageId>()
    public private(set) var unavailable = Set<MessageId>()
    public private(set) var hasMissingCopies = false
    public private(set) var ownerBytes: Int64 = 0
    public private(set) var unavailableBytes: Int64 = 0
    public private(set) var bytes: Int64 = 0

    // Called only for fully reviewed history rows, on the Postbox queue.
    // Retain neither the message nor its media objects during confirmation.
    fileprivate struct Candidates {
        private struct Row {
            let id: MessageId
            let stableId: UInt32
            let version: UInt32
            let bytes: Int64
            var resources: [(JerkgramRetainedResource, String)] = []
        }
        private var rows: [Row] = []

        mutating func add(_ message: Message, marker: JerkgramMessageAttribute, bytes: Int64, mediaBox: MediaBox) {
            let inventory = jerkgramConversationInventory(message)
            // Legacy copies may predate digests. Only a complete, empty
            // inventory proves that a digest-less row has no files to own.
            if inventory.valid, inventory.complete, inventory.items.isEmpty, marker.localHistoryDigests.isEmpty { return }
            var row = Row(id: message.id, stableId: message.stableId, version: message.stableVersion, bytes: bytes)
            defer { rows.append(row) }
            guard inventory.valid, inventory.complete, inventory.items.count == marker.localHistoryDigests.count else { return }
            for (media, digest) in zip(inventory.items, marker.localHistoryDigests) {
                guard let spec = ConversationMediaFiles.spec(media: media) else {
                    row.resources.removeAll()
                    return
                }
                let path = ConversationMediaFiles.fileURL(mediaBox: mediaBox, messageId: message.id, spec: spec).path
                let file = JerkgramRetainedResource(source: path, retained: path,
                    expectedBytes: spec.resource.size.flatMap { $0 > 0 ? $0 : nil })
                row.resources.append((file, digest))
            }
        }

        // Inspect file identities off Postbox. Hash large files only after
        // confirmation, before starting any deletion.
        func review(instance: UUID, directoryReviewed: Bool, allowed: () -> Bool) -> JerkgramConversationMediaSelection {
            var result = JerkgramConversationMediaSelection(instance: instance)
            for row in rows {
                guard allowed() else { return JerkgramConversationMediaSelection(instance: instance) }
                // Publication recovery needs the row even if just one of its
                // attachments has a provisional link. Keep that entire group.
                var group: [Data: Entry] = [:]
                var size: Int64 = 0
                // ENOENT is conclusive only after reconciling both storage
                // roots. An old directory may still hold the only copy.
                let verified = directoryReviewed && !row.resources.isEmpty && row.resources.allSatisfy { file, digest in
                    guard file.hasNoPendingLink else { return false }
                    var info = stat()
                    // A previous clear can stop after unlink but before Postbox.
                    if lstat(file.retained, &info) != 0 { return errno == ENOENT }
                    let key = Data(file.retained.utf8)
                    guard let proof = file.forArchive(digest: digest), let witness = proof.witness,
                          group[key] == nil, result.files[key] == nil,
                          size <= Int64.max - witness.length else { return false }
                    group[key] = Entry(stableId: row.stableId, version: row.version, resource: proof)
                    size += witness.length
                    return true
                }
                if verified && group.isEmpty {
                    result.hasMissingCopies = true
                    continue
                }
                result.owners.insert(row.id)
                result.ownerBytes += row.bytes
                if verified && result.bytes <= Int64.max - size {
                    for (key, entry) in group { result.files[key] = entry }
                    result.bytes += size
                } else {
                    result.unavailable.insert(row.id)
                    result.unavailableBytes += row.bytes
                }
            }
            return result
        }
    }

    fileprivate func matches(_ current: Self) -> Bool {
        guard current.instance == instance, owners == current.owners, unavailable == current.unavailable,
              hasMissingCopies == current.hasMissingCopies, files.count == current.files.count else { return false }
        return files.allSatisfy { key, item in
            guard let now = current.files[key] else { return false }
            return item.stableId == now.stableId && item.version == now.version &&
                item.resource.digest == now.resource.digest && item.resource.witness == now.resource.witness
        }
    }

    public struct Removal {
        fileprivate let selection: JerkgramConversationMediaSelection
        fileprivate let allowed: () -> Bool

        public func apply(completion: @escaping (Bool) -> Void) {
            ConversationMediaFiles.verificationQueue.async {
                let ok = ConversationMediaFiles.withExclusiveAccess { self.selection.unlinkReviewed(allowed: self.allowed) }
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }

    public func prepareRemoval(account: Account, includeMedia: Bool, allowed: @escaping () -> Bool) -> Signal<Removal?, NoError> {
        return deferred { () -> Signal<Removal?, NoError> in
            guard allowed(), self.instance == account.postbox.jerkgramHistoryOwnerInstance,
                  !includeMedia || self.files.values.allSatisfy({ entry in
                      entry.resource.streamForArchive(cancelled: { !allowed() }, consume: { _ in })
                  }) else { return .single(nil) }
            // A large video scan may outlive its owner. A missing file can
            // also reappear between review and acquisition of the write lease.
            guard jerkgramPrepareAttachmentSnapshot(account, allowed: allowed) != nil else { return .single(nil) }
            return jerkgramReviewStorageHistory(account: account, directoryReviewed: true, allowed: allowed)
            |> map { _, current -> Removal? in
                guard allowed(), self.matches(current) else { return nil }
                var reviewed = self
                if !includeMedia { reviewed.files.removeAll() }
                return Removal(selection: reviewed, allowed: allowed)
            }
        } |> runOn(ConversationMediaFiles.verificationQueue)
    }

    private func unlinkReviewed(allowed: () -> Bool) -> Bool {
        for entry in files.values {
            let file = entry.resource
            guard allowed(), file.hasNoPendingLink, file.isPublished(), allowed(),
                  unlink(file.retained) == 0 else { return false }
        }
        return allowed()
    }
}

private extension JerkgramRetainedResource {
    var hasNoPendingLink: Bool {
        var metadata = stat()
        return lstat(JerkgramRevokeMedia.provisional(URL(fileURLWithPath: retained)).path, &metadata) != 0 && errno == ENOENT
    }
}

public func jerkgramReviewStorageHistory(account: Account, directoryReviewed: Bool, allowed: @escaping () -> Bool)
    -> Signal<(JerkgramMessageHistorySelection, JerkgramConversationMediaSelection), NoError> {
    return deferred {
        let postbox = account.postbox
        var candidates = JerkgramConversationMediaSelection.Candidates()
        return jerkgramHistorySelection(postbox: postbox, options: account.jerkgramOptions, removing: nil,
            reviewCopy: { candidates.add($0, marker: $1, bytes: $2, mediaBox: postbox.mediaBox) }, allowed: allowed)
        |> deliverOn(ConversationMediaFiles.verificationQueue)
        |> map { messages in
            let instance = postbox.jerkgramHistoryOwnerInstance
            guard !messages.incomplete || messages.verifiedMessagesOnly != nil else {
                return (messages, JerkgramConversationMediaSelection(instance: instance))
            }
            return (messages, candidates.review(instance: instance, directoryReviewed: directoryReviewed, allowed: allowed))
        }
    }
}
