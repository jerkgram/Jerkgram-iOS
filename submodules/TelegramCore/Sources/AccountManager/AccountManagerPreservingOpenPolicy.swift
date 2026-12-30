import Foundation

/// Only a positive missing-file result may enter native legacy metadata
/// initialization. A protected, unreadable or malformed existing snapshot
/// must never be treated as an empty installation.
enum AccountManagerPreservingOpenPolicy {
    enum AtomicRead<State> {
        case available(State)
        case missing
    }

    static func isMissingFile(_ error: NSError) -> Bool {
        let missing: (NSError) -> Bool = { value in
            (value.domain == NSPOSIXErrorDomain && value.code == 2)
                || (value.domain == NSCocoaErrorDomain
                    && (value.code == CocoaError.fileNoSuchFile.rawValue
                        || value.code == CocoaError.fileReadNoSuchFile.rawValue))
        }
        guard missing(error) else { return false }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return missing(underlying) && underlying.userInfo[NSUnderlyingErrorKey] == nil
        }
        return true
    }

    static func readAtomicState<State: Decodable>(_ type: State.Type, url: URL) throws -> AtomicRead<State> {
        // A genuinely absent path is different from a dangling alias or
        // a file that disappeared during a read. Only the former admits
        // legacy reconstruction.
        guard try self.itemExists(url, expectedType: .typeRegular) else { return .missing }
        let bytes = try Data(contentsOf: url)
        return .available(try JSONDecoder().decode(type, from: bytes))
    }

    private static func itemExists(_ url: URL, expectedType: FileAttributeType) throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == expectedType else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return true
        } catch {
            guard self.isMissingFile(error as NSError) else { throw error }
            return false
        }
    }

    /// Don't let SQLite create a replacement primary file if abandoned
    /// sidecars are the only surviving part of the original database.
    static func validateDatabaseOwners(metadataDirectory: URL, requireExisting: Bool) throws {
        for directory in ["guard_db", "db"] {
            let ownerDirectory = metadataDirectory.appendingPathComponent(directory, isDirectory: true)
            guard try self.itemExists(ownerDirectory, expectedType: .typeDirectory) else {
                if requireExisting { throw CocoaError(.fileReadNoSuchFile) }
                continue
            }
            let path = ownerDirectory.appendingPathComponent("db_sqlite")
            let primary = try self.itemExists(path, expectedType: .typeRegular)
            let wal = try self.itemExists(URL(fileURLWithPath: path.path + "-wal"), expectedType: .typeRegular)
            let shm = try self.itemExists(URL(fileURLWithPath: path.path + "-shm"), expectedType: .typeRegular)
            let journal = try self.itemExists(URL(fileURLWithPath: path.path + "-journal"), expectedType: .typeRegular)
            guard primary || (!requireExisting && !wal && !shm && !journal) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    /// Existing preferences, database files or token files make a missing
    /// atomic snapshot a legacy/recovery case, not a fresh installation.
    static func hasExistingManagerData(metadataDirectory: URL) throws -> Bool {
        guard try self.itemExists(metadataDirectory, expectedType: .typeDirectory) else { return false }
        return !(try FileManager.default.contentsOfDirectory(atPath: metadataDirectory.path)).isEmpty
    }

    /// During legacy reconstruction, do not expose an empty/incomplete
    /// record list to the ordinary unused-account-directory cleanup.
    /// Recognize exact native account directory names only. Directory
    /// enumeration failure is not an empty collection.
    static func knownAccountDirectories(metadataDirectory: URL, knownRecordIds: Set<Int64>) throws -> Bool {
        let root = metadataDirectory.deletingLastPathComponent()
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        let known = Set(knownRecordIds.map { "account-\(UInt64(bitPattern: $0))" })
        for entry in entries where entry.lastPathComponent.hasPrefix("account-") {
            let suffix = entry.lastPathComponent.dropFirst("account-".count)
            guard let raw = UInt64(suffix), String(raw) == suffix else { continue }
            if !known.contains(entry.lastPathComponent) { return false }
        }
        return true
    }
}
