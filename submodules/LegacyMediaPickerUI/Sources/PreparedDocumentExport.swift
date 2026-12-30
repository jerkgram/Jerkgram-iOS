import Foundation
import Darwin

/// A single, already admitted local file for UIDocumentPicker's copy-out mode.
/// The caller supplies a fresh, private scratch directory and its disposal action.
/// Files may still be reading after dismissal or a delegate callback.
public final class PreparedDocumentExport {
    let url: URL
    private struct StagedFile: Equatable {
        let volume: dev_t
        let number: ino_t
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanos: Int
        let changedSeconds: time_t
        let changedNanos: Int

        // Renaming a file can advance its inode change time. Re-pin that time
        // after our own rename, keeping all other identity checks intact.
        func matchesBeforeRename(_ other: StagedFile) -> Bool {
            return self.volume == other.volume && self.number == other.number && self.size == other.size
                && self.modifiedSeconds == other.modifiedSeconds && self.modifiedNanos == other.modifiedNanos
        }
    }

    private struct DirectoryIdentity: Equatable {
        let volume: dev_t
        let number: ino_t

        init?(_ url: URL) {
            let host = url.host ?? ""
            var info = stat()
            guard url.isFileURL, host.isEmpty || host.lowercased() == "localhost",
                  !url.path.utf8.contains(0), lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
            self.volume = info.st_dev
            self.number = info.st_ino
        }
    }

    private let directoryIdentity: DirectoryIdentity
    private let stagedFile: StagedFile
    private var handedOff = false

    /// Only an unclaimed, unchanged staging file may retry presentation.
    public var isReadyForExport: Bool {
        return !self.handedOff && DirectoryIdentity(self.url.deletingLastPathComponent()) == self.directoryIdentity
            && Self.inspect(self.url) == self.stagedFile
    }

    // One foreground presentation owns this lease. Dismissal and provider
    // callbacks do not release it early or make the staging path reusable.
    func claimForPicker() -> Bool {
        precondition(Thread.isMainThread)
        guard self.isReadyForExport else { return false }
        self.handedOff = true
        return true
    }

    private let releaseDirectory: () -> Void

    public init?(directory: URL, fileExtension: String, expectedSize: Int64, releaseDirectory: @escaping () -> Void, isCancelled: () -> Bool = { false }, write: (URL) -> Bool, suggestedName: (URL) -> String?) {
        var transferred = false
        defer {
            if !transferred {
                releaseDirectory()
            }
        }
        let manager = FileManager.default
        guard !isCancelled(), expectedSize > 0, let owner = DirectoryIdentity(directory) else {
            return nil
        }

        // Never unlink/overwrite a cache sibling or let the metadata pick a path.
        let ext = Self.validComponent(fileExtension) && fileExtension.utf8.count <= 240 ? fileExtension : "mp3"
        var staged = directory.appendingPathComponent("audio." + ext, isDirectory: false)
        guard !manager.fileExists(atPath: staged.path),
              write(staged), !isCancelled(), DirectoryIdentity(directory) == owner,
              let stagedFile = Self.inspect(staged), stagedFile.size == expectedSize else {
            return nil
        }
        let name = suggestedName(staged)
        guard !isCancelled(), DirectoryIdentity(directory) == owner, Self.inspect(staged) == stagedFile else { return nil }
        var renamed = false
        if let name, Self.validComponent(name) {
            let filename = name + "." + ext
            if filename.utf8.count <= 255 && filename != staged.lastPathComponent {
                let target = directory.appendingPathComponent(filename, isDirectory: false)
                if (try? manager.moveItem(at: staged, to: target)) != nil {
                    staged = target
                    renamed = true
                }
            }
        }
        guard !isCancelled(), DirectoryIdentity(directory) == owner,
              let finalFile = Self.inspect(staged),
              (renamed ? finalFile.matchesBeforeRename(stagedFile) : finalFile == stagedFile) else {
            return nil
        }
        self.directoryIdentity = owner
        self.stagedFile = finalFile
        self.url = staged
        self.releaseDirectory = releaseDirectory
        transferred = true
    }

    private static func inspect(_ url: URL) -> StagedFile? {
        return url.withUnsafeFileSystemRepresentation { path in
            var info = stat()
            guard let path, lstat(path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { return nil }
            return StagedFile(
                volume: info.st_dev, number: info.st_ino, size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec
            )
        }
    }

    private static func validComponent(_ value: String) -> Bool {
        // Filesystem delimiters are bytes. Character comparisons can miss
        // a slash followed by a combining mark in an untrusted title.
        return !value.isEmpty && value.utf8.first != 0x2e
            && !value.utf8.contains(where: { $0 == 0 || $0 == 0x2f || $0 == 0x5c })
            && value.rangeOfCharacter(from: .newlines) == nil
    }

    deinit {
        self.releaseDirectory()
    }
}
