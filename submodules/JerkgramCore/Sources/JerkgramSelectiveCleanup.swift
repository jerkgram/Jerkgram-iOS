import Foundation

public enum JerkgramLocalDataCategory: String, CaseIterable, Hashable {
    case profiles, media, messages
}
public enum JerkgramSelectiveCleanupError: Error { case pendingWrites, unsafeDirectory }

/// Explicit deletion, independent from automatic retention and Forever.
public enum JerkgramSelectiveCleanup {
    public static func retainedEvents(_ events: [JerkgramCanonicalEvent], accountPeerId: Int64,
                                      categories: Set<JerkgramLocalDataCategory>) throws -> [JerkgramCanonicalEvent] {
        for event in events where event.accountPeerId != accountPeerId {
            throw JerkgramCoreError.accountScopeMismatch(expected: accountPeerId, actual: event.accountPeerId)
        }
        return events.compactMap { event in
            let removeHistory: Bool
            switch event.kind {
            case .deletedMessage, .editedMessage, .deletedReply: removeHistory = categories.contains(.messages)
            case .profileSnapshot, .presence, .gift, .personalChannel: removeHistory = categories.contains(.profiles)
            case .recoveredMedia: removeHistory = false
            }
            // Media-only records preserve their message identity but no history text.
            if removeHistory && (categories.contains(.media) || event.payload.mediaRelativePath == nil) { return nil }
            if event.kind == .recoveredMedia && categories.contains(.media) { return nil }
            var payload = event.payload
            if categories.contains(.media) { payload.mediaRelativePath = nil; payload.mediaByteCount = nil }
            if removeHistory {
                payload = JerkgramEventPayload(mediaKind: event.payload.mediaKind,
                    mediaRelativePath: event.payload.mediaRelativePath, mediaByteCount: event.payload.mediaByteCount)
            }
            if !removeHistory && payload == event.payload { return event }
            return JerkgramCanonicalEvent(accountPeerId: event.accountPeerId, chatPeerId: event.chatPeerId,
                eventId: event.eventId, sequence: event.sequence, kind: removeHistory ? .recoveredMedia : event.kind,
                senderPeerId: event.senderPeerId, messageNamespace: event.messageNamespace, messageId: event.messageId,
                observedAtMs: event.observedAtMs, payload: payload)
        }
    }

    /// Only caller-owned account media directories. Refuse symlink ancestors;
    /// unlink regular files without following links, preserving unrelated stores.
    public static func removeFiles(in directory: URL, ownedRoot: URL) throws {
        let fm = FileManager.default
        let owner = ownedRoot.standardizedFileURL
        var ancestor = directory.standardizedFileURL
        guard ancestor.path == owner.path || ancestor.path.hasPrefix(owner.path + "/") else {
            throw JerkgramSelectiveCleanupError.unsafeDirectory
        }
        // Stop at the trusted account container; OS aliases such as /var are
        // legitimate on iOS/macOS. Reject links in every caller-owned component.
        while true {
            if (try? ancestor.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw JerkgramSelectiveCleanupError.unsafeDirectory
            }
            if ancestor.path == owner.path { break }
            ancestor.deleteLastPathComponent()
        }
        guard fm.fileExists(atPath: directory.path) else { return }
        var enumerationError: Error?
        guard let enumeration = fm.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [],
            errorHandler: { _, error in enumerationError = error; return false }) else {
            throw JerkgramSelectiveCleanupError.unsafeDirectory
        }
        for case let file as URL in enumeration {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { enumeration.skipDescendants(); continue }
            if values.isRegularFile == true { try fm.removeItem(at: file) }
        }
        if let enumerationError { throw enumerationError }
    }

    public static func apply(accountPeerId: Int64, categories: Set<JerkgramLocalDataCategory>,
                             store: JerkgramJSONLEventStore, rootURL: URL,
                             didPublish: () -> Void = {}) throws {
        guard !categories.isEmpty else { return }
        try store.withExclusiveAccess {
            let original = try store.events(accountPeerId: accountPeerId, chatPeerId: nil)
            let retained = try self.retainedEvents(original, accountPeerId: accountPeerId, categories: categories)
            // Publish canonical bytes/index before unlinking media. Failure leaves files intact.
            if retained != original { try store.replaceAtomically(accountPeerId: accountPeerId, events: retained) }
            // A later independent file-owner error must not reopen the old
            // recorder generation after the canonical commit succeeded.
            didPublish()
            if categories.contains(.media) {
                let account = rootURL.appendingPathComponent("accounts").appendingPathComponent(String(accountPeerId))
                for name in ["media", "recovered-media"] { try self.removeFiles(in: account.appendingPathComponent(name), ownedRoot: rootURL) }
            }
        }
    }
}


/// Read-only lookup for an already retained file. An absent/cleared file is
/// not permission to recreate it from an ordinary MediaBox cache. Never
/// create directories, touch timestamps, copy, link or remove anything.
public enum JerkgramRetainedMediaReadLookup {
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
