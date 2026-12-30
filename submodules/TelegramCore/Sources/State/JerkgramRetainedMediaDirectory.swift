import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One directory per MediaBox for both receipt-backed and explicit copies.
/// A restored MediaBox may already contain an empty or partially populated
/// destination. Publish the completion marker only after resolving both roots.
enum JerkgramRetainedMediaDirectory {
    private static let name = "jerkgram-deleted-media"
    private static let marker = ".layout-v232"
    private static let migration = NSLock()
    private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func root(in mediaBox: URL) -> URL {
        mediaBox.appendingPathComponent(name, isDirectory: true)
    }

    // The pre-232 directory is identified by its exact on-disk name. A similar
    // suffix alone must never admit a different account directory or resource.
    private static func isLegacy(_ candidate: String) -> Bool {
        candidate.utf8.count == 23 && candidate.hasSuffix("-deleted-media") &&
            JerkgramConversationDigest.hex(Data(candidate.utf8)) == "daa0cc443360cdde6df4fb413aa2e3a3c2faf12b89b372ef8b62ede1a899b2af"
    }

    static func referenceRoot(_ path: String, basePath: String, folder: String, payload: String,
                              allowed: () -> Bool) -> URL? {
        guard allowed(), basePath.hasPrefix("/"), !basePath.utf8.contains(0),
              folder.hasPrefix("jg2_"), !folder.contains("/") else { return nil }
        let base = URL(fileURLWithPath: basePath, isDirectory: true)
        guard isDirectory(base) else { return nil }
        let current = root(in: base.resolvingSymlinksInPath())
        func matches(_ directory: URL) -> Bool {
            directory.appendingPathComponent(folder).appendingPathComponent(payload).path == path
        }
        if matches(current) { return current }
        let candidate = URL(fileURLWithPath: path, isDirectory: false)
            .deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        let legacy = current.deletingLastPathComponent().appendingPathComponent(candidate, isDirectory: true)
        guard isLegacy(candidate), matches(legacy) else { return nil }
        if !isDirectory(current) { _ = prepare(basePath: basePath, allowed: allowed) }
        guard allowed() else { return nil }
        // A restored volume may contain both directories. Never substitute
        // the other file when an old reference still names an occupied slot.
        var metadata = stat()
        if lstat(legacy.path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFDIR else { return nil }
            if lstat(legacy.appendingPathComponent(folder, isDirectory: true).path, &metadata) == 0 {
                return metadata.st_mode & S_IFMT == S_IFDIR ? legacy : nil
            }
        }
        return errno == ENOENT ? current : nil
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFDIR
    }

    static func isReady(_ root: URL) -> Bool {
        isDirectory(root) && isDirectory(root.appendingPathComponent(marker, isDirectory: true))
    }

    private static func move(_ source: Int32, _ item: String, to destination: Int32, as target: String) -> Bool {
        var metadata = stat(), moved = stat()
        guard fstatat(source, item, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
              metadata.st_mode & S_IFMT == S_IFDIR else { return false }
        #if canImport(Darwin)
        guard renameatx_np(source, item, destination, target, UInt32(RENAME_EXCL)) == 0 else { return false }
        #else
        guard fstatat(destination, target, &moved, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
              renameat(source, item, destination, target) == 0 else { return false }
        #endif
        return fstatat(destination, target, &moved, AT_SYMLINK_NOFOLLOW) == 0 &&
            moved.st_mode & S_IFMT == S_IFDIR && moved.st_dev == metadata.st_dev && moved.st_ino == metadata.st_ino
    }

    // Only whole, unambiguous records cross directories. A collision, a
    // malformed slot or an unrecognised file remains in place. The final
    // rmdir also catches concurrent additions and interrupted enumerations.
    private static func merge(parent: Int32, legacy: URL, allowed: () -> Bool,
                              canMove: (URL, String) -> Bool) -> Bool {
        let previous = legacy.lastPathComponent
        let source = openat(parent, previous, flags)
        guard source >= 0 else { return false }
        guard let entries = fdopendir(source) else { close(source); return false }
        defer { closedir(entries) }
        let target = openat(parent, name, flags)
        guard target >= 0 else { return false }
        defer { close(target) }
        var info = stat()
        func unchanged(_ fd: Int32, _ component: String) -> Bool {
            var live = stat(), initial = stat()
            return fstat(fd, &initial) == 0 && fstatat(parent, component, &live, AT_SYMLINK_NOFOLLOW) == 0 &&
                live.st_dev == initial.st_dev && live.st_ino == initial.st_ino
        }
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                guard errno == 0, allowed(), unchanged(source, previous), unchanged(target, name) else { return false }
                return unlinkat(parent, previous, AT_REMOVEDIR) == 0
            }
            guard allowed() else { return false }
            let item = withUnsafePointer(to: &entry.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let item, item != ".", item != "..",
                  fstatat(source, item, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  fstatat(target, item, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
                  canMove(legacy, item) else { continue }
            guard allowed(), unchanged(source, previous), unchanged(target, name),
                  move(source, item, to: target, as: item) else { return false }
        }
    }

    /// Only call on a file worker. A successful rename preserves the inode and
    /// timestamp used in every receipt, as well as links in the revoke journal.
    /// An interrupted attempt can safely resume on either side of the rename.
    static func prepare(basePath: String, audit: Bool = false, canMove: ((URL, String) -> Bool)? = nil,
                        allowed: () -> Bool) -> Bool {
        guard allowed(), basePath.hasPrefix("/"), !basePath.utf8.contains(0) else { return false }
        let base = URL(fileURLWithPath: basePath, isDirectory: true)
        let destination = root(in: base)
        var original = stat()
        guard lstat(base.path, &original) == 0, original.st_mode & S_IFMT == S_IFDIR else { return false }
        if !audit && isReady(destination) { return true }

        migration.lock()
        defer { migration.unlock() }
        guard allowed() else { return false }
        let fd = open(base.path, flags)
        guard fd >= 0 else { return false }
        guard let directory = fdopendir(fd) else {
            close(fd)
            return false
        }
        defer { closedir(directory) }
        func ownsDirectory() -> Bool {
            var live = stat()
            return allowed() && lstat(base.path, &live) == 0 &&
                live.st_dev == original.st_dev && live.st_ino == original.st_ino
        }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_dev == original.st_dev, metadata.st_ino == original.st_ino else { return false }
        let current = fstatat(fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0
        guard current ? metadata.st_mode & S_IFMT == S_IFDIR : errno == ENOENT else { return false }
        if current && !audit && isReady(destination) { return true }
        func markReady() -> Bool {
            guard ownsDirectory() else { return false }
            let target = openat(fd, name, flags)
            guard target >= 0 else { return false }
            defer { close(target) }
            return (mkdirat(target, marker, 0o700) == 0 || errno == EEXIST) && isReady(destination)
        }

        // MediaBox stores cached resources at this level. Filter by byte
        // length before decoding a name and never descend into subdirectories.
        var count = 0
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0, ownsDirectory() else { return false }
                return (current || mkdirat(fd, name, 0o700) == 0) && markReady()
            }
            count += 1
            if count % 1024 == 0 && !allowed() { return false }
            let candidate: String? = withUnsafePointer(to: &entry.pointee.d_name) {
                let bytes = UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)
                return strlen(bytes) == 23 ? String(validatingUTF8: bytes) : nil
            }
            guard let candidate, isLegacy(candidate) else { continue }
            guard ownsDirectory() else { return false }
            if !current { return move(fd, candidate, to: fd, as: name) && markReady() }
            let target = openat(fd, name, flags)
            guard target >= 0 else { return false }
            defer { close(target) }
            guard unlinkat(target, marker, AT_REMOVEDIR) == 0 || errno == ENOENT, let canMove else { return false }
            let legacy = base.resolvingSymlinksInPath().appendingPathComponent(candidate, isDirectory: true)
            return merge(parent: fd, legacy: legacy, allowed: ownsDirectory, canMove: canMove) && markReady()
        }
    }
}
