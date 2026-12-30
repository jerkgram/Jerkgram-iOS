import Foundation
#if canImport(Darwin)
import Darwin
#endif

struct JerkgramLocalStorageMeasurement: Equatable {
    var recoveredMediaBytes: Int64 = 0
    var messageHistoryBytes: Int64 = 0
    var profileHistoryBytes: Int64 = 0
    var otherBytes: Int64 = 0
    var profileDatabaseBytes: Int64 = 0
    var profileJournalBytes: Int64 = 0
    var profileAuxiliaryBytes: Int64 = 0
    var incomplete = false

    // Keep the user's selection separate from what was actually reviewed.
    // Only the latter may reach the confirmation, journal and deletion stages.
    struct ClearPlan {
        var selected = Set<String>()
        var limited = Set<String>()
        var stale = false
        var hasLinkedCopies = false

        var clearsCopies: Bool {
            selected.contains("media") && !selected.isDisjoint(with: ["messages", "verifiedMessages"])
        }

        var journalCategories: Set<String> {
            var result = selected
            for (category, subset) in [("media", clearsCopies ? "verifiedMedia" : "unlinkedMedia"), ("profiles", "verifiedProfiles"),
                                       ("messages", "unlinkedMessages")] where limited.contains(category) {
                if result.remove(category) != nil { result.insert(subset) }
            }
            if hasLinkedCopies && !clearsCopies && result.remove("verifiedMessages") != nil {
                result.insert("unlinkedEntries")
            }
            if clearsCopies && result.contains("unlinkedMessages") {
                result.insert("verifiedMessages")
            }
            return result
        }
    }

    func clearPlan(requested: Set<String>, pending: Set<String>, logBytes: Int64?, eventMediaBytes: Int64,
                   capturedBytes: Int64?, conversationBytes: Int64, hasImportedMedia: Bool,
                   profilesVerified: Bool, hasObserver: Bool, hasProfileRecords: Bool,
                   messagesComplete: Bool, hasVerifiedMessages: Bool, copiesOnly: Bool,
                   hasUnverifiedCopies: Bool = false) -> ClearPlan {
        var plan = ClearPlan()
        plan.hasLinkedCopies = conversationBytes > 0 || hasUnverifiedCopies
        let reviewed = !incomplete && logBytes == messageHistoryBytes
        if requested.contains("messages") {
            if reviewed && messagesComplete && !copiesOnly {
                plan.selected.insert("messages")
            } else {
                if hasVerifiedMessages { plan.selected.insert("verifiedMessages") }
                if !copiesOnly { plan.limited.insert("messages") }
            }
        }
        if requested.contains("media") {
            // These three inventories are disjoint. Restored archive files
            // live elsewhere and are not part of the on-disk legacy count.
            if reviewed, let capturedBytes {
                let remaining = recoveredMediaBytes - eventMediaBytes
                if remaining < capturedBytes || remaining - capturedBytes < conversationBytes {
                    plan.stale = true
                    return plan
                }
                let withCopies = !plan.selected.isDisjoint(with: ["messages", "verifiedMessages"])
                let complete = remaining - capturedBytes == (withCopies ? conversationBytes : 0) && !hasUnverifiedCopies
                if !complete { plan.limited.insert("media") }
                if (complete || !pending.contains("media")) &&
                    (eventMediaBytes > 0 || capturedBytes > 0 || (withCopies && conversationBytes > 0) || hasImportedMedia) {
                    plan.selected.insert("media")
                }
            } else {
                plan.limited.insert("media")
            }
        }
        if requested.contains("messages") && (hasUnverifiedCopies || (conversationBytes > 0 && !plan.clearsCopies)) {
            plan.limited.insert("messages")
        }
        if requested.contains("profiles") {
            // The profile owner clears recognized records, never auxiliary
            // migration files. A narrower clear cannot finish a pending full one.
            if reviewed && profilesVerified && (profileHistoryBytes == profileAuxiliaryBytes || hasObserver)
                && (hasObserver || hasProfileRecords) && (profileAuxiliaryBytes == 0 || !pending.contains("profiles")) {
                plan.selected.insert("profiles")
            }
            if !plan.selected.contains("profiles") || profileAuxiliaryBytes != 0 { plan.limited.insert("profiles") }
        }
        return plan
    }

    // A crash between the last deletion and finishing the journal can
    // leave an empty category with no selectable slice in the storage chart.
    func reviewedEmpty(in pending: Set<String>, historyComplete: Bool = true, profilesComplete: Bool = true,
                       verifiedMessageBytes: Int64? = nil, linkedMessageBytes: Int64 = 0,
                       unavailableMessageBytes: Int64 = 0,
                       standaloneMediaEmpty: Bool = true, linkedMediaEmpty: Bool = true,
                       verifiedProfilesEmpty: Bool = false) -> Set<String> {
        // A bad history row must not hide an independently verified empty
        // media directory. An incomplete filesystem scan still gates all files.
        return pending.filter { category in
            // A partial clear deliberately preserves owners of unverified files.
            if category == "verifiedMessages" { return verifiedMessageBytes == unavailableMessageBytes }
            if category == "unlinkedEntries" { return verifiedMessageBytes == linkedMessageBytes }
            guard !self.incomplete else { return false }
            switch category {
            case "messages": return historyComplete && self.messageHistoryBytes == 0
            case "unlinkedMessages": return historyComplete && self.messageHistoryBytes == linkedMessageBytes
            case "media": return self.recoveredMediaBytes == 0 && standaloneMediaEmpty && linkedMediaEmpty
            case "verifiedMedia": return standaloneMediaEmpty && linkedMediaEmpty
            case "unlinkedMedia": return standaloneMediaEmpty
            case "profiles": return profilesComplete && self.profileHistoryBytes == 0
            case "verifiedProfiles": return profilesComplete && verifiedProfilesEmpty
            default: return false
            }
        }
    }

    // Called only by the storage screen's utility worker, never during list layout.
    static func measure(accountDirectory: URL, mediaDirectory: URL, profileDirectory: URL,
                        reviewAccountFile: (String, Int64) throws -> Void = { _, _ in },
                        allowed: () -> Bool = { true }) -> Self {
        var result = Self()
        func files(_ directory: URL, add: (URL, Int, Int64) -> Void) {
            let manager = FileManager.default
            guard allowed() else { result.incomplete = true; return }
            // fileExists also returns false for a denied lookup or a dangling
            // symlink. Neither is evidence that a previous clear finished.
            var info = stat()
            guard lstat(directory.path, &info) == 0 else {
                if errno != ENOENT { result.incomplete = true }
                return
            }
            // The supplied root is already resolved by the caller. A symlink
            // in a descendant component must never select another account.
            guard directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else {
                result.incomplete = true
                return
            }
            guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
                result.incomplete = true
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR,
                  let enumeration = manager.enumerator(
                    at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: [.skipsHiddenFiles],
                    errorHandler: { _, _ in result.incomplete = true; return true }
                  ) else { result.incomplete = true; return }
            for case let url as URL in enumeration {
                guard allowed() else { result.incomplete = true; return }
                do {
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    if values.isSymbolicLink == true { result.incomplete = true; enumeration.skipDescendants(); continue }
                    guard values.isRegularFile == true else { continue }
                    guard let size = values.fileSize, size >= 0 else { result.incomplete = true; continue }
                    add(url, enumeration.level, Int64(size))
                } catch { result.incomplete = true }
            }
        }
        files(accountDirectory) { url, level, bytes in
            // The enumerator can return a different spelling of the container
            // prefix. Its depth counts descendants of the inspected root.
            guard level > 0 else { result.incomplete = true; return }
            let relative = level == 1 ? url.lastPathComponent : url.pathComponents.suffix(level).joined(separator: "/")
            do { try reviewAccountFile(relative, bytes) } catch { result.incomplete = true }
            if relative.hasPrefix("media/") || relative.hasPrefix("recovered-media/") { result.recoveredMediaBytes += bytes }
            else if url.lastPathComponent == "events.jsonl" { result.messageHistoryBytes += bytes }
            else { result.otherBytes += bytes }
        }
        files(mediaDirectory) { _, _, bytes in result.recoveredMediaBytes += bytes }
        // Includes SQLite, its WAL/SHM and retained migration files in this account only.
        files(profileDirectory) { url, _, bytes in
            result.profileHistoryBytes += bytes
            if url.lastPathComponent == "history-v2.sqlite" { result.profileDatabaseBytes += bytes }
            else if url.lastPathComponent == "history-v2.sqlite-wal" || url.lastPathComponent == "history-v2.sqlite-shm" { result.profileJournalBytes += bytes }
            else { result.profileAuxiliaryBytes += bytes }
        }
        return result
    }
}
