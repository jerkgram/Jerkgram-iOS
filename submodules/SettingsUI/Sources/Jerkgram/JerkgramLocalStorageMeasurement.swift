import Foundation

struct JerkgramLocalStorageMeasurement: Equatable {
    var recoveredMediaBytes: Int64 = 0
    var messageHistoryBytes: Int64 = 0
    var profileHistoryBytes: Int64 = 0
    var otherBytes: Int64 = 0
    var profileDatabaseBytes: Int64 = 0
    var profileJournalBytes: Int64 = 0
    var profileAuxiliaryBytes: Int64 = 0
    var incomplete = false

    // Called only by the storage screen's utility worker, never during list layout.
    static func measure(accountDirectory: URL, mediaDirectory: URL, profileDirectory: URL) -> Self {
        var result = Self()
        func files(_ directory: URL, add: (URL, Int64) -> Void) {
            let manager = FileManager.default
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) else { return }
            guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
                result.incomplete = true
                return
            }
            guard isDirectory.boolValue,
                  let enumeration = manager.enumerator(
                    at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: [.skipsHiddenFiles],
                    errorHandler: { _, _ in result.incomplete = true; return true }
                  ) else { result.incomplete = true; return }
            for case let url as URL in enumeration {
                do {
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    if values.isSymbolicLink == true { enumeration.skipDescendants(); continue }
                    guard values.isRegularFile == true else { continue }
                    add(url, Int64(max(0, values.fileSize ?? 0)))
                } catch { result.incomplete = true }
            }
        }
        files(accountDirectory) { url, bytes in
            let relative = String(url.path.dropFirst(accountDirectory.path.count + 1))
            if relative.hasPrefix("media/") || relative.hasPrefix("recovered-media/") { result.recoveredMediaBytes += bytes }
            else if url.lastPathComponent == "events.jsonl" { result.messageHistoryBytes += bytes }
            else { result.otherBytes += bytes }
        }
        files(mediaDirectory) { _, bytes in result.recoveredMediaBytes += bytes }
        // Includes SQLite, its WAL/SHM and retained migration files in this account only.
        files(profileDirectory) { url, bytes in
            result.profileHistoryBytes += bytes
            if url.lastPathComponent == "history-v2.sqlite" { result.profileDatabaseBytes += bytes }
            else if url.lastPathComponent == "history-v2.sqlite-wal" || url.lastPathComponent == "history-v2.sqlite-shm" { result.profileJournalBytes += bytes }
            else { result.profileAuxiliaryBytes += bytes }
        }
        return result
    }
}

