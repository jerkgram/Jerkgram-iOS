import Foundation
import SwiftSignalKit

private final class TempBoxFileContext {
    let directory: String
    let fileName: String
    var subscribers = Set<Int>()
    
    var path: String {
        if self.fileName.isEmpty {
            return self.directory
        } else {
            return self.directory + "/" + self.fileName
        }
    }
    
    init(directory: String, fileName: String) {
        self.directory = directory
        self.fileName = fileName
    }
}

private struct TempBoxKey: Equatable, Hashable {
    let path: String?
    let fileName: String
    let uniqueId: Int?
}

public final class TempBoxFile {
    fileprivate let key: TempBoxKey
    fileprivate let id: Int
    fileprivate let releaseDirectory: (() -> Void)?
    public let path: String
    
    fileprivate init(key: TempBoxKey, id: Int, path: String, releaseDirectory: (() -> Void)? = nil) {
        self.key = key
        self.id = id
        self.path = path
        self.releaseDirectory = releaseDirectory
    }

    deinit {
        self.releaseDirectory?()
    }
}

public final class TempBoxDirectory {
    fileprivate let key: TempBoxKey
    fileprivate let id: Int
    fileprivate let lease: TempBoxDirectoryLease?
    public let path: String
    
    fileprivate init(key: TempBoxKey, id: Int, path: String, lease: TempBoxDirectoryLease? = nil) {
        self.key = key
        self.id = id
        self.path = path
        self.lease = lease
    }
}

// Private, single-writer staging for document transfers. A provider can outlive
// the presenter. Pin the directory itself through asynchronous cleanup, even
// when validation rejects a replacement at the original path.
final class TempBoxDirectoryLease {
    let path: String
    private let descriptor: Int32

    init?(basePath: String) {
        do {
            try FileManager.default.createDirectory(atPath: basePath, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let path = basePath + "/" + UUID().uuidString
        guard mkdir(path, 0o700) == 0 else { return nil }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        self.path = path
        self.descriptor = fd
    }

    deinit {
        _ = close(self.descriptor)
    }

    private func matches(_ path: String) -> Bool {
        var held = stat()
        var current = stat()
        return fstat(self.descriptor, &held) == 0 && lstat(path, &current) == 0
            && current.st_mode & S_IFMT == S_IFDIR
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }

    func remove() {
        guard self.matches(self.path) else { return }
        // Move within the same private launch root. Recheck after isolation so
        // replacing the published path cannot redirect recursive deletion.
        let isolated = (self.path as NSString).deletingLastPathComponent + "/" + UUID().uuidString
        let manager = FileManager.default
        do {
            try manager.moveItem(atPath: self.path, toPath: isolated)
            guard self.matches(isolated) else {
                try? manager.moveItem(atPath: isolated, toPath: self.path)
                return
            }
            try manager.removeItem(atPath: isolated)
        } catch {
            // Uncertain ownership or I/O failure: leave it to normal launch cleanup.
        }
    }
}

/// Makes an untrusted file name safe to place inside a temp-box directory: a leading
/// `..` becomes `__` (keeping the rest of the name, so the extension survives) and path
/// separators become `_`, so the name can never resolve to a parent directory.
func sanitizedTempBoxFileName(_ fileName: String) -> String {
    var cleanName = fileName
    if cleanName.hasPrefix("..") {
        cleanName = "__" + cleanName.dropFirst(2)
    }
    return cleanName.replacingOccurrences(of: "/", with: "_")
}

private final class TempBoxContexts {
    private var nextId: Int = 0
    private var contexts: [TempBoxKey: TempBoxFileContext] = [:]
    
    func file(basePath: String, path: String, fileName: String) -> TempBoxFile {
        let key = TempBoxKey(path: path, fileName: fileName, uniqueId: nil)
        let context: TempBoxFileContext
        if let current = self.contexts[key] {
            context = current
        } else {
            let id = self.nextId
            self.nextId += 1
            let dirName = "\(id)"
            let dirPath = basePath + "/" + dirName
            context = TempBoxFileContext(directory: dirPath, fileName: sanitizedTempBoxFileName(fileName))
            self.contexts[key] = context
            let _ = try? FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true, attributes: nil)
            let _ = try? FileManager.default.linkItem(atPath: path, toPath: context.path)
        }
        let id = self.nextId
        self.nextId += 1
        context.subscribers.insert(id)
        return TempBoxFile(key: key, id: id, path: context.path)
    }
    
    func tempFile(basePath: String, fileName: String) -> TempBoxFile {
        let id = self.nextId
        self.nextId += 1
        
        let key = TempBoxKey(path: nil, fileName: fileName, uniqueId: id)
        let context: TempBoxFileContext
        
        let dirName = "\(id)"
        let dirPath = basePath + "/" + dirName
        context = TempBoxFileContext(directory: dirPath, fileName: sanitizedTempBoxFileName(fileName))
        self.contexts[key] = context
        let _ = try? FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true, attributes: nil)
    
        context.subscribers.insert(id)
        return TempBoxFile(key: key, id: id, path: context.path)
    }
    
    func tempDirectory(basePath: String) -> TempBoxDirectory {
        return self.registerDirectory(path: basePath + "/" + String(self.nextId), lease: nil)
    }

    func registerDirectory(path: String, lease: TempBoxDirectoryLease?) -> TempBoxDirectory {
        let id = self.nextId
        self.nextId += 1
        let key = TempBoxKey(path: nil, fileName: "", uniqueId: id)
        let context = TempBoxFileContext(directory: path, fileName: "")
        self.contexts[key] = context
        if lease == nil {
            let _ = try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
        }
        context.subscribers.insert(id)
        return TempBoxDirectory(key: key, id: id, path: context.path, lease: lease)
    }
    
    func dispose(_ file: TempBoxFile) -> [String] {
        if let context = self.contexts[file.key] {
            context.subscribers.remove(file.id)
            if context.subscribers.isEmpty {
                self.contexts.removeValue(forKey: file.key)
                return [context.directory]
            }
        }
        return []
    }
    
    func dispose(_ directory: TempBoxDirectory) -> [String] {
        if let context = self.contexts[directory.key] {
            context.subscribers.remove(directory.id)
            if context.subscribers.isEmpty {
                self.contexts.removeValue(forKey: directory.key)
                return [context.directory]
            }
        }
        return []
    }
}

private var sharedValue: TempBox?

public final class TempBox {
    private let basePath: String
    private let processType: String
    private let launchSpecificId: Int64
    private let currentBasePath: String
    
    private let contexts = Atomic<TempBoxContexts>(value: TempBoxContexts())
    
    public static func initializeShared(basePath: String, processType: String, launchSpecificId: Int64) {
        sharedValue = TempBox(basePath: basePath, processType: processType, launchSpecificId: launchSpecificId)
    }
    
    public static var shared: TempBox {
        return sharedValue!
    }
    
    private init(basePath: String, processType: String, launchSpecificId: Int64) {
        self.basePath = basePath
        self.processType = processType
        self.launchSpecificId = launchSpecificId
        
        self.currentBasePath = basePath + "/temp/" + processType + "/temp-" + String(UInt64(bitPattern: launchSpecificId), radix: 16)
        self.cleanupPreviousLaunches(path: basePath + "/temp/" + processType, currentLaunchSpecificId: launchSpecificId)
    }
    
    private func cleanupPreviousLaunches(path: String, currentLaunchSpecificId: Int64) {
        DispatchQueue.global(qos: .background).async {
            let currentName = "temp-" + String(UInt64(bitPattern: currentLaunchSpecificId), radix: 16)
            if let files = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [], options: []) {
                for url in files {
                    if url.lastPathComponent.hasPrefix("temp-") && url.lastPathComponent != currentName {
                        let _ = try? FileManager.default.removeItem(atPath: url.path)
                    }
                }
            }
        }
    }
    
    public func file(path: String, fileName: String) -> TempBoxFile {
        return self.contexts.with { contexts in
            return contexts.file(basePath: self.currentBasePath, path: path, fileName: fileName)
        }
    }
    
    public func tempFile(fileName: String) -> TempBoxFile {
        return self.contexts.with { contexts in
            return contexts.tempFile(basePath: self.currentBasePath, fileName: fileName)
        }
    }
    
    public func tempDirectory() -> TempBoxDirectory {
        return self.contexts.with { contexts in
            return contexts.tempDirectory(basePath: self.currentBasePath)
        }
    }

    /// Exclusive document scratch with an identity check at disposal. The caller
    /// must still set the file protection class required for its payload.
    public func protectedTempDirectory() -> TempBoxDirectory? {
        guard let lease = TempBoxDirectoryLease(basePath: self.currentBasePath) else { return nil }
        return self.contexts.with { contexts in
            return contexts.registerDirectory(path: lease.path, lease: lease)
        }
    }

    /// A single file in an exclusive directory. MediaBox normally disposes
    /// it after moving the bytes, but a replaced fetch may drop the queued
    /// result. In that case the last reference releases the same lease.
    /// Callers must set the file protection class before writing any data.
    public func protectedTempFile(fileName: String) -> TempBoxFile? {
        guard !fileName.isEmpty, fileName != ".", !fileName.utf8.contains(0),
              sanitizedTempBoxFileName(fileName) == fileName,
              let directory = self.protectedTempDirectory() else { return nil }
        return TempBoxFile(key: directory.key, id: directory.id, path: directory.path + "/" + fileName,
            releaseDirectory: { [self] in dispose(directory) })
    }
    
    public func dispose(_ file: TempBoxFile) {
        if let release = file.releaseDirectory {
            release()
            return
        }
        let removePaths = self.contexts.with { contexts in
            return contexts.dispose(file)
        }
        if !removePaths.isEmpty {
            DispatchQueue.global(qos: .background).async {
                for path in removePaths {
                    let _ = try? FileManager.default.removeItem(atPath: path)
                }
            }
        }
    }
    
    public func dispose(_ directory: TempBoxDirectory) {
        let removePaths = self.contexts.with { contexts in
            return contexts.dispose(directory)
        }
        if !removePaths.isEmpty {
            let lease = directory.lease
            DispatchQueue.global(qos: .background).async {
                if let lease {
                    lease.remove()
                    return
                }
                for path in removePaths {
                    let _ = try? FileManager.default.removeItem(atPath: path)
                }
            }
        }
    }
}
