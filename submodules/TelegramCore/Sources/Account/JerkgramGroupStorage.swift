import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// One storage decision per main-app launch. Extensions may only use a
/// completed binding, and cannot create, move or choose a replacement store.
public struct JerkgramGroupStorage {
    public let container: URL
    public let usesPrivateKeychain: Bool
    public let keychainScope: String?
    public let allowsFreshSetup: Bool
    private let binding: Binding?
    private let rootID: DirectoryID
    private let privateSharingAllowed: Bool

    public typealias PrivateProfile = (scoped: Bool, shareable: Bool)

    public var isShared: Bool { self.binding != nil }

    private struct DirectoryID: Codable, Equatable {
        let device: Int64
        let inode: UInt64
    }

    // Neither receipt stores an absolute sandbox path, account data or keys.
    // The local one survives loss of a group grant. The group one is written
    // only after the account manager has successfully opened for this host.
    private struct Binding: Codable, Equatable {
        let application: String
        let group: String
        let installation: UUID
        let original: DirectoryID
        // nil for a native group installation. Otherwise keep using the
        // host's existing service, including across a signing role change.
        let privateScoped: Bool?
    }

    // Only these fixed codes reach the launch alert. Neither sandbox paths
    // nor identifiers, Keychain values or underlying errors leave the resolver.
    public enum Failure: String, Error {
        case unavailable = "IO"
        case conflict = "OWNER"
        case directories = "DIR"
        case receipt = "RECORD"
        case missingStore = "MISSING"
        case needsGroup = "GROUP"
        case protectedData = "LOCKED"
        case privateProfile = "PROFILE"
        case localRoot = "LOCAL"
        case sharedRoot = "SHARED"
    }
    private static let localRecord = "JerkgramGroupOwner.v1"
    private static let readyRecord = ".jerkgram-share-ready.v1"

    private static func directory(_ url: URL) throws -> DirectoryID? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw Failure.conflict }
        return DirectoryID(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
    }

    private static func read(_ url: URL) throws -> Binding? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size > 0, info.st_size <= 2048 else { throw Failure.conflict }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: 2049), data.count == info.st_size else { throw Failure.conflict }
        return try JSONDecoder().decode(Binding.self, from: data)
    }

    private static func persist(_ binding: Binding, at url: URL) throws {
        if let prior = try read(url) {
            guard prior == binding else { throw Failure.conflict }
            return
        }
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(".jg-owner-" + UUID().uuidString)
        let encoded = try JSONEncoder().encode(binding)
        guard encoded.count <= 2048 else { throw Failure.conflict }
        try encoded.write(to: temp, options: .withoutOverwriting)
        defer { _ = unlink(temp.path) }
        let handle = try FileHandle(forWritingTo: temp)
        try handle.synchronize()
        try handle.close()
        // Publish without overwriting a concurrently installed owner. Do
        // not restore a binding on a device missing its backup-excluded data.
        #if canImport(Darwin)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        var file = temp
        try file.setResourceValues(attributes)
        guard renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0 || errno == EEXIST else {
            throw Failure.unavailable
        }
        #else
        guard link(temp.path, url.path) == 0 || errno == EEXIST else { throw Failure.unavailable }
        #endif
        guard try read(url) == binding else { throw Failure.conflict }
    }

    private static func root(_ container: URL) -> URL {
        return URL(fileURLWithPath: rootPathForBasePath(container.path), isDirectory: true)
    }

    private static func ready(_ container: URL) -> URL {
        return root(container).appendingPathComponent(readyRecord)
    }

    private static func suspended(_ container: URL) -> URL {
        return root(container).appendingPathComponent(".jerkgram-share-closed.v1")
    }

    // Keep proof of a withdrawn grant. Deleting its only record would
    // make an old installation look like an unclaimed native store.
    private static func moveGrant(_ binding: Binding, from source: URL, to destination: URL) throws {
        guard try read(source) == binding, try read(destination) == nil else { throw Failure.conflict }
        #if canImport(Darwin)
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.unavailable }
        #else
        guard rename(source.path, destination.path) == 0 else { throw Failure.unavailable }
        #endif
    }

    private static func move(_ source: URL, to destination: URL) throws {
        #if canImport(Darwin)
        // Never fall back to a recursive copy and delete. The entire closed
        // store, including SQLite sidecars, must change ownership as a unit.
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.unavailable
        }
        #else
        // Non-Apple hosts provide the filesystem operation in the test fixture.
        throw Failure.unavailable
        #endif
    }

    public static func atLaunch(application: String, group: String, system: URL?, protectedDataAvailable: Bool,
                                freshInstallation: Bool, privateCredential: (_ checkSharing: Bool) throws -> PrivateProfile?,
                                existingStore: (String) -> Bool) throws -> Self {
        let files = FileManager.default
        guard let documents = files.urls(for: .documentDirectory, in: .userDomainMask).first,
              let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Failure.directories
        }
        return try self.resolve(application: application, group: group, system: system, documents: documents, support: support,
            protectedDataAvailable: protectedDataAvailable, freshInstallation: freshInstallation, privateCredential: privateCredential,
            existingStore: existingStore, prepare: { path, create in
                _ = try preparedAppGroupRoot(path, createIfMissing: create).get()
            }, move: self.move)
    }

    static func resolve(application: String, group: String, system: URL?, documents: URL, support: URL,
                        protectedDataAvailable: Bool, freshInstallation: Bool,
                        privateCredential: (_ checkSharing: Bool) throws -> PrivateProfile?,
                        existingStore: (String) -> Bool, prepare: (String, Bool) throws -> Void,
                        move: (URL, URL) throws -> Void) throws -> Self {
        guard !application.isEmpty, group.hasPrefix("group."), group.count > 6 else { throw Failure.directories }
        // A native installation may never have created Documents. ENOENT is
        // allowed here, while a symlink or an unreadable parent is not.
        _ = try directory(documents)
        let record = support.appendingPathComponent(localRecord)
        let local: Binding?
        do {
            local = try directory(support) != nil ? try read(record) : nil
        } catch {
            throw Failure.receipt
        }
        func saveIntent(_ intent: Binding) throws {
            if try directory(support) == nil {
                try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
                guard try directory(support) != nil else { throw Failure.directories }
            }
            try persist(intent, at: record)
        }
        let legacy = documents.appendingPathComponent("AppGroup", isDirectory: true)
        let legacyID = try directory(legacy)
        let old = try directory(root(legacy))
        let nativeScoped = group != "group.\(application)"
        func inspect(_ checkSharing: Bool) throws -> PrivateProfile? {
            guard old != nil || local?.privateScoped != nil else { return nil }
            do {
                return try privateCredential(checkSharing)
            } catch {
                throw Failure.privateProfile
            }
        }
        enum PrivateRoute {
            case alias
            case host
            case inspected(PrivateProfile?)
        }
        func usePrivate(_ route: PrivateRoute = .host) throws -> Self {
            if let local {
                guard let old else { throw Failure.needsGroup }
                guard old == local.original, local.application == application else { throw Failure.conflict }
            } else if old == nil {
                guard protectedDataAvailable else { throw Failure.protectedData }
                guard freshInstallation else { throw Failure.missingStore }
            }
            // In the 243 package the container URL already names the app's
            // Documents/AppGroup. Keep the exact 243 passcode configuration
            // on this route. No transfer or access for extensions is possible.
            // A receipt always takes precedence over package compatibility.
            let originalConfiguration: Bool
            let profile: PrivateProfile?
            guard try read(ready(legacy)) == nil, try read(suspended(legacy)) == nil else { throw Failure.conflict }
            switch route {
            case .alias where local == nil:
                originalConfiguration = true
                profile = nil
            case let .inspected(verified):
                originalConfiguration = false
                profile = verified
            case .host, .alias:
                originalConfiguration = false
                profile = try inspect(false)
            }
            if let expected = local?.privateScoped, profile?.scoped != expected {
                throw Failure.privateProfile
            }
            do { try prepare(legacy.path, old == nil) } catch { throw Failure.localRoot }
            guard let id = try directory(root(legacy)), old == nil || old == id else { throw Failure.conflict }
            let scoped = profile?.scoped ?? nativeScoped
            return Self(container: legacy, usesPrivateKeychain: !originalConfiguration, keychainScope: scoped ? application : nil,
                        allowsFreshSetup: old == nil, binding: nil, rootID: id, privateSharingAllowed: false)
        }

        // A re-signed app without a group must not initialize a blank private
        // store if a previous launch already moved its data to another group.
        guard let system else { return try usePrivate() }
        if system.standardizedFileURL.path == legacy.standardizedFileURL.path {
            return try usePrivate(.alias)
        }
        let destination = root(system)
        let systemID, current: DirectoryID?
        let receipt, closed: Binding?
        do {
            systemID = try directory(system)
            if let legacyID, legacyID == systemID { return try usePrivate(.alias) }
            current = try directory(destination)
            receipt = try read(ready(system))
            closed = try read(suspended(system))
        } catch Failure.unavailable {
            // A URL is not proof of access. An inaccessible optional group
            // must not strand an intact, private installation. Never do this
            // for a changed owner, malformed receipt or missing source.
            guard old != nil else { throw Failure.needsGroup }
            return try usePrivate()
        }
        guard receipt == nil || closed == nil else { throw Failure.conflict }
        if let receipt, receipt.application == application, receipt.group == group,
           old != nil || receipt != local {
            // After a reinstall an old group can coexist with a *new*
            // private store. Retire the obsolete grant before using either.
            try withdraw(receipt, in: system)
            if old == nil { throw Failure.conflict }
        }
        if let local {
            guard local.application == application else { throw Failure.conflict }
            // An exclusive move may have failed under a different signing
            // role. Only the exact original, still private, may stay open.
            // Do not redirect that pending transfer to another group.
            guard local.group == group else { return try usePrivate() }
        }
        if old != nil && (current != nil || systemID == nil || !protectedDataAvailable || !existingStore(root(legacy).path)) {
            return try usePrivate()
        }
        let profile: PrivateProfile?
        do {
            profile = try inspect(true)
        } catch {
            if let local, receipt == local { try withdraw(local, in: system) }
            throw error
        }
        func shared(_ binding: Binding, _ id: DirectoryID, fresh: Bool = false) throws -> Self {
            let usePrivate = binding.privateScoped != nil
            let scoped = binding.privateScoped ?? nativeScoped
            if usePrivate {
                // A previous launch's check is no authority for this launch.
                // Nothing may be published until the manager has also opened.
                try withdraw(binding, in: system)
                guard profile?.scoped == scoped else { throw Failure.privateProfile }
            }
            return Self(container: system, usesPrivateKeychain: usePrivate, keychainScope: scoped ? application : nil,
                        allowsFreshSetup: fresh, binding: binding, rootID: id, privateSharingAllowed: profile?.shareable == true)
        }
        if let old {
            // Both directories populated, a private lock, or no verifiable
            // source: leave the working installation in its original domain.
            guard profile?.shareable != false else { return try usePrivate(.inspected(profile)) }
            do { try prepare(legacy.path, false) } catch { throw Failure.localRoot }
            guard try read(ready(legacy)) == nil, try read(suspended(legacy)) == nil else { throw Failure.conflict }
            if let local {
                guard local.original == old else { throw Failure.conflict }
                if local.privateScoped != profile?.scoped {
                    // A private start after a refused move can create the
                    // default no-code record. Refresh only that uncommitted
                    // intent. A crash here leaves the original store intact.
                    guard local.privateScoped == nil, profile?.shareable == true,
                          try read(record) == local, try directory(root(legacy)) == old,
                          try directory(destination) == nil else { throw Failure.conflict }
                    guard unlink(record.path) == 0 else { return try usePrivate(.inspected(profile)) }
                }
            }
            let intent = Binding(application: application, group: group, installation: local?.installation ?? UUID(),
                                 original: old, privateScoped: profile?.scoped)
            // A failure to persist the intent must never strand a working
            // private install or result in an unrecorded transfer.
            do {
                try saveIntent(intent)
            } catch {
                guard try read(record) == nil else { throw error }
                return try usePrivate(.inspected(profile))
            }
            guard try directory(legacy) == legacyID, try directory(root(legacy)) == old,
                  try directory(system) == systemID, try directory(destination) == nil else { throw Failure.conflict }
            do {
                try move(root(legacy), destination)
            } catch {
                guard try directory(root(legacy)) == old, try directory(destination) == nil else { throw Failure.conflict }
                return try usePrivate(.inspected(profile))
            }
            guard try directory(destination) == old, try directory(root(legacy)) == nil else { throw Failure.conflict }
            return try shared(intent, old)
        }

        if let local {
            guard let current else { throw Failure.needsGroup }
            guard current.inode == local.original.inode else { throw Failure.conflict }
            if let ready = receipt ?? closed {
                guard ready == local else { throw Failure.conflict }
            } else {
                // Interrupted after the atomic move or first initialization.
                guard current == local.original else { throw Failure.conflict }
            }
            return try shared(local, current)
        }
        guard protectedDataAvailable else { throw Failure.protectedData }
        // Never claim a different installation's group. An unmarked existing
        // store may only be recovered under this application's dedicated ID.
        guard receipt == nil && closed == nil else { throw Failure.conflict }
        if current != nil, nativeScoped {
            // An interruption before the initial local receipt can leave
            // only the empty backup-excluded directory in a role group.
            guard try isKnownEmpty(destination) else { throw Failure.conflict }
        }
        guard current != nil || freshInstallation else { throw Failure.missingStore }
        do { try prepare(system.path, current == nil) } catch { throw Failure.sharedRoot }
        guard let id = try directory(destination), current == nil || current == id else { throw Failure.conflict }
        let intent = Binding(application: application, group: group, installation: UUID(), original: id, privateScoped: nil)
        try saveIntent(intent)
        return try shared(intent, id, fresh: current == nil)
    }

    private static func isKnownEmpty(_ path: URL) throws -> Bool {
        guard let directory = opendir(path.path) else { throw Failure.unavailable }
        defer { closedir(directory) }
        for _ in 0..<3 {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 }
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if name != "." && name != ".." { return false }
        }
        return false
    }

    private static func withdraw(_ binding: Binding, in container: URL) throws {
        let url = ready(container)
        guard let value = try read(url) else { return }
        guard value == binding, try directory(root(container))?.inode == binding.original.inode else { throw Failure.conflict }
        try moveGrant(binding, from: url, to: suspended(container))
    }

    public func revokeSharing() throws {
        guard let binding else { return }
        try Self.withdraw(binding, in: self.container)
    }

    public func publishForSharing(authorizePrivate: (() throws -> Void) throws -> Void) throws {
        guard let binding = self.binding else { return }
        func publish() throws {
            guard try Self.directory(Self.root(self.container)) == self.rootID else { throw Failure.conflict }
            let ready = Self.ready(self.container)
            let closed = Self.suspended(self.container)
            if try Self.read(closed) != nil {
                try Self.moveGrant(binding, from: closed, to: ready)
            } else {
                try Self.persist(binding, at: ready)
            }
        }
        if self.usesPrivateKeychain {
            guard self.privateSharingAllowed else { return try self.revokeSharing() }
            try authorizePrivate(publish)
        } else {
            try publish()
        }
    }

    public static func shareAccess(application: String, group: String, system: URL) -> (() -> Bool)? {
        do {
            guard let base = try directory(system), let id = try directory(root(system)), try read(suspended(system)) == nil,
                  let entry = try read(ready(system)), entry.original.inode == id.inode,
                  entry.application == application, entry.group == group else { return nil }
            return {
                do {
                    return try directory(system) == base && directory(root(system)) == id &&
                        read(suspended(system)) == nil && read(ready(system)) == entry
                } catch {
                    return false
                }
            }
        } catch {
            return nil
        }
    }
}
