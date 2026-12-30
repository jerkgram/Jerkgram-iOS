import Foundation
import CryptoKit
import Darwin
import SwiftSignalKit
import TelegramCore
import ZipArchive

/// Structural integrity only. A matching digest does not establish authority,
/// component compatibility, conflict resolution or a successful import.
enum DocumentArchiveInspection: Equatable {
    case inventoryMatched(version: Int, files: Int, bytes: Int64, manifestSHA256: String)
    case cancelled
    case invalidRecoveryCode
    case unsupportedVersion
    case failed
}

/// The recovery code is never a preference, journal field or archive member.
struct DocumentRecoveryCode {
    let value: String

    init() {
        self.value = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count == 44, let data = Data(base64Encoded: value),
              data.count == 32, data.base64EncodedString() == value else { return nil }
        self.value = value
    }
}

/// Keep only our own protected copy across the asynchronous code prompt.
/// The picker grant ends before the prompt. Disposal during a read releases
/// the directory only after the synchronous ZIP operation returns.
private final class PendingProtectedDocument {
    let file: URL
    private let release: () -> Void

    init?(_ source: URL, cancelled: () -> Bool) {
        let owner = EngineTempBox.shared
        guard let directory = owner.protectedTempDirectory() else { return nil }
        let root = URL(fileURLWithPath: directory.path, isDirectory: true)
        let file = root.appendingPathComponent("selected.zip")
        do {
            try DocumentImportJournal.protectScratch(root)
            let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw DocumentImportJournal.Failure.unavailable }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? input.close() }
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size > 0, UInt64(st.st_size) <= DocumentArchiveReader.envelopeLimit + 32 * 1024 * 1024 else {
                throw DocumentImportJournal.Failure.invalid
            }
            try Data().write(to: file, options: [.withoutOverwriting, .completeFileProtection])
            let output = try FileHandle(forWritingTo: file)
            var remaining = st.st_size
            while remaining > 0 {
                guard !cancelled(), let bytes = try input.read(upToCount: Int(min(remaining, 256 * 1024))),
                      !bytes.isEmpty else { throw DocumentImportJournal.Failure.unavailable }
                try output.write(contentsOf: bytes)
                remaining -= Int64(bytes.count)
            }
            guard (try input.read(upToCount: 1))?.isEmpty != false, !cancelled() else {
                throw DocumentImportJournal.Failure.stale
            }
            try output.close()
        } catch {
            owner.dispose(directory)
            return nil
        }
        self.file = file
        self.release = { owner.dispose(directory) }
    }

    deinit { self.release() }
}

/// A single worker owns this accumulator. File names are compared with the
/// manifest, never used to open files. An explicit settings request retains one bounded payload until verification.
final class DocumentArchiveReader {
    private struct Header: Decodable {
        let schemaVersion: Int
        let environment: String?
    }

    private struct Manifest: Decodable {
        struct Group: Decodable {
            struct Payload: Decodable {
                let component: String?
                let relativePath: String
                let uncompressedBytes: Int64
                let recordCount: Int
                let sha256: String
            }
            let accountPeerId: Int64?
            let payloads: [Payload]
        }
        let accounts: [Group]
    }

    private struct ExpandedManifest: Decodable {
        struct File: Decodable {
            let relativePath: String
            let byteCount: Int64
            let sha256: String
            let modifiedAt: Double?
        }
        struct Observer: Decodable {
            let accountPeerId: Int64
            let version: Int?
            let pages: [DocumentProfileHistory.Inventory.Page]?
            let tableCounts: [String: Int]?
        }
        let accountPeerId: Int64?
        let observer: Observer?
        let account: Manifest.Group
        let files: [File]
    }

    private struct Fingerprint {
        let bytes: Int64
        let sha256: CryptoKit.SHA256.Digest

        // The v3 table may contain tens of thousands of files. Compare the
        // stored digest directly, without 32 formatted strings per payload.
        func matches(_ text: String) -> Bool {
            func nibble(_ byte: UInt8) -> UInt8? {
                switch byte {
                case 48 ... 57: return byte - 48
                case 65 ... 70: return byte - 55
                case 97 ... 102: return byte - 87
                default: return nil
                }
            }
            var input = text.utf8.makeIterator()
            for byte in self.sha256 {
                guard let first = input.next(), let high = nibble(first),
                      let second = input.next(), let low = nibble(second),
                      (high << 4 | low) == byte else { return false }
            }
            return input.next() == nil
        }
    }

    private static let manifestName = "manifest.json"
    private static let manifestLimit = 4 * 1024 * 1024
    private static let payloadLimit = 256
    static let fileLimit = 65535
    static let byteLimit: Int64 = 2 * 1_073_741_824
    static let envelopeLimit = UInt64(byteLimit) + 16 * 1024 * 1024
    private var manifest = Data()
    private var files: [String: Fingerprint] = [:]
    private var currentName: String?
    private var currentDigest = CryptoKit.SHA256()
    private var currentSize: Int64 = 0
    private var total: Int64 = 0
    private let cancelled: () -> Bool

    private let settingsAccount: Int64?
    private let settingsPath: String?
    private var payload = Data()
    private var retentionPayload = Data()
    private var observerPage = Data()
    private let eventsPath: String?
    private var eventBytes = Data()
    private let stageMedia: Bool
    private var currentMedia = false
    private let mediaPrefix: String?
    private let canonicalPrefix: String?
    private var pendingMedia: DocumentArchiveMedia.Pending?
    private var validatedMedia = 0

    private func mediaPath(_ name: String) -> String? {
        guard let id = self.settingsAccount else { return nil }
        if let prefix = self.mediaPrefix, name.hasPrefix(prefix) {
            let path = String(name.dropFirst(prefix.count))
            guard !path.hasPrefix("accounts/") else { return nil }
            return path
        }
        if let prefix = self.canonicalPrefix, name.hasPrefix(prefix) {
            return "accounts/\(id)/" + String(name.dropFirst(prefix.count))
        }
        return nil
    }
    private(set) var history: DocumentMessageHistory?
    private var observer: DocumentProfileHistory?
    private var pendingRows: ObserverInput?

    /// Archive entry order is arbitrary. Verify the page inventory first,
    /// then replay in the manifest's canonical order, one bounded page at a time.
    final class ObserverInput {
        private struct Page {
            let url: URL
            let digest: CryptoKit.SHA256.Digest
        }
        private let root: URL
        private let release: () -> Void
        private var pages = [String: Page]()
        private(set) var count = 0

        init?() {
            let box = EngineTempBox.shared
            guard let directory = box.protectedTempDirectory() else { return nil }
            let root = URL(fileURLWithPath: directory.path, isDirectory: true)
            do { try DocumentImportJournal.protectScratch(root) } catch { box.dispose(directory); return nil }
            self.root = root
            self.release = { box.dispose(directory) }
        }

        deinit { self.release() }

        fileprivate func stage(_ name: String, data: Data, digest: CryptoKit.SHA256.Digest, count: Int) throws {
            let url = self.root.appendingPathComponent(UUID().uuidString)
            try data.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
            self.pages[name] = Page(url: url, digest: digest)
            self.count += count
        }

        func read(allowed: () -> Bool, append: (JerkgramProfileArchiveRow) throws -> Void) throws {
            var count = 0
            let decoder = JSONDecoder()
            for name in self.pages.keys.sorted() {
                guard allowed(), let page = self.pages[name] else { throw DocumentProfileHistory.Failure.invalid }
                let fd = open(page.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw DocumentProfileHistory.Failure.invalid }
                defer { _ = close(fd) }
                var bytes = Data()
                _ = try DocumentHistoryStore.pages(fd, limit: 4 * 1024 * 1024, allowed: allowed) { bytes.append($0) }
                guard CryptoKit.SHA256.hash(data: bytes) == page.digest, allowed() else { throw DocumentProfileHistory.Failure.invalid }
                for row in try decoder.decode([JerkgramProfileArchiveRow].self, from: bytes) where row.table != "metadata" {
                    try append(row)
                    count += 1
                }
            }
            guard count == self.count else { throw DocumentProfileHistory.Failure.invalid }
        }
    }
    struct Contents {
        enum Format: Equatable {
            case v2
            case v3(environmentRecorded: Bool)
        }
        let format: Format
        let settings: PersonalSettingsArchive
        let profiles: JerkgramPortableProfiles?
        let history: DocumentMessageHistory?
        let media: DocumentArchiveMedia.Pending?
        let observer: ObserverInput?
        let skippedHistory: Bool
    }
    private(set) var profiles: JerkgramPortableProfiles?
    private var format: Contents.Format?
    var contents: Contents? {
        // A verification pass has no staged files to hand to an importer.
        guard self.stageMedia, let format else { return nil }
        return self.settings.map { Contents(format: format, settings: $0, profiles: self.profiles, history: self.history, media: self.pendingMedia,
            observer: (self.observer?.hasDatabaseRows == true || self.unprojectedProfiles) ? self.pendingRows : nil, skippedHistory: self.skippedHistory) }
    }
    private var unsupportedHistory = false
    private var unprojectedProfiles = false
    private var extraFiles = Set<String>()
    var skippedHistory: Bool { self.unsupportedHistory || self.unprojectedProfiles || self.validatedMedia != self.extraFiles.count }

    // Seeing a file in our own ZIP verifies an export only. Importing the
    // same ZIP does not grant permission to attach its bytes to live rows.
    func matchesExportedMedia(_ expected: [String: DocumentProfileHistory.Media]) -> Bool {
        guard !self.unsupportedHistory, self.validatedMedia == self.extraFiles.count,
              self.extraFiles.count == expected.count else { return false }
        for (path, file) in expected {
            guard self.extraFiles.contains(path), let entry = self.files[path],
                  entry.bytes == file.bytes, entry.matches(file.sha256) else { return false }
        }
        return true
    }
    private let retentionPath: String?
    private(set) var settings: PersonalSettingsArchive?

    init(settingsAccount: Int64? = nil, stageMedia: Bool = true, verifying profiles: JerkgramPortableProfiles? = nil,
         verifyingDatabase: Bool = false,
         cancelled: @escaping () -> Bool) {
        self.stageMedia = stageMedia
        self.mediaPrefix = settingsAccount.map { "accounts/\($0)/native-media/" }
        self.canonicalPrefix = settingsAccount.map { "accounts/\($0)/canonical-media/" }
        self.settingsAccount = settingsAccount
        self.eventsPath = settingsAccount.map { "accounts/\($0)/events.json" }
        self.observer = settingsAccount.map { DocumentProfileHistory(account: $0, verifying: profiles, verifyingDatabase: verifyingDatabase) }
        self.settingsPath = settingsAccount.map(PersonalSettingsArchive.path)
        self.retentionPath = settingsAccount.map(PersonalSettingsArchive.retentionPath)
        self.cancelled = cancelled
    }

    func begin(_ name: String) -> Bool {
        guard self.currentName == nil, !name.isEmpty else { return false }
        if name == Self.manifestName {
            guard self.manifest.isEmpty else { return false }
        } else {
            guard self.files.count < Self.fileLimit, self.files[name] == nil else { return false }
        }
        self.currentMedia = false
        if self.stageMedia, let path = self.mediaPath(name) {
            self.currentMedia = true
            if self.pendingMedia == nil { self.pendingMedia = DocumentArchiveMedia.Pending.make() }
            guard let media = self.pendingMedia, !self.cancelled() else { return false }
            do { try media.begin(path) } catch { return false }
        }
        self.currentName = name
        self.currentSize = 0
        return true
    }

    func append(_ buffer: UnsafeRawBufferPointer) -> Bool {
        guard let name = self.currentName, Int64(buffer.count) <= Self.byteLimit - self.total else { return false }
        if name == Self.manifestName {
            guard buffer.count <= Self.manifestLimit - self.manifest.count else { return false }
            self.manifest.append(contentsOf: buffer.bindMemory(to: UInt8.self))
        } else {
            if name == self.settingsPath {
                // Includes base64 expansion of the bounded folder (8 MiB) and tag (4 MiB) fields.
                guard buffer.count <= 18 * 1024 * 1024 - self.payload.count else { return false }
                self.payload.append(contentsOf: buffer.bindMemory(to: UInt8.self))
            } else if let prefix = self.observer?.prefix, name.hasPrefix(prefix) {
                guard buffer.count <= 4 * 1024 * 1024 - self.observerPage.count else { return false }
                self.observerPage.append(contentsOf: buffer.bindMemory(to: UInt8.self))
            } else if name == self.eventsPath {
                guard buffer.count <= DocumentMessageHistory.limit - self.eventBytes.count else { return false }
                self.eventBytes.append(contentsOf: buffer.bindMemory(to: UInt8.self))
            } else if name == self.retentionPath {
                guard buffer.count <= 18 * 1024 * 1024 - self.retentionPayload.count else { return false }
                self.retentionPayload.append(contentsOf: buffer.bindMemory(to: UInt8.self))
            }
            if self.currentMedia {
                guard let media = self.pendingMedia, !self.cancelled() else { return false }
                do { try media.append(buffer) } catch { return false }
            }
            self.currentDigest.update(bufferPointer: buffer)
        }
        self.currentSize += Int64(buffer.count)
        self.total += Int64(buffer.count)
        return true
    }

    func end() -> Bool {
        guard let name = self.currentName else { return false }
        self.currentName = nil
        if name == Self.manifestName {
            return !self.manifest.isEmpty
        }
        let hash = self.currentDigest.finalize()
        if let prefix = self.observer?.prefix, name.hasPrefix(prefix) {
            do {
                try self.observer?.receive(name, data: self.observerPage, cancelled: self.cancelled)
                if self.stageMedia {
                    if self.pendingRows == nil { self.pendingRows = ObserverInput() }
                    guard let pending = self.pendingRows, let observer = self.observer else { return false }
                    try pending.stage(name, data: self.observerPage, digest: hash,
                        count: observer.lastPageRecordCount)
                }
                self.observerPage.removeAll(keepingCapacity: true)
            } catch { return false }
        }
        if self.currentMedia {
            guard let media = self.pendingMedia else { return false }
            do { try media.end() } catch { return false }
        }
        self.files[name] = Fingerprint(bytes: self.currentSize, sha256: hash)
        self.currentDigest = CryptoKit.SHA256()
        return true
    }

    func result() -> DocumentArchiveInspection {
        self.format = nil
        self.settings = nil
        self.profiles = nil
        self.history = nil
        self.unsupportedHistory = false
        self.unprojectedProfiles = false
        self.extraFiles.removeAll()
        let decoder = JSONDecoder()
        guard !self.cancelled(), self.currentName == nil,
              let header = try? decoder.decode(Header.self, from: self.manifest) else { return .failed }
        func matches(path: String, bytes: Int64, hash: String) -> Bool {
            guard !self.cancelled(), let actual = self.files[path] else { return false }
            return bytes == actual.bytes && actual.matches(hash)
        }
        self.validatedMedia = 0
        var references = [String: DocumentMessageHistory.Event]()
        var detached = [DocumentArchiveMedia]()
        var importedProfiles: JerkgramPortableProfiles?
        let groups: [Manifest.Group]
        switch header.schemaVersion {
        case 2:
            guard self.files.count <= Self.payloadLimit,
                  let metadata = try? decoder.decode(Manifest.self, from: self.manifest) else { return .failed }
            groups = metadata.accounts
        case 3:
            // Verify the ordinary file table separately from basic payload
            // descriptors. Never infer content types or permissions from paths.
            guard let metadata = try? decoder.decode(ExpandedManifest.self, from: self.manifest),
                  metadata.files.count == self.files.count else { return .failed }
            if let id = self.settingsAccount {
                guard metadata.accountPeerId == id, let declared = metadata.observer, declared.accountPeerId == id,
                      let observer = self.observer else { return .failed }
                if let version = declared.version, let pages = declared.pages, let counts = declared.tableCounts {
                    guard observer.matches(.init(version: version, accountPeerId: id, pages: pages, tableCounts: counts)) else { return .failed }
                    importedProfiles = observer.profiles
                    self.unprojectedProfiles = observer.unsupported
                } else if declared.version != nil || declared.pages != nil || declared.tableCounts != nil ||
                          metadata.files.contains(where: { $0.relativePath.hasPrefix(observer.prefix) }) {
                    return .failed
                }
                let paths = Set(metadata.account.payloads.map(\.relativePath))
                for file in metadata.files where !paths.contains(file.relativePath) && !file.relativePath.hasPrefix(observer.prefix) {
                    self.extraFiles.insert(file.relativePath)
                    if let path = self.mediaPath(file.relativePath) {
                        let attachment = DocumentArchiveMedia(owner: id, path: path, bytes: file.byteCount,
                            sha256: file.sha256.lowercased(), modified: file.modifiedAt)
                        if attachment.isCanonical {
                            guard (try? attachment.validate()) != nil else { return .failed }
                            detached.append(attachment)
                        } else if let event = try? attachment.event() {
                            guard references.updateValue(event, forKey: path) == nil else { return .failed }
                            detached.append(attachment)
                        }
                    }
                }
            }
            var declared = Set<String>()
            for entry in metadata.files {
                guard declared.insert(entry.relativePath).inserted,
                      matches(path: entry.relativePath, bytes: entry.byteCount, hash: entry.sha256) else { return .failed }
            }
            groups = [metadata.account]
        default:
            return .unsupportedVersion
        }
        var basic = Set<String>()
        for group in groups {
            for item in group.payloads {
                guard basic.count < Self.payloadLimit, item.recordCount >= 0,
                      basic.insert(item.relativePath).inserted,
                      matches(path: item.relativePath, bytes: item.uncompressedBytes, hash: item.sha256) else { return .failed }
            }
        }
        guard !self.cancelled(), !self.files.isEmpty,
              header.schemaVersion == 3 || basic.count == self.files.count else { return .failed }
        if let id = self.settingsAccount {
            guard header.environment == nil || header.environment == "production" else { return .failed }
            let matching = groups.filter { $0.accountPeerId == id }
            guard matching.count == 1, let group = matching.first else { return .failed }
            let policies = group.payloads.filter { $0.component == "retentionPolicies" }
            var retention: (data: Data, records: Int)?
            if let path = self.retentionPath, self.files[path] != nil {
                guard policies.count == 1, let policy = policies.first, policy.relativePath == path else { return .failed }
                retention = (self.retentionPayload, policy.recordCount)
            } else if !policies.isEmpty { return .failed }
            let descriptors = group.payloads.filter { $0.component == "settingsSnapshot" }
            guard descriptors.count == 1, let descriptor = descriptors.first, descriptor.relativePath == self.settingsPath,
                  let values = PersonalSettingsArchive.admitted(self.payload, account: id, recordCount: descriptor.recordCount, retention: retention),
                  !self.cancelled() else { return .failed }
            let eventDescriptors = group.payloads.filter { $0.component == "canonicalEvents" }
            if let path = self.eventsPath, self.files[path] != nil {
                guard eventDescriptors.count == 1, let descriptor = eventDescriptors.first, descriptor.relativePath == path else { return .failed }
                let events = DocumentMessageHistory(owner: id)
                guard let supported = try? events.merge(self.eventBytes, declared: descriptor.recordCount,
                    media: references, detachMedia: self.stageMedia,
                    allowed: { !self.cancelled() }) else { return .failed }
                self.eventBytes = Data()
                if !supported { self.unsupportedHistory = true }
                self.history = events
            } else if !eventDescriptors.isEmpty { return .failed }
            if group.payloads.contains(where: { item in
                item.component != "settingsSnapshot" && item.component != "retentionPolicies" && item.component != "canonicalEvents"
            }) { self.unsupportedHistory = true }
            for file in detached where file.isCanonical {
                guard let history = self.history, let index = history.canonicalMedia.firstIndex(of: file.path),
                      history.canonicalMedia[index].utf8.elementsEqual(file.path.utf8),
                      history.mediaSizes[file.path].map({ $0 == file.bytes }) ?? true else { return .failed }
            }
            if self.stageMedia && !detached.isEmpty {
                guard let pending = self.pendingMedia, !self.cancelled() else { return .failed }
                do { try pending.admit(detached) } catch { return .failed }
            }
            // Both paths checked the manifest, streamed digests and references.
            // Only import also needs to create and admit a second copy.
            self.validatedMedia = detached.count
            self.profiles = importedProfiles
            self.format = header.schemaVersion == 2 ? .v2 : .v3(environmentRecorded: header.environment != nil)
            self.settings = values
        }
        let digest = CryptoKit.SHA256.hash(data: self.manifest).map { String(format: "%02x", $0) }.joined()
        return .inventoryMatched(version: header.schemaVersion, files: self.files.count, bytes: self.total - Int64(self.manifest.count), manifestSHA256: digest)
    }

    // Never inspect the plaintext until the entire envelope has been
    // authenticated. The same path verifies encrypted exports before sharing.
    func inspectProtected(_ archive: URL, code: DocumentRecoveryCode) -> DocumentArchiveInspection {
        guard !self.cancelled() else { return .failed }
        let owner = EngineTempBox.shared
        guard let directory = owner.protectedTempDirectory() else { return .failed }
        defer { owner.dispose(directory) }
        let root = URL(fileURLWithPath: directory.path, isDirectory: true)
        return self.inspectProtected(archive, code: code, scratchDirectory: root)
    }

    func inspectProtected(_ archive: URL, code: DocumentRecoveryCode, scratchDirectory root: URL) -> DocumentArchiveInspection {
        self.settings = nil
        self.profiles = nil
        self.history = nil
        guard !self.cancelled() else { return .failed }
        let inner = root.appendingPathComponent("inner.zip")
        do { try DocumentImportJournal.protectScratch(root) } catch { return .failed }
        let status = JGOpenPortableArchive(archive.path, inner.path, code.value, Self.envelopeLimit, { context in
            guard let context else { return 1 }
            return Unmanaged<DocumentArchiveReader>.fromOpaque(context).takeUnretainedValue().cancelled() ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
        guard status == 0 else { return .failed }
        defer { try? FileManager.default.removeItem(at: inner) }
        guard !self.cancelled() else { return .failed }
        return self.inspect(inner, scratchDirectory: root)
    }

    // Only an already admitted, immutable, local picker copy. Neither the
    // selected input nor any account data is modified, published or retained.
    func inspect(_ copy: URL) -> DocumentArchiveInspection {
        guard !self.cancelled() else { return .failed }
        let owner = EngineTempBox.shared
        guard let directory = owner.protectedTempDirectory() else { return .failed }
        defer { owner.dispose(directory) }
        return self.inspect(copy, scratchDirectory: URL(fileURLWithPath: directory.path, isDirectory: true))
    }

    // One fresh, private collision-probe directory per inspection. Never
    // use the parent of an imported file. Its lifetime belongs to the caller.
    func inspect(_ copy: URL, scratchDirectory directory: URL) -> DocumentArchiveInspection {
        self.settings = nil
        self.profiles = nil
        self.history = nil
        guard !self.cancelled(), copy.isFileURL, (copy.host ?? "").isEmpty,
              !copy.path.utf8.contains(0) else { return .failed }
        let scratch = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard scratch >= 0 else { return .failed }
        defer { _ = close(scratch) }
        do {
            try DocumentImportJournal.protectScratch(directory)
        } catch {
            return .failed
        }

        // C invokes both callbacks synchronously. The reader outlives the
        // final callback and is never retained by ZipArchive.
        let staged = copy.withUnsafeFileSystemRepresentation { path in
            JGInspectDocumentZip(path, scratch, UInt64(Self.byteLimit), 65536, { context in
                guard let context else { return 1 }
                return Unmanaged<DocumentArchiveReader>.fromOpaque(context).takeUnretainedValue().cancelled() ? 1 : 0
            }, { context, name, bytes, count in
                guard let context else { return 1 }
                let reader = Unmanaged<DocumentArchiveReader>.fromOpaque(context).takeUnretainedValue()
                if let name {
                    return reader.begin(String(cString: name)) ? 0 : 1
                } else if let bytes {
                    return reader.append(UnsafeRawBufferPointer(start: bytes, count: Int(count))) ? 0 : 1
                } else {
                    return reader.end() ? 0 : 1
                }
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        guard staged == JGZipStaged else { return .failed }
        return self.result()
    }
}

func inspectDocumentArchiveCopy(_ copy: URL) -> Signal<DocumentArchiveInspection, NoError> {
    return readDocumentArchiveCopy(copy, settingsAccount: nil) |> map { $0.0 }
}

func readDocumentArchiveCopy(_ copy: URL, settingsAccount: Int64?, allowed: @escaping () -> Bool = { true },
                             requestCode: (() -> Signal<String?, NoError>)? = nil) -> Signal<(DocumentArchiveInspection, DocumentArchiveReader.Contents?), NoError> {
    return Signal { subscriber in
        let cancelled = Atomic(value: false)
        let prompt = MetaDisposable()
        let stopped = { cancelled.with { $0 } || !allowed() }
        let finish: (DocumentArchiveInspection, DocumentArchiveReader.Contents?) -> Void = { inspection, settings in
            guard !cancelled.with({ $0 }) else { return }
            if allowed() { subscriber.putNext((inspection, settings)) }
            subscriber.putCompletion()
        }
        Queue.concurrentDefaultQueue().async {
            guard copy.isFileURL, (copy.host ?? "").isEmpty, !copy.path.utf8.contains(0), !stopped() else {
                finish(.failed, nil)
                return
            }
            let accessed = copy.startAccessingSecurityScopedResource()
            let staged: PendingProtectedDocument?
            do {
                defer { if accessed { copy.stopAccessingSecurityScopedResource() } }
                let kind = JerkgramInspectProtectedArchive(copy.path, DocumentArchiveReader.envelopeLimit)
                if kind == 0 {
                    let reader = DocumentArchiveReader(settingsAccount: settingsAccount, cancelled: stopped)
                    let inspection = reader.inspect(copy)
                    finish(inspection, reader.contents)
                    return
                }
                guard kind == 1, requestCode != nil else { finish(.failed, nil); return }
                staged = PendingProtectedDocument(copy, cancelled: stopped)
            }
            guard let staged, let requestCode, !stopped() else { finish(.failed, nil); return }
            Queue.mainQueue().async {
                guard !stopped() else { finish(.failed, nil); return }
                prompt.set((requestCode() |> then(.single(nil)) |> take(1)).start(next: { entry in
                    guard let entry else { finish(.cancelled, nil); return }
                    guard let code = DocumentRecoveryCode(entry) else { finish(.invalidRecoveryCode, nil); return }
                    Queue.concurrentDefaultQueue().async {
                        guard !stopped() else { finish(.failed, nil); return }
                        let reader = DocumentArchiveReader(settingsAccount: settingsAccount, cancelled: stopped)
                        let result = reader.inspectProtected(staged.file, code: code)
                        finish(result, reader.contents)
                    }
                }))
            }
        }
        return ActionDisposable {
            _ = cancelled.swap(true)
            prompt.dispose()
        }
    }
}
