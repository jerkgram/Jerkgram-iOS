import Foundation
import CryptoKit
import Darwin
import TelegramCore

/// Build203 native-media is a detached file. It has no Postbox stable id,
/// observation or MediaBox capability. Never register it as a live attachment.
struct DocumentArchiveMedia: Codable, Equatable {
    let owner: Int64
    let path: String
    let bytes: Int64
    let sha256: String
    let modified: Double?

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var name: String { "media-" + Self.digest(self.path) }

    var isCanonical: Bool { self.path.hasPrefix("accounts/") }

    func archivePath() throws -> String {
        if self.isCanonical {
            guard let suffix = DocumentMessageHistory.canonicalSuffix(self.path, owner: self.owner) else { throw Failure.invalid }
            return "accounts/\(self.owner)/canonical-media/" + suffix
        }
        return "accounts/\(self.owner)/native-media/" + self.path
    }

    func validate() throws {
        if !self.isCanonical { _ = try self.event(); return }
        guard self.owner > 0, self.bytes >= 0, self.bytes <= DocumentArchiveReader.byteLimit,
              self.sha256.utf8.count == 64, self.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              self.modified?.isFinite != false else { throw Failure.invalid }
        _ = try self.archivePath()
    }

    func event() throws -> DocumentMessageHistory.Event {
        let parts = self.path.split(separator: "/", omittingEmptySubsequences: false)
        guard self.owner > 0, self.bytes > 0, self.bytes <= DocumentArchiveReader.byteLimit,
              self.sha256.utf8.count == 64, self.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              self.modified?.isFinite != false, parts.count == 2, !parts[1].isEmpty,
              parts[1].utf8.count <= 255, !parts[1].hasPrefix("."), !parts[1].contains("\\"),
              !parts[1].contains(":"), parts[1].rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure.invalid
        }
        let fields = parts[0].split(separator: "_", omittingEmptySubsequences: false)
        guard fields.count == 3, let chat = Int64(fields[0]), chat > 0,
              let namespace = Int32(fields[1]), namespace == Namespaces.Message.Cloud,
              let id = Int32(fields[2]), id > 0, "\(chat)_\(namespace)_\(id)" == parts[0] else { throw Failure.invalid }
        // Check the packed Postbox peer before constructing a PeerId.
        // Untrusted integers can exceed its representable id range.
        let raw = UInt64(chat)
        guard raw >> 59 == 0, ((raw >> 32) & 7) <= 2, raw & ~(UInt64(7) << 32) != 0 else { throw Failure.invalid }
        let digest = Self.digest("\(self.owner):\(self.bytes):\(self.sha256):\(self.path)")
        return .init(schemaVersion: 1, accountPeerId: self.owner, chatPeerId: chat, eventId: "native-media1-" + digest,
            sequence: 0, kind: "recoveredMedia", senderPeerId: nil, messageNamespace: namespace, messageId: id,
            observedAtMs: 0, payload: .init(text: String(parts[1]), previousText: nil,
                mediaKind: "native-retained-file", mediaByteCount: self.bytes,
                metadata: ["portableNativeMedia": "1", "nativeMediaPath": self.path, "nativeMediaSHA256": self.sha256]))
    }

    typealias Failure = DocumentMessageHistory.Failure
    typealias Owner = DocumentImportJournal.Owner
    typealias Directory = DocumentImportJournal.DirectoryLease

    /// A preview owns only private scratch. No entry name supplied by the
    /// picker goes into an open, rename or unlink call.
    final class Pending {
        let root: URL
        private let release: () -> Void
        private var staged: [String: URL] = [:]
        private var current: FileHandle?
        private(set) var files: [DocumentArchiveMedia] = []

        init?(root: URL, release: @escaping () -> Void) {
            do { try DocumentImportJournal.protectScratch(root) } catch { release(); return nil }
            self.root = root
            self.release = release
        }

        static func make() -> Pending? {
            let box = EngineTempBox.shared
            guard let directory = box.protectedTempDirectory() else { return nil }
            return Pending(root: URL(fileURLWithPath: directory.path, isDirectory: true), release: { box.dispose(directory) })
        }

        deinit {
            try? self.current?.close()
            self.release()
        }

        func begin(_ name: String) throws {
            guard self.current == nil, self.staged[name] == nil else { throw Failure.invalid }
            let folder = self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.protectionKey: FileProtectionType.complete])
            let target = folder.appendingPathComponent("payload")
            try Data().write(to: target, options: [.withoutOverwriting, .completeFileProtection])
            self.current = try FileHandle(forWritingTo: target)
            self.staged[name] = folder
        }

        func append(_ bytes: UnsafeRawBufferPointer) throws {
            guard let current = self.current else { throw Failure.invalid }
            try current.write(contentsOf: bytes)
        }

        func end() throws {
            guard let current = self.current else { throw Failure.invalid }
            try current.close()
            self.current = nil
        }

        func admit(_ files: [DocumentArchiveMedia]) throws {
            guard self.current == nil, self.files.isEmpty, files.allSatisfy({ self.staged[$0.path] != nil }) else { throw Failure.invalid }
            self.files = files
        }

        func folder(_ file: DocumentArchiveMedia) throws -> URL {
            guard let folder = self.staged[file.path] else { throw Failure.invalid }
            return folder
        }
    }

    struct Receipt: Codable, Equatable {
        let owner: Owner
        let file: DocumentArchiveMedia
        let inode: UInt64
        let modifiedSeconds: Int64
        let modifiedNanos: Int64

        init(owner: Owner, file: DocumentArchiveMedia, stat: stat) {
            self.owner = owner
            self.file = file
            self.inode = UInt64(stat.st_ino)
            self.modifiedSeconds = Int64(stat.st_mtimespec.tv_sec)
            self.modifiedNanos = Int64(stat.st_mtimespec.tv_nsec)
        }
    }

    struct Stored: Equatable {
        let receipt: Receipt
        let folder: URL
        let bytes: Int64

        func stream(allowed: () -> Bool, consume: (Data) throws -> Void) throws {
            let file = self.receipt.file
            guard allowed(), let directory = Directory(self.folder) else { throw Failure.unavailable }
            let fd = openat(directory.fd, "payload", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw Failure.unavailable }
            defer { _ = close(fd) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var remaining = file.bytes
            var digest = SHA256()
            func matches() -> Bool {
                var info = stat()
                return fstat(fd, &info) == 0 && info.st_nlink == 1 && (info.st_mode & S_IFMT) == S_IFREG &&
                    info.st_size == file.bytes && Receipt(owner: self.receipt.owner, file: file, stat: info) == self.receipt
            }
            guard matches() else { throw Failure.unavailable }
            while remaining > 0 {
                guard allowed(), let data = try handle.read(upToCount: Int(min(262144, remaining))), !data.isEmpty else {
                    throw Failure.unavailable
                }
                digest.update(data: data)
                try consume(data)
                remaining -= Int64(data.count)
            }
            guard allowed(), matches(), directory.matches(self.folder),
                  digest.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else { throw Failure.invalid }
        }
    }
}

extension DocumentArchiveMedia {
    /// Only the legacy log can nominate a local source. The picker may
    /// contain an identical path but never selects local filesystem entries.
    static func withLegacyFile(_ path: String, history: DocumentMessageHistory, allowed: () -> Bool,
                               body: (Int32, Int64, Double) throws -> Void) throws {
        guard allowed(), let root = history.legacyRoot, history.legacyMedia.contains(path),
              let suffix = DocumentMessageHistory.canonicalSuffix(path, owner: history.owner) else { throw Failure.invalid }
        var parts = ["Jerkgram", "accounts", String(history.owner)] + suffix.split(separator: "/").map(String.init)
        let leaf = parts.removeLast()
        var parent = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard parent >= 0 else { throw Failure.unavailable }
        defer { _ = close(parent) }
        for part in parts {
            guard allowed() else { throw Failure.unavailable }
            let child = openat(parent, part, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard child >= 0 else {
                if errno == ENOENT { return }
                throw Failure.unavailable
            }
            _ = close(parent)
            parent = child
        }
        let fd = openat(parent, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            // Build203 keeps the event even when its file has expired.
            if errno == ENOENT { return }
            throw Failure.unavailable
        }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 1, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= DocumentArchiveReader.byteLimit,
              history.mediaSizes[path].map({ $0 == info.st_size }) ?? true, allowed() else { throw Failure.invalid }
        try body(fd, Int64(info.st_size), Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        var current = stat()
        guard allowed(), fstatat(parent, leaf, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_ino == info.st_ino,
              current.st_dev == info.st_dev, current.st_size == info.st_size, current.st_nlink == 1,
              current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw Failure.unavailable }
    }

    struct Store {
        let directory: URL
        let owner: Owner

        private func entry(_ folder: URL) throws -> Stored {
            guard let lease = Directory(folder),
                  Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["receipt.json", "payload"] else {
                throw Failure.invalid
            }
            let fd = openat(lease.fd, "receipt.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw Failure.unavailable }
            defer { _ = close(fd) }
            var marker = stat()
            var payload = stat()
            guard fstat(fd, &marker) == 0, (marker.st_mode & S_IFMT) == S_IFREG, marker.st_nlink == 1,
                  marker.st_size > 0, marker.st_size <= 8192,
                  fstatat(lease.fd, "payload", &payload, AT_SYMLINK_NOFOLLOW) == 0,
                  (payload.st_mode & S_IFMT) == S_IFREG, payload.st_nlink == 1,
                  let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 8193),
                  data.count == marker.st_size else { throw Failure.invalid }
            let receipt = try JSONDecoder().decode(Receipt.self, from: data)
            let file = receipt.file
            guard receipt.owner == self.owner, file.owner == self.owner.peerId, file.bytes == payload.st_size,
                  receipt == Receipt(owner: self.owner, file: file, stat: payload),
                  try Self.encode(receipt) == data, lease.matches(folder) else { throw Failure.invalid }
            try file.validate()
            return Stored(receipt: receipt, folder: folder, bytes: file.bytes + Int64(data.count))
        }

        private static func encode(_ receipt: Receipt) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(receipt)
        }

        func review(allowed: () -> Bool) throws -> [Stored] {
            guard allowed(), !self.owner.isTesting, self.owner.peerId > 0 else { throw Failure.unavailable }
            guard let directory = Directory(self.directory) else {
                if errno == ENOENT { return [] }
                throw Failure.unavailable
            }
            var result: [Stored] = []
            var remaining = DocumentArchiveReader.byteLimit
            let names = try FileManager.default.contentsOfDirectory(atPath: self.directory.path)
            for name in names.sorted() where name.hasPrefix("media-") {
                guard allowed(), result.count < DocumentArchiveReader.fileLimit else { throw Failure.unavailable }
                let stored = try self.entry(self.directory.appendingPathComponent(name, isDirectory: true))
                guard stored.receipt.file.name == name, stored.receipt.file.bytes <= remaining else { throw Failure.invalid }
                remaining -= stored.receipt.file.bytes
                result.append(stored)
            }
            guard directory.matches(self.directory), allowed() else { throw Failure.unavailable }
            return result
        }

        /// Publish only complete, verified pairs. The enclosing import journal
        /// remains pending across interruption. A retry rechecks existing bytes.
        func install(_ addition: Pending, allowed: () -> Bool, beforePublish: () throws -> Void = {}) throws {
            guard allowed(), !self.owner.isTesting, self.owner.peerId > 0 else { throw Failure.unavailable }
            if addition.files.isEmpty { try beforePublish(); return }
            let current = try self.review(allowed: allowed)
            var remaining = DocumentArchiveReader.byteLimit
            var existing = [String: Stored]()
            for item in current {
                let file = item.receipt.file
                guard file.bytes <= remaining, existing.updateValue(item, forKey: file.path) == nil else { throw Failure.conflict }
                remaining -= file.bytes
            }
            var prepared: [Stored] = []
            var paths = Set<String>()
            var expected = existing.mapValues(\.receipt)
            for file in addition.files {
                guard allowed(), file.owner == self.owner.peerId, paths.insert(file.path).inserted else { throw Failure.invalid }
                try file.validate()
                if let item = existing[file.path] {
                    let prior = item.receipt.file
                    guard prior.path.utf8.elementsEqual(file.path.utf8), prior.bytes == file.bytes,
                          prior.sha256 == file.sha256 else { throw Failure.conflict }
                    try item.stream(allowed: allowed, consume: { _ in })
                    continue
                }
                guard file.bytes <= remaining, prepared.count + current.count < DocumentArchiveReader.fileLimit else {
                    throw Failure.invalid
                }
                remaining -= file.bytes
                let folder = try addition.folder(file)
                guard let lease = Directory(folder) else { throw Failure.unavailable }
                let fd = openat(lease.fd, "payload", O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw Failure.unavailable }
                defer { _ = close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_nlink == 1, info.st_size == file.bytes, fsync(fd) == 0 else { throw Failure.invalid }
                let receipt = Receipt(owner: self.owner, file: file, stat: info)
                let marker = folder.appendingPathComponent("receipt.json")
                do {
                    try Self.encode(receipt).write(to: marker, options: [.withoutOverwriting, .completeFileProtection])
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // A previous attempt may have prepared this pair but
                    // stopped before publishing it. Revalidate it below.
                }
                let markerFD = openat(lease.fd, "receipt.json", O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard markerFD >= 0 else { throw Failure.unavailable }
                defer { _ = close(markerFD) }
                guard fsync(markerFD) == 0 else { throw Failure.unavailable }
                let entry = try self.entry(folder)
                guard entry.receipt == receipt else { throw Failure.invalid }
                try entry.stream(allowed: allowed, consume: { _ in })
                prepared.append(entry)
                expected[file.path] = receipt
            }
            guard allowed() else { throw Failure.unavailable }
            try beforePublish()
            if !prepared.isEmpty {
                do {
                    try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: false,
                        attributes: [.protectionKey: FileProtectionType.complete])
                } catch let error as CocoaError where error.code == .fileWriteFileExists {}
                try DocumentImportJournal.protectScratch(self.directory)
                guard let destination = Directory(self.directory), let source = Directory(addition.root) else { throw Failure.unavailable }
                for entry in prepared {
                    let file = entry.receipt.file
                    guard allowed(), source.matches(addition.root), destination.matches(self.directory),
                          try self.entry(entry.folder) == entry, allowed(),
                          renameatx_np(source.fd, entry.folder.lastPathComponent, destination.fd, file.name, UInt32(RENAME_EXCL)) == 0 else {
                        throw Failure.unavailable
                    }
                }
            }
            let final = try self.review(allowed: allowed)
            guard final.count == expected.count, final.allSatisfy({ expected[$0.receipt.file.path] == $0.receipt }),
                  allowed() else { throw Failure.unavailable }
        }

        func remove(_ selection: [Stored], allowed: () -> Bool) throws {
            guard !selection.isEmpty else { return }
            guard try self.review(allowed: allowed) == selection,
                  let directory = Directory(self.directory) else { throw Failure.unavailable }
            for item in selection { try item.stream(allowed: allowed, consume: { _ in }) }
            // Retire each complete pair in one step. A process interruption
            // cannot leave an empty receipt blocking future imports.
            guard let trash = Pending.make(), let target = Directory(trash.root) else { throw Failure.unavailable }
            for item in selection {
                guard allowed(), directory.matches(self.directory), try self.entry(item.folder) == item,
                      target.matches(trash.root), allowed(),
                      renameatx_np(directory.fd, item.receipt.file.name, target.fd, UUID().uuidString, UInt32(RENAME_EXCL)) == 0 else {
                    throw Failure.unavailable
                }
            }
            withExtendedLifetime(trash) {}
            guard try self.review(allowed: allowed).isEmpty else { throw Failure.unavailable }
        }
    }
}


extension DocumentHistoryStore {
    var media: DocumentArchiveMedia.Store { .init(directory: self.directory, owner: self.owner) }
}
