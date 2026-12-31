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
    private(set) var onlyProfilesIncomplete = false
    // When just one half of a conversation is selected its linked bytes
    // must not be included in the chart, row or destructive action.
    var standaloneMediaBytes: Int64?
    var standaloneMessageBytes: Int64?

    struct Display: Equatable {
        let selectable: JerkgramLocalStorageMeasurement
        let keptMediaBytes: Int64
        let keptMessageBytes: Int64
        let keptProfileBytes: Int64
    }

    // Keep the user's selection separate from what was actually reviewed.
    // Only the latter may reach the confirmation, journal and deletion stages.
    struct ClearPlan {
        var selected = Set<String>()
        var limited = Set<String>()
        var stale = false
        var hasLinkedCopies = false
        var messageBytes: Int64 = 0
        var mediaBytes: Int64 = 0

        var touchesDocuments: Bool {
            !selected.isDisjoint(with: ["messages", "profiles", "media"])
        }

        var clearsCopies: Bool {
            !selected.isDisjoint(with: ["media", "capturedMedia"]) && !selected.isDisjoint(with: ["messages", "verifiedMessages"])
        }

        var journalCategories: Set<String> {
            var result = selected
            if clearsCopies && result.contains("capturedMedia") { result.insert("linkedAttachments") }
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

    // Snapshot of the independent readers. Nil means the reader failed, zero
    // means it completed without finding any eligible data. Neither the chart
    // nor the confirmation can grant ownership just from a folder's size.
    struct Review {
        typealias LegacyUsage = (messages: Int64, media: Int64?, profiles: Int64)
        let disk: JerkgramLocalStorageMeasurement
        let pending: Set<String>
        let logBytes: Int64?
        let eventMediaBytes: Int64
        let legacyUsage: LegacyUsage?
        let importsVerified: Bool
        let capturedBytes: Int64?
        let capturedComplete: Bool
        let conversationBytes: Int64
        let importedMediaBytes: Int64
        let importedMessageBytes: Int64
        let verifiedMessageBytes: Int64?
        let messagesComplete: Bool
        let linkedMessageBytes: Int64
        let unavailableMessageBytes: Int64
        let profilesVerified: Bool
        let hasObserver: Bool
        let hasProfileRecords: Bool
        let observerHasHistory: Bool
        var documentsVerified: Bool {
            importsVerified && legacyUsage != nil && (!disk.incomplete || disk.onlyProfilesIncomplete) && logBytes == disk.messageHistoryBytes
        }

        func journalMeasurement(_ raw: JerkgramLocalStorageMeasurement) -> JerkgramLocalStorageMeasurement {
            var checked = raw
            // An inaccessible profile directory is not an error in the
            // independent message and media scans. Profile completion has
            // its own guard and never infers emptiness from an unopened DB.
            checked.incomplete = !documentsVerified
            if hasObserver && !observerHasHistory {
                checked.profileHistoryBytes -= disk.profileDatabaseBytes + disk.profileJournalBytes
            }
            return checked
        }

        func clearPlan(requested: Set<String>, copiesOnly: Bool = false) -> ClearPlan {
            var plan = ClearPlan()
            let reviewed = documentsVerified
            let verified = verifiedMessageBytes ?? 0
            plan.hasLinkedCopies = linkedMessageBytes > 0
            if requested.contains("messages") {
                if reviewed && messagesComplete && !copiesOnly {
                    plan.selected.insert("messages")
                } else {
                    if verified > 0 { plan.selected.insert("verifiedMessages") }
                    if !copiesOnly { plan.limited.insert("messages") }
                }
            }
            if requested.contains("media") {
                if let capturedBytes {
                    // Payloads and receipts are counted once. Imported files
                    // live outside these two directories.
                    let remaining = disk.recoveredMediaBytes - eventMediaBytes
                    let withCopies = !plan.selected.isDisjoint(with: ["messages", "verifiedMessages"]) &&
                        verified >= linkedMessageBytes && linkedMessageBytes > unavailableMessageBytes && conversationBytes > 0
                    if reviewed && (remaining < capturedBytes || remaining - capturedBytes < conversationBytes) {
                        plan.stale = true
                    } else {
                        let linked = withCopies ? conversationBytes : 0
                        let complete = reviewed && capturedComplete && remaining - capturedBytes == linked && unavailableMessageBytes == 0
                        if !complete { plan.limited.insert("media") }
                        if reviewed, let eligibleEvents = legacyUsage?.media, complete || !pending.contains("media") {
                            plan.mediaBytes = eligibleEvents + capturedBytes + linked + importedMediaBytes
                            if plan.mediaBytes > 0 { plan.selected.insert("media") }
                        } else {
                            // Never acknowledge a broader interrupted operation
                            // for a subset verified by the native readers alone.
                            plan.limited.insert("media")
                            plan.mediaBytes = capturedBytes + linked
                            if plan.mediaBytes > 0 { plan.selected.insert("capturedMedia") }
                        }
                    }
                } else {
                    plan.limited.insert("media")
                }
            }
            if requested.contains("messages") {
                let preserved = plan.clearsCopies && conversationBytes > 0 && verified >= linkedMessageBytes ? unavailableMessageBytes : linkedMessageBytes
                if preserved > 0 { plan.limited.insert("messages") }
                plan.messageBytes = max(0, verified - preserved)
                if plan.selected.contains("messages") {
                    plan.messageBytes += (legacyUsage?.messages ?? 0) + importedMessageBytes
                }
                if plan.messageBytes == 0 {
                    plan.selected.subtract(["messages", "verifiedMessages"])
                }
            }
            if requested.contains("profiles") {
                if reviewed && !disk.incomplete && profilesVerified && (disk.profileHistoryBytes == disk.profileAuxiliaryBytes || hasObserver)
                    && (observerHasHistory || hasProfileRecords || (legacyUsage?.profiles ?? 0) > 0)
                    && (disk.profileAuxiliaryBytes == 0 || !pending.contains("profiles")) {
                    plan.selected.insert("profiles")
                }
                if !plan.selected.contains("profiles") || disk.profileAuxiliaryBytes != 0 { plan.limited.insert("profiles") }
            }
            return plan
        }

        // The journal and empty-category recovery use the raw measurement.
        // Only publish selectable amounts after the full scan has settled.
        func display(_ raw: JerkgramLocalStorageMeasurement) -> Display {
            let plan = clearPlan(requested: ["media", "messages", "profiles"])
            var result = raw
            result.recoveredMediaBytes = plan.mediaBytes
            result.messageHistoryBytes = plan.messageBytes
            result.standaloneMediaBytes = clearPlan(requested: ["media"]).mediaBytes
            result.standaloneMessageBytes = clearPlan(requested: ["messages"]).messageBytes
            let reserved = observerHasHistory ? disk.profileAuxiliaryBytes : disk.profileHistoryBytes
            result.profileHistoryBytes = plan.selected.contains("profiles") ? max(0, raw.profileHistoryBytes - reserved) : 0
            return Display(selectable: result, keptMediaBytes: max(0, raw.recoveredMediaBytes - plan.mediaBytes),
                keptMessageBytes: max(0, raw.messageHistoryBytes - plan.messageBytes),
                keptProfileBytes: raw.profileHistoryBytes - result.profileHistoryBytes)
        }
    }

    // A crash between the last deletion and finishing the journal can
    // leave an empty category with no selectable slice in the storage chart.
    func reviewedEmpty(in pending: Set<String>, historyComplete: Bool = true, profilesComplete: Bool = true,
                       verifiedMessageBytes: Int64? = nil, linkedMessageBytes: Int64 = 0,
                       unavailableMessageBytes: Int64 = 0,
                       capturedMediaEmpty: Bool = false, standaloneMediaEmpty: Bool = true, linkedMediaEmpty: Bool = true,
                       verifiedProfilesEmpty: Bool = false) -> Set<String> {
        // A bad history row must not hide an independently verified empty
        // media directory. An incomplete filesystem scan still gates all files.
        return pending.filter { category in
            // A partial clear deliberately preserves owners of unverified files.
            if category == "verifiedMessages" { return verifiedMessageBytes == unavailableMessageBytes }
            if category == "unlinkedEntries" { return verifiedMessageBytes == linkedMessageBytes }
            if category == "capturedMedia" { return capturedMediaEmpty }
            if category == "linkedAttachments" { return linkedMediaEmpty && verifiedMessageBytes != nil }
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
            else if relative == "events.jsonl" { result.messageHistoryBytes += bytes }
            else { result.otherBytes += bytes }
        }
        files(mediaDirectory) { _, _, bytes in result.recoveredMediaBytes += bytes }
        // Includes SQLite, its WAL/SHM and retained migration files in this account only.
        let otherScansFinished = !result.incomplete
        files(profileDirectory) { url, level, bytes in
            result.profileHistoryBytes += bytes
            if level != 1 { result.profileAuxiliaryBytes += bytes }
            else if url.lastPathComponent == "history-v2.sqlite" { result.profileDatabaseBytes += bytes }
            else if url.lastPathComponent == "history-v2.sqlite-wal" || url.lastPathComponent == "history-v2.sqlite-shm" { result.profileJournalBytes += bytes }
            else { result.profileAuxiliaryBytes += bytes }
        }
        result.onlyProfilesIncomplete = otherScansFinished && result.incomplete
        return result
    }
}
