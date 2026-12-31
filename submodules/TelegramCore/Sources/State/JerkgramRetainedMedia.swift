import Foundation

/// Capture only completed original bytes. A separate receipt binds one native
/// file to an account record, message observation and MediaBox resource.
/// Unknown directories, including unproven legacy copies, remain untouched.
struct JerkgramRetainedMediaId: Codable, Equatable {
    let owner: Int64
    let record: Int64
    let chat: Int64
    let namespace: Int32
    let message: Int32
    let stable: UInt32
    let observation: Int64
    let resource: String

    // Older single-asset receipts have no ordinal. Preserve that name
    // for the original while covers and alternatives get disjoint paths.
    var ordinal: Int? = nil

    var directory: String {
        let base = "jg2_\(owner)_\(record)_\(chat)_\(namespace)_\(message)_\(stable)_\(observation)"
        return ordinal.map { base + "_\($0)" } ?? base
    }
}

struct JerkgramRetainedMedia: Codable, Equatable {
    let version: Int
    let id: JerkgramRetainedMediaId
    let bytes: Int64
    let fileNumber: UInt64
    let modified: Double
    // Equal timestamps are common in batch deletes. Build the tie-break key
    // once, not for each comparison in the sort. Recompute it on admission.
    let name: String

    init(version: Int, id: JerkgramRetainedMediaId, bytes: Int64, fileNumber: UInt64, modified: Double) {
        self.version = version
        self.id = id
        self.bytes = bytes
        self.fileNumber = fileNumber
        self.modified = modified
        self.name = id.directory
    }

    static let payload = "attachment.jgmedia"
    static let receipt = "receipt.json"

    private static func regularFile(_ url: URL) -> (Int64, UInt64, Double)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0,
              let node = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
              let stamp = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970, stamp.isFinite else { return nil }
        return (size, node, stamp)
    }

    private static func directory(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attrs[.type] as? FileAttributeType == .typeDirectory &&
            url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path
    }

    private static func readReceipt(_ marker: URL, owner: Int64, record: Int64) -> Self? {
        guard let (length, _, _) = regularFile(marker), length <= 64 * 1024,
              let data = try? Data(contentsOf: marker),
              let proof = jerkgramEditableObservation(Self.self, from: data), proof.version == 1,
              proof.id.owner == owner, proof.id.record == record, proof.name == proof.id.directory,
              proof.id.observation > 0, !proof.id.resource.isEmpty, proof.bytes > 0 else { return nil }
        return proof
    }

    static func read(root: URL, name: String, owner: Int64, record: Int64) -> Self? {
        guard name.hasPrefix("jg2_"), !name.contains("/"), Self.directory(root) else { return nil }
        let folder = root.appendingPathComponent(name, isDirectory: true)
        guard Self.directory(folder),
              let proof = readReceipt(folder.appendingPathComponent(receipt), owner: owner, record: record), proof.name == name,
              let file = regularFile(folder.appendingPathComponent(payload)),
              file == (proof.bytes, proof.fileNumber, proof.modified) else { return nil }
        return proof
    }

    /// Passive capture does not guarantee a completed download, and
    /// expiry removes the entire directory. An occupied but unreadable
    /// slot cannot be silently reclassified as either of those cases.
    static func forArchive(root: URL, id: JerkgramRetainedMediaId) throws -> Self? {
        if let receipt = self.read(root: root, name: id.directory, owner: id.owner, record: id.record) {
            guard receipt.id == id else { throw CocoaError(.fileReadCorruptFile) }
            return receipt
        }
        let manager = FileManager.default
        do {
            _ = try manager.attributesOfItem(atPath: root.path)
            guard self.directory(root) else { throw CocoaError(.fileReadCorruptFile) }
            _ = try manager.attributesOfItem(atPath: root.appendingPathComponent(id.directory).path)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    /// The caller passes a MediaBox root in its canonical form. Stage and
    /// publish on the same volume. Never replace an existing observation.
    static func capture(root: URL, id: JerkgramRetainedMediaId, source: URL, allowed: () -> Bool) -> Self? {
        let fm = FileManager.default
        let destination = root.appendingPathComponent(id.directory, isDirectory: true)
        let staging = root.appendingPathComponent(".stage-\(UUID().uuidString)", isDirectory: true)
        let copy = staging.appendingPathComponent(payload)
        let marker = staging.appendingPathComponent(receipt)
        guard allowed(), id.observation > 0, !id.resource.isEmpty,
              let original = regularFile(source), source.resolvingSymlinksInPath().standardizedFileURL.path == source.standardizedFileURL.path,
              Self.directory(root.deletingLastPathComponent()) else { return nil }
        do {
            if !fm.fileExists(atPath: root.path) {
                try fm.createDirectory(at: root, withIntermediateDirectories: false)
            }
            guard Self.directory(root), !fm.fileExists(atPath: destination.path) else { return nil }
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            defer {
                // Only files created in this request's private staging directory.
                if Self.directory(staging) {
                    _ = unlink(copy.path)
                    _ = unlink(marker.path)
                    _ = rmdir(staging.path)
                }
            }
            #if os(iOS)
            try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: staging.path)
            #endif
            try fm.copyItem(at: source, to: copy)
            guard allowed(), let unchanged = regularFile(source), original == unchanged,
                  let file = regularFile(copy), file.0 == original.0 else { return nil }
            let proof = Self(version: 1, id: id, bytes: file.0, fileNumber: file.1, modified: file.2)
            let data = try JSONEncoder().encode(proof)
            guard data.count <= 64 * 1024 else { return nil }
            try data.write(to: marker, options: .withoutOverwriting)
            #if os(iOS)
            for url in [copy, marker] {
                try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
            }
            #endif
            guard allowed(), Self.directory(root), !fm.fileExists(atPath: destination.path) else { return nil }
            try fm.moveItem(at: staging, to: destination)
            return read(root: root, name: id.directory, owner: id.owner, record: id.record)
        } catch {
            return nil
        }
    }

    func footprint(root: URL) -> Int64? {
        let marker = root.appendingPathComponent(id.directory).appendingPathComponent(Self.receipt)
        guard let (size, _, _) = Self.regularFile(marker), bytes > 0, bytes <= Int64.max - size else { return nil }
        return bytes + size
    }

    private func containsOnlyReceiptAndPayload(root: URL) -> Bool {
        return self.containsOnlyReceiptAndPayload(in: root.appendingPathComponent(id.directory, isDirectory: true))
    }

    private func containsOnlyReceiptAndPayload(in folder: URL) -> Bool {
        var failed = false
        guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [],
            options: [.skipsSubdirectoryDescendants], errorHandler: { _, _ in failed = true; return false }) else { return false }
        var receipt = false
        var payload = false
        for case let file as URL in entries {
            switch file.lastPathComponent {
            case Self.payload where !payload: payload = true
            case Self.receipt where !receipt: receipt = true
            default: return false
            }
        }
        return !failed && receipt && payload
    }

    // The directory rename is the point of no return. A crash can leave a
    // retired copy, never a half-erased live slot that breaks the exporter.
    // Keep the receipt until even the empty directory has been removed.
    private static let retiring = ".jg2-removing-v1"

    private static func moveExclusive(_ source: Int32, _ item: String, _ destination: Int32, _ target: String) -> Bool {
        #if canImport(Darwin)
        return renameatx_np(source, item, destination, target, UInt32(RENAME_EXCL)) == 0
        #else
        var metadata = stat()
        return fstatat(destination, target, &metadata, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT &&
            renameat(source, item, destination, target) == 0
        #endif
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private static func unchanged(_ descriptor: Int32, _ parent: Int32, _ name: String) -> Bool {
        var before = stat(), after = stat()
        return fstat(descriptor, &before) == 0 && fstatat(parent, name, &after, AT_SYMLINK_NOFOLLOW) == 0 &&
            before.st_dev == after.st_dev && before.st_ino == after.st_ino
    }

    private static func absent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    private static func node(_ url: URL) -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return UInt64(info.st_ino)
    }

    func stageRemoval(root: URL, allowed: () -> Bool) -> URL? {
        let folder = root.appendingPathComponent(id.directory, isDirectory: true)
        let holding = root.appendingPathComponent(Self.retiring, isDirectory: true)
        guard allowed(), Self.directory(root), name == id.directory else { return nil }
        let parent = open(root.path, Self.directoryFlags)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        let slot = openat(parent, name, Self.directoryFlags)
        guard slot >= 0 else { return nil }
        defer { close(slot) }
        let marker = openat(slot, Self.receipt, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard marker >= 0 else { return nil }
        defer { close(marker) }
        var dirInfo = stat(), proofInfo = stat()
        guard fstat(slot, &dirInfo) == 0, fstat(marker, &proofInfo) == 0,
              proofInfo.st_mode & S_IFMT == S_IFREG,
              mkdirat(parent, Self.retiring, 0o700) == 0 || errno == EEXIST else { return nil }
        let destination = openat(parent, Self.retiring, Self.directoryFlags)
        guard destination >= 0 else { return nil }
        defer { close(destination) }
        let folderNode = UInt64(dirInfo.st_ino), markerNode = UInt64(proofInfo.st_ino)
        let target = holding.appendingPathComponent("\(folderNode)-\(markerNode)", isDirectory: true)
        // A permission check can yield to another owner. Validate the entire
        // record after that last callback and move between pinned directories.
        guard allowed(), Self.unchanged(parent, AT_FDCWD, root.path),
              Self.unchanged(destination, parent, Self.retiring), Self.unchanged(slot, parent, name),
              Self.unchanged(marker, slot, Self.receipt), Self.absent(target.appendingPathExtension("json")),
              Self.read(root: root, name: name, owner: id.owner, record: id.record) == self,
              self.containsOnlyReceiptAndPayload(in: folder), Self.unchanged(marker, slot, Self.receipt),
              Self.unchanged(slot, parent, name), Self.unchanged(destination, parent, Self.retiring),
              Self.moveExclusive(parent, name, destination, target.lastPathComponent) else { return nil }
        return target
    }

    private static func finishRemoval(_ folder: URL, owner: Int64, record: Int64, expected: Self? = nil) -> Bool {
        let parts = folder.lastPathComponent.split(separator: "-")
        guard parts.count == 2, let directoryID = UInt64(parts[0]), let markerID = UInt64(parts[1]),
              folder.lastPathComponent == "\(directoryID)-\(markerID)", directory(folder.deletingLastPathComponent()) else { return false }
        let end = folder.appendingPathExtension("json")
        if absent(end) {
            let marker = folder.appendingPathComponent(receipt)
            let file = folder.appendingPathComponent(payload)
            guard node(folder) == directoryID, regularFile(marker)?.1 == markerID,
                  let receipt = readReceipt(marker, owner: owner, record: record),
                  expected == nil || expected == receipt else { return false }
            if !absent(file) {
                guard let actual = regularFile(file), actual == (receipt.bytes, receipt.fileNumber, receipt.modified),
                      receipt.containsOnlyReceiptAndPayload(in: folder), unlink(file.path) == 0 else { return false }
            }
            guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [Self.receipt],
                  regularFile(marker)?.1 == markerID, moveExclusive(AT_FDCWD, marker.path, AT_FDCWD, end.path) else { return false }
        } else {
            guard regularFile(end)?.1 == markerID, let receipt = readReceipt(end, owner: owner, record: record),
                  expected == nil || expected == receipt else { return false }
        }
        if !absent(folder) {
            guard node(folder) == directoryID, rmdir(folder.path) == 0 else { return false }
        }
        return regularFile(end)?.1 == markerID && unlink(end.path) == 0
    }

    func remove(root: URL, allowed: () -> Bool) -> Bool {
        guard let folder = stageRemoval(root: root, allowed: allowed) else { return false }
        return Self.finishRemoval(folder, owner: id.owner, record: id.record, expected: self)
    }

    // Called on the serial attachment queue when the account opens. Never
    // infer a deletion from a filename or an incomplete legacy directory.
    static func resumeRemovals(root: URL, owner: Int64, record: Int64, allowed: () -> Bool) {
        let holding = root.appendingPathComponent(retiring, isDirectory: true)
        guard allowed(), directory(root), directory(holding),
              let files = FileManager.default.enumerator(at: holding, includingPropertiesForKeys: [],
                  options: [.skipsSubdirectoryDescendants]) else { return }
        for case let file as URL in files {
            guard allowed() else { return }
            let folder = file.pathExtension == "json" ? file.deletingPathExtension() : file
            _ = finishRemoval(folder, owner: owner, record: record)
        }
    }

    static func review(root: URL, owner: Int64, record: Int64, skipped: (() -> Void)? = nil, allowed: () -> Bool) -> [Self]? {
        guard allowed() else { return nil }
        var info = stat()
        guard lstat(root.path, &info) == 0 else { return errno == ENOENT ? [] : nil }
        guard directory(root), let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        var result: [Self] = []
        for name in names where name.hasPrefix("jg2_") {
            guard allowed() else { return nil }
            // A manual selection must satisfy the same folder contract as
            // removal. Preserve unrelated entries without blocking siblings.
            guard let file = read(root: root, name: name, owner: owner, record: record),
                  skipped == nil || file.containsOnlyReceiptAndPayload(root: root) else {
                skipped?()
                continue
            }
            result.append(file)
        }
        return result
    }

    static func maintenancePolicy(_ persisted: JerkgramRetentionConfiguration, historyAuthorized: Bool,
                                  mediaAuthorized: Bool) -> JerkgramRetentionConfiguration? {
        guard historyAuthorized || mediaAuthorized else { return nil }
        var configuration = persisted
        // Disabled stops new capture; old files are only erased on explicit
        // clear, never by interpreting it as "age zero" or "budget zero".
        if !historyAuthorized || configuration.accountPolicy.historyDuration == .disabled { configuration.accountPolicy.historyDuration = .forever }
        if !mediaAuthorized || configuration.accountPolicy.mediaByteLimit == .disabled { configuration.accountPolicy.mediaByteLimit = .unlimited }
        for i in configuration.chatOverrides.indices {
            if !historyAuthorized || configuration.chatOverrides[i].historyDuration == .disabled {
                configuration.chatOverrides[i].historyDuration = .forever
            }
            if !mediaAuthorized || configuration.chatOverrides[i].mediaByteLimit == .disabled {
                configuration.chatOverrides[i].mediaByteLimit = .unlimited
            }
        }
        if configuration.accountPolicy.historyDuration == .forever, configuration.accountPolicy.mediaByteLimit == .unlimited,
           !configuration.chatOverrides.contains(where: {
               ($0.historyDuration != nil && $0.historyDuration != .forever)
                || ($0.mediaByteLimit != nil && $0.mediaByteLimit != .unlimited)
           }) { return nil }
        return configuration
    }

    /// The same order as Build203. Accumulate all chat budgets together so
    /// that adding an exception doesn't add a full scan of every attachment.
    static func expired(_ files: [Self], policy: JerkgramRetentionConfiguration, history: Bool, media: Bool, now: Int64) -> [Self] {
        guard now > 0, !files.isEmpty,
              let policy = maintenancePolicy(policy, historyAuthorized: history, mediaAuthorized: media) else { return [] }
        var rules: [Int64: JerkgramChatRetentionOverride] = [:]
        for rule in policy.chatOverrides {
            guard rules.updateValue(rule, forKey: rule.chatPeerId) == nil else { return [] }
        }
        let ordered = files.indices.sorted {
            let lhs = files[$0].id.observation, rhs = files[$1].id.observation
            return lhs == rhs ? files[$0].name < files[$1].name : lhs < rhs
        }
        var total: Int64 = 0
        var totals: [Int64: Int64] = [:]
        var removed: [Self] = []
        var remaining: [Int] = []
        remaining.reserveCapacity(files.count)
        for index in ordered {
            let file = files[index]
            guard file.id.owner == policy.accountPeerId, file.id.observation > 0, file.bytes > 0 else { return [] }
            let rule = rules[file.id.chat]
            if history, let duration = (rule?.historyDuration ?? policy.accountPolicy.historyDuration).durationMs,
               file.id.observation < now - duration {
                removed.append(file)
            } else if media {
                let (next, overflow) = total.addingReportingOverflow(file.bytes)
                guard !overflow && file.bytes > 0 else { return [] }
                total = next
                totals[file.id.chat, default: 0] += file.bytes
                remaining.append(index)
            }
        }
        if !media { return removed }
        var removedForChat = Set<Int>()
        for index in remaining {
            let file = files[index]
            if let limit = rules[file.id.chat]?.mediaByteLimit?.byteCount, totals[file.id.chat, default: 0] > limit {
                removed.append(file)
                removedForChat.insert(index)
                totals[file.id.chat, default: 0] -= file.bytes
                total -= file.bytes
            }
        }
        if let limit = policy.accountPolicy.mediaByteLimit.byteCount {
            for index in remaining {
                if total <= limit { break }
                if removedForChat.contains(index) { continue }
                let file = files[index]
                if let rule = rules[file.id.chat], rule.historyDuration == .forever || rule.mediaByteLimit == .unlimited { continue }
                removed.append(file)
                total -= file.bytes
            }
        }
        return removed
    }
}
