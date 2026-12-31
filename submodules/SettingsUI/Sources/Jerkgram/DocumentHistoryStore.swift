import Foundation
import CryptoKit
import Darwin
#if os(iOS)
import Security
#endif

/// Imported events are account-local backup data. The live message index is
/// exclusively owned by Postbox. Do not copy imported ids into that index.
struct DocumentHistoryStore {
    struct Review: Equatable {
        fileprivate let owner: DocumentImportJournal.Owner
        fileprivate let digest: Data
        let bytes: Int64
        let footprint: DocumentMessageHistory.Footprint
        fileprivate let device: UInt64
        fileprivate let inode: UInt64
        fileprivate let seconds: Int64
        fileprivate let nanos: Int64

        fileprivate init(owner: DocumentImportJournal.Owner, data: Data, info: stat, footprint: DocumentMessageHistory.Footprint) {
            self.footprint = footprint
            self.owner = owner
            self.digest = Data(SHA256.hash(data: data))
            self.bytes = Int64(data.count)
            self.device = UInt64(truncatingIfNeeded: info.st_dev)
            self.inode = UInt64(info.st_ino)
            self.seconds = Int64(info.st_ctimespec.tv_sec)
            self.nanos = Int64(info.st_ctimespec.tv_nsec)
        }

        fileprivate func matches(_ info: stat) -> Bool {
            return self.device == UInt64(truncatingIfNeeded: info.st_dev) && self.inode == UInt64(info.st_ino)
                && self.bytes == info.st_size && self.seconds == info.st_ctimespec.tv_sec && self.nanos == info.st_ctimespec.tv_nsec
                && info.st_nlink == 1 && (info.st_mode & S_IFMT) == S_IFREG
        }
    }

    let owner: DocumentImportJournal.Owner
    let directory: URL
    private let filename = "events.json"
    private typealias Failure = DocumentMessageHistory.Failure

    init(base: URL, owner: DocumentImportJournal.Owner) {
        self.owner = owner
        self.directory = base.appendingPathComponent("jerkgram-history-\(UInt64(bitPattern: owner.recordId))-\(owner.peerId)", isDirectory: true)
    }

    // An absent archive is a valid, empty source. An unreadable one is not.
    private func read(allowed: () -> Bool) throws -> (data: Data, info: stat)? {
        guard allowed(), !self.owner.isTesting, self.owner.peerId > 0 else { throw Failure.unavailable }
        let directory = open(self.directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        defer { _ = close(directory) }
        let file = openat(directory, self.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        defer { _ = close(file) }
        var data = Data()
        let info = try Self.pages(file, allowed: allowed) { data.append($0) }
        return (data, info)
    }

    static func pages(_ file: Int32, limit: Int = DocumentMessageHistory.limit, allowed: () -> Bool, consume: (Data) throws -> Void) throws -> stat {
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= limit else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        var remaining = Int(info.st_size)
        while remaining > 0 {
            guard allowed(), let page = try handle.read(upToCount: min(262144, remaining)),
                  !page.isEmpty else { throw Failure.unavailable }
            try consume(page)
            remaining -= page.count
        }
        var end = stat()
        guard fstat(file, &end) == 0, end.st_size == info.st_size, end.st_nlink == 1,
              end.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec, end.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
              allowed() else { throw Failure.unavailable }
        return end
    }

    private static func verify(_ file: Int32, equals data: Data, allowed: () -> Bool) throws {
        var offset = 0
        _ = try self.pages(file, allowed: allowed) { page in
            guard page.count <= data.count - offset,
                  data[offset..<(offset + page.count)].elementsEqual(page) else { throw Failure.invalid }
            offset += page.count
        }
        guard offset == data.count else { throw Failure.invalid }
    }

    private func load(allowed: () -> Bool) throws -> (DocumentMessageHistory, Review?) {
        let history = DocumentMessageHistory(owner: self.owner.peerId)
        guard let (data, info) = try self.read(allowed: allowed) else { return (history, nil) }
        guard try history.merge(data, declared: nil, allowed: allowed), history.encoded == data else { throw Failure.invalid }
        let review = Review(owner: self.owner, data: data, info: info, footprint: history.footprint)
        return (history, review)
    }

    func review(allowed: () -> Bool) throws -> Review? {
        return try self.load(allowed: allowed).1
    }

    /// One format per log. Authenticate each old envelope before decoding
    /// JSON. Never create a key, change the old log or replace its index.
    struct LegacyFrames {
        private static let prefix = Data("JG1:".utf8)
        private var encrypted: Bool?
        private var openFrame: ((Data) throws -> Data)?
        private var record = Data()
        private var decoded = 0

        mutating func receive(_ page: Data, allowed: () -> Bool, opener: () throws -> ((Data) throws -> Data),
                              consume: (Data) throws -> Void) throws {
            try self.receiveLines(page, allowed: allowed, opener: opener) { bytes in
                var array = Data(capacity: bytes.count + 2)
                array.append(91)
                array.append(bytes)
                array.append(93)
                try consume(array)
            }
        }

        mutating func receiveLines(_ page: Data, allowed: () -> Bool, opener: () throws -> ((Data) throws -> Data),
                                   consume: (Data) throws -> Void) throws {
            var start = page.startIndex
            while let end = page[start...].firstIndex(of: 10) {
                guard allowed() else { throw Failure.unavailable }
                self.record.append(page[start..<end])
                let protected = self.record.starts(with: Self.prefix)
                guard self.encrypted == nil || self.encrypted == protected else { throw Failure.invalid }
                self.encrypted = protected
                let bytes: Data
                if protected {
                    if self.openFrame == nil { self.openFrame = try opener() }
                    guard let openFrame = self.openFrame,
                          let combined = Data(base64Encoded: Data(self.record.dropFirst(Self.prefix.count))),
                          allowed() else { throw Failure.invalid }
                    bytes = try openFrame(combined)
                    guard !bytes.contains(10), !bytes.contains(13) else { throw Failure.invalid }
                } else {
                    bytes = self.record
                }
                self.record = Data()
                guard !bytes.isEmpty, bytes.count < DocumentMessageHistory.limit - self.decoded, allowed() else { throw Failure.invalid }
                self.decoded += bytes.count + 1
                try consume(bytes)
                start = end + 1
            }
            self.record.append(page[start...])
            if self.record.count > DocumentMessageHistory.limit && !self.record.starts(with: Self.prefix) { throw Failure.invalid }
        }

        func finish() throws {
            guard self.record.isEmpty else { throw Failure.invalid }
        }

        #if os(iOS)
        static func reader(key: SymmetricKey, peer: Int64) -> (Data) throws -> Data {
            let context = Data("Jerkgram.PrivateArchive.v1:\(peer):events".utf8)
            return { data in
                try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: context)
            }
        }
        #endif

        static func existingReader(peer: Int64) throws -> (Data) throws -> Data {
            #if os(iOS)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "Jerkgram.PrivateArchive.AEAD.v1",
                kSecAttrAccount as String: String(peer),
                kSecAttrSynchronizable as String: false,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let bytes = result as? Data, bytes.count == 32 else { throw Failure.unavailable }
            return self.reader(key: SymmetricKey(data: bytes), peer: peer)
            #else
            throw Failure.unavailable
            #endif
        }
    }

    /// The caller has an exclusive production owner token for this peer.
    func export(legacyRoot: URL?, media: [String: DocumentMessageHistory.Event] = [:], allowed: () -> Bool) throws -> DocumentMessageHistory {
        let (history, _) = try self.load(allowed: allowed)
        guard let root = legacyRoot else { throw Failure.unavailable }
        // A missing log is fine. A symlink (even a broken intermediate
        // directory) must not be mistaken for an empty account or followed.
        var directory = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { throw Failure.unavailable }
        defer { _ = close(directory) }
        for part in ["Jerkgram", "accounts", String(self.owner.peerId)] {
            let child = openat(directory, part, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard child >= 0 else {
                if errno == ENOENT { return history }
                throw Failure.unavailable
            }
            _ = close(directory)
            directory = child
        }
        let file = openat(directory, "events.jsonl", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else {
            if errno == ENOENT { return history }
            throw Failure.unavailable
        }
        defer { _ = close(file) }

        var frames = LegacyFrames()
        let log = DocumentMessageHistory.LegacyLog(root: root)
        _ = try Self.pages(file, limit: DocumentMessageHistory.limit * 2, allowed: allowed) { page in
            try frames.receive(page, allowed: allowed, opener: {
                try LegacyFrames.existingReader(peer: self.owner.peerId)
            }, consume: { row in
                guard try history.merge(row, declared: 1, media: media, legacy: log, allowed: allowed) else { throw Failure.invalid }
            })
        }
        try frames.finish()
        return history
    }

    /// Callers hold the same write lease as settings imports and storage
    /// cleanup. Stage and verify the replacement before changing the old file.
    func install(_ addition: DocumentMessageHistory, allowed: () -> Bool) throws {
        guard self.owner.peerId == addition.owner, allowed() else { throw Failure.invalid }
        let (history, previous) = try self.load(allowed: allowed)
        guard addition.count > 0 else { return }
        let bytes: Data
        if previous != nil {
            let count = history.count
            guard try history.merge(addition.encoded, declared: addition.count, allowed: allowed) else { throw Failure.invalid }
            if count == history.count { return }
            bytes = history.encoded
        } else {
            bytes = addition.encoded
        }
        try self.publish(bytes, replacing: previous, allowed: allowed)
    }

    private func publish(_ bytes: Data, replacing previous: Review?, allowed: () -> Bool) throws {
        let manager = FileManager.default
        if previous == nil {
            do {
                try manager.createDirectory(at: self.directory, withIntermediateDirectories: false,
                                            attributes: [.protectionKey: FileProtectionType.complete])
            } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        }
        try DocumentImportJournal.protectScratch(self.directory)
        try Self.replace(bytes, folder: self.directory, filename: self.filename, allowed: allowed) { directory in
            self.matches(previous, in: directory)
        }
    }

    private static func replace(_ bytes: Data, folder: URL, filename: String, allowed: () -> Bool,
                                ready: (DocumentImportJournal.DirectoryLease) throws -> Bool) throws {
        let manager = FileManager.default
        guard let directory = DocumentImportJournal.DirectoryLease(folder) else { throw Failure.unavailable }
        let name = UUID().uuidString + ".tmp"
        guard allowed(), directory.matches(folder) else { throw Failure.unavailable }
        let fd = openat(directory.fd, name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Failure.unavailable }
        defer { _ = close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { throw Failure.unavailable }
        func originalStage() -> Bool {
            var current = stat()
            return fstatat(directory.fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0 && current.st_ino == before.st_ino &&
                current.st_dev == before.st_dev && current.st_nlink == 1 && (current.st_mode & S_IFMT) == S_IFREG
        }
        var installed = false
        defer { if !installed && originalStage() { _ = unlinkat(directory.fd, name, 0) } }
        guard originalStage(), directory.matches(folder) else { throw Failure.unavailable }
        #if os(iOS)
        let path = folder.appendingPathComponent(name).path
        try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
        #if !targetEnvironment(simulator)
        guard try manager.attributesOfItem(atPath: path)[.protectionKey] as? FileProtectionType == .complete else {
            throw Failure.unavailable
        }
        #endif
        #endif
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        for start in stride(from: 0, to: bytes.count, by: 262144) {
            guard allowed() else { throw Failure.unavailable }
            try handle.write(contentsOf: bytes[start..<min(bytes.count, start + 262144)])
        }
        guard fsync(fd) == 0, lseek(fd, 0, SEEK_SET) == 0 else { throw Failure.unavailable }
        try Self.verify(fd, equals: bytes, allowed: allowed)
        guard allowed(), originalStage(), directory.matches(folder), try ready(directory),
              originalStage(), directory.matches(folder),
              renameat(directory.fd, name, directory.fd, filename) == 0 else { throw Failure.unavailable }
        installed = true
        guard directory.matches(folder) else { throw Failure.unavailable }
        let check = openat(directory.fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard check >= 0 else { throw Failure.unavailable }
        defer { _ = close(check) }
        var actual = stat()
        guard fstat(check, &actual) == 0, actual.st_dev == before.st_dev, actual.st_ino == before.st_ino else { throw Failure.unavailable }
        try Self.verify(check, equals: bytes, allowed: allowed)
    }

    private func matches(_ expected: Review?, in directory: DocumentImportJournal.DirectoryLease) -> Bool {
        guard directory.matches(self.directory) else { return false }
        var actual = stat()
        guard fstatat(directory.fd, self.filename, &actual, AT_SYMLINK_NOFOLLOW) == 0 else {
            return expected == nil && errno == ENOENT
        }
        return expected?.matches(actual) == true
    }

    func clear(_ review: Review, categories: DocumentMessageHistory.Removal, allowed: () -> Bool) throws {
        guard allowed(), self.owner == review.owner, let (data, info) = try self.read(allowed: allowed),
              review.matches(info), Data(SHA256.hash(data: data)) == review.digest else { throw Failure.unavailable }
        let history = DocumentMessageHistory(owner: self.owner.peerId)
        guard try history.merge(data, declared: nil, removal: categories, allowed: allowed) else { throw Failure.invalid }
        if history.count == 0 {
            try self.remove(review, allowed: allowed)
        } else if history.encoded != data {
            try self.publish(history.encoded, replacing: review, allowed: allowed)
        }
    }

    func remove(_ review: Review, allowed: () -> Bool) throws {
        guard allowed(), self.owner == review.owner,
              let directory = DocumentImportJournal.DirectoryLease(self.directory),
              try self.review(allowed: allowed) == review, allowed(), self.matches(review, in: directory),
              unlinkat(directory.fd, self.filename, 0) == 0, self.matches(nil, in: directory) else { throw Failure.unavailable }
    }
}

// The 203 log lives under Documents, separately from imported events.json.
// Only the local scan can nominate a file for cleanup. A picked document,
// an archive manifest and a previous interrupted operation never do so.
extension DocumentHistoryStore {
    struct LegacyReview {
        struct ReplacementTooLarge: Error {}

        private struct Version: Equatable {
            let device: UInt64
            let inode: UInt64
            let bytes: Int64
            let seconds: Int64
            let nanos: Int64

            init(_ info: stat) throws {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size >= 0 else { throw Failure.invalid }
                self.device = UInt64(truncatingIfNeeded: info.st_dev)
                self.inode = UInt64(info.st_ino)
                self.bytes = Int64(info.st_size)
                self.seconds = Int64(info.st_ctimespec.tv_sec)
                self.nanos = Int64(info.st_ctimespec.tv_nsec)
            }

            static func read(_ fd: Int32, _ name: String) throws -> Self? {
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { return nil }
                    throw Failure.unavailable
                }
                return try Self(info)
            }
        }

        // Disposable only if it can be reproduced exactly from the original
        // bytes. Offsets and lengths include the terminating LF in Build203.
        private struct Index: Encodable {
            struct Locator: Encodable {
                let kind: String
                let relativeFile: String
                let eventId: String
            }
            let accountPeerId: Int64
            let chatPeerId: Int64
            let eventId: String
            let sequence: Int64
            let kind: String
            let senderPeerId: Int64?
            let observedAtMs: Int64
            let byteOffset: Int
            let byteLength: Int
            let messageNamespace: Int32?
            let messageId: Int32?
            let locator: Locator
        }

        private let owner: DocumentImportJournal.Owner
        private let folder: URL
        private let logName = "events.jsonl"
        private let indexName = "events.index.jsonl"
        private var log: Version?
        private var index: Version?
        private var media = [Data: Version]()
        private var invalidMedia = false
        private(set) var mediaBytes: Int64 = 0
        var logBytes: Int64 { self.log?.bytes ?? 0 }
        var hasEventData: Bool { self.logBytes > 0 || (self.index?.bytes ?? 0) > 0 }

        init(documents: URL, owner: DocumentImportJournal.Owner) {
            self.owner = owner
            self.folder = documents.appendingPathComponent("Jerkgram/accounts/\(owner.peerId)", isDirectory: true)
        }

        mutating func record(_ relative: String, bytes: Int64) throws {
            guard relative == self.logName || relative == self.indexName || relative.hasPrefix("media/") ||
                  relative.hasPrefix("recovered-media/") else { return }
            guard !self.owner.isTesting, self.owner.peerId > 0, bytes >= 0 else { throw Failure.invalid }
            let file = self.folder.appendingPathComponent(relative)
            var info = stat()
            if relative == self.logName || relative == self.indexName {
                guard lstat(file.path, &info) == 0, info.st_size == bytes else { throw Failure.invalid }
                if relative == self.logName { self.log = try Version(info) }
                else { self.index = try Version(info) }
                return
            }
            guard bytes <= Int64.max - self.mediaBytes else { throw Failure.invalid }
            self.mediaBytes += bytes
            let path = "accounts/\(self.owner.peerId)/" + relative
            guard DocumentMessageHistory.canonicalSuffix(path, owner: self.owner.peerId) == relative,
                  lstat(file.path, &info) == 0, info.st_size == bytes, let version = try? Version(info),
                  self.media.updateValue(version, forKey: Data(path.utf8)) == nil else {
                self.invalidMedia = true
                return
            }
        }

        private func matches(_ directory: DocumentImportJournal.DirectoryLease) throws -> Bool {
            guard self.folder.resolvingSymlinksInPath().standardizedFileURL.path == self.folder.standardizedFileURL.path,
                  directory.matches(self.folder), try Version.read(directory.fd, self.logName) == self.log,
                  try Version.read(directory.fd, self.indexName) == self.index else { return false }
            return true
        }

        private enum MediaPass { case verify, remove, verifyAbsent }

        // Walk from the held account directory. An expired file is acceptable
        // only if it is still missing, including after an interrupted unlink.
        private func checkMedia(_ paths: Set<Data>, in directory: DocumentImportJournal.DirectoryLease,
                                pass: MediaPass, allowed: () -> Bool) throws -> Bool {
            files: for key in paths {
                guard allowed() else { throw Failure.unavailable }
                let expected = pass == .verifyAbsent ? nil : self.media[key]
                guard let suffix = DocumentMessageHistory.canonicalSuffix(String(decoding: key, as: UTF8.self),
                                                                         owner: self.owner.peerId) else { return false }
                var parts = suffix.split(separator: "/").map(String.init)
                let name = parts.removeLast()
                var parent = directory.fd
                defer { if parent != directory.fd { _ = close(parent) } }
                for part in parts {
                    let child = openat(parent, part, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
                    if child < 0 {
                        guard errno == ENOENT && expected == nil else { return false }
                        continue files
                    }
                    if parent != directory.fd { _ = close(parent) }
                    parent = child
                }
                do {
                    guard try Version.read(parent, name) == expected else { return false }
                } catch { return false }
                if pass == .remove, let expected {
                    let url = self.folder.appendingPathComponent(suffix).deletingLastPathComponent()
                    var held = stat()
                    var current = stat()
                    guard allowed(), try self.matches(directory), fstat(parent, &held) == 0,
                          lstat(url.path, &current) == 0, current.st_dev == held.st_dev, current.st_ino == held.st_ino,
                          try Version.read(parent, name) == expected,
                          unlinkat(parent, name, 0) == 0, try Version.read(parent, name) == nil else { return false }
                }
            }
            return true
        }

        // Both readers validate the exact same log and optional index. Only
        // prepare builds a replacement. A nil path set disallows media edits
        // without blocking an independent history clear on a valid log.
        private func scan(owner: DocumentImportJournal.Owner, verifyMedia: Bool, allowed: () -> Bool,
                          consume: (DocumentMessageHistory.Event, Data, JSONEncoder) throws -> Void) throws -> Set<Data>? {
            guard allowed(), self.owner == owner, owner.peerId > 0, !owner.isTesting else { throw Failure.unavailable }
            guard let log = self.log else {
                guard (self.index?.bytes ?? 0) == 0 else { throw Failure.invalid }
                var info = stat()
                if lstat(self.folder.path, &info) == 0 {
                    guard let directory = DocumentImportJournal.DirectoryLease(self.folder),
                          try self.matches(directory) else { throw Failure.unavailable }
                } else if errno != ENOENT { throw Failure.unavailable }
                return self.media.isEmpty && !self.invalidMedia ? [] : nil
            }
            guard let directory = DocumentImportJournal.DirectoryLease(self.folder), try self.matches(directory) else {
                throw Failure.unavailable
            }
            let fd = openat(directory.fd, self.logName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw Failure.unavailable }
            defer { _ = close(fd) }
            var sidecar: FileHandle?
            if let index = self.index {
                let input = openat(directory.fd, self.indexName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard input >= 0 else { throw Failure.unavailable }
                sidecar = FileHandle(fileDescriptor: input, closeOnDealloc: true)
                var info = stat()
                guard fstat(input, &info) == 0, try Version(info) == index else { throw Failure.invalid }
            }

            var offset = 0
            var indexLength: Int64 = 0
            var validMedia = verifyMedia && !self.invalidMedia
            var matchedFiles = 0
            var seen = Set<String>()
            var referenced = Set<Data>()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let decoder = JSONDecoder()
            var frames = LegacyFrames()
            let source = try DocumentHistoryStore.pages(fd, allowed: allowed) { page in
                try frames.receiveLines(page, allowed: allowed, opener: { throw Failure.invalid }) { line in
                    let row = try DocumentMessageHistory.originalEvent(line, owner: owner.peerId, decoder: decoder, encoder: encoder)
                    guard seen.insert(row.eventId).inserted else { throw Failure.conflict }
                    if let sidecar {
                        let record = Index(accountPeerId: owner.peerId, chatPeerId: row.chatPeerId, eventId: row.eventId,
                            sequence: row.sequence, kind: row.kind, senderPeerId: row.senderPeerId, observedAtMs: row.observedAtMs,
                            byteOffset: offset, byteLength: line.count + 1, messageNamespace: row.messageNamespace,
                            messageId: row.messageId, locator: .init(kind: row.kind,
                                relativeFile: "accounts/\(owner.peerId)/events.jsonl", eventId: row.eventId))
                        var expected = try encoder.encode(record)
                        expected.append(10)
                        guard try sidecar.read(upToCount: expected.count) == expected else { throw Failure.invalid }
                        indexLength += Int64(expected.count)
                    }
                    offset += line.count + 1
                    if validMedia, let path = row.payload.mediaRelativePath {
                        let key = Data(path.utf8)
                        let first = referenced.insert(key).inserted
                        if let file = self.media[key] {
                            if row.payload.mediaByteCount != file.bytes { validMedia = false }
                            if first { matchedFiles += 1 }
                        }
                    }
                    try consume(row, line, encoder)
                }
            }
            try frames.finish()
            guard try Version(source) == log, offset == log.bytes, indexLength == (self.index?.bytes ?? 0),
                  allowed(), try self.matches(directory) else { throw Failure.unavailable }
            guard validMedia, matchedFiles == self.media.count else { return nil }
            let verified = try self.checkMedia(referenced, in: directory, pass: .verify, allowed: allowed)
            guard allowed(), try self.matches(directory) else { throw Failure.unavailable }
            return verified ? referenced : nil
        }

        func verifiedUsage(owner: DocumentImportJournal.Owner,
                           allowed: () -> Bool) throws -> (messages: Int64, media: Int64?, profiles: Int64) {
            var usage = DocumentMessageHistory.Footprint()
            let files = try self.scan(owner: owner, verifyMedia: true, allowed: allowed) { row, line, encoder in
                try usage.record(row, bytes: Int64(line.count + 1), encoder: encoder)
            }
            let verified = files != nil && usage.media <= Int64.max - self.mediaBytes
            return (usage.messages, verified ? usage.media + self.mediaBytes : nil, usage.profiles)
        }

        // Run under the transfer lease, off the main queue, before mutating
        // any owner. Never convert an encrypted JG1 source to plaintext.
        func prepare(owner: DocumentImportJournal.Owner, categories: DocumentMessageHistory.Removal,
                     allowed: () -> Bool) throws -> ((() -> Bool) throws -> Void)? {
            var changed = false
            var replacement = Data()
            let files = try self.scan(owner: owner, verifyMedia: categories.media, allowed: allowed) { row, line, encoder in
                let retained = categories.retained(row)
                if retained != row { changed = true }
                if let retained {
                    if retained == row { replacement.append(line) }
                    else { replacement.append(try encoder.encode(retained)) }
                    replacement.append(10)
                    guard replacement.count <= DocumentMessageHistory.limit else { throw ReplacementTooLarge() }
                }
            }
            guard !categories.media || files != nil else { throw Failure.invalid }
            guard changed else { return nil }
            return { [replacement] allowed in try self.commit(replacement, files: files, allowed: allowed) }
        }

        private func commit(_ replacement: Data, files: Set<Data>?, allowed: () -> Bool) throws {
            try DocumentHistoryStore.replace(replacement, folder: self.folder, filename: self.logName, allowed: allowed) { directory in
                guard allowed(), try self.matches(directory) else { return false }
                // Stage and verify the replacement first. Keep the original
                // ownership records until every selected file is gone so a
                // fresh, confirmed review can resume a partial unlink.
                if let files {
                    guard try self.checkMedia(files, in: directory, pass: .verify, allowed: allowed),
                          try self.checkMedia(files, in: directory, pass: .remove, allowed: allowed) else { return false }
                }
                guard allowed(), try self.matches(directory) else { return false }
                // Like 203, invalidate only the reproducible index before
                // publishing. A crash here leaves the old log recoverable.
                if self.index != nil && unlinkat(directory.fd, self.indexName, 0) != 0 { return false }
                guard allowed() else { return false }
                if let files, try !self.checkMedia(files, in: directory, pass: .verifyAbsent, allowed: allowed) { return false }
                guard try Version.read(directory.fd, self.indexName) == nil else { return false }
                return try Version.read(directory.fd, self.logName) == self.log
            }
        }
    }
}
