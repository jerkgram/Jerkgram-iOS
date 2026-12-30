import Foundation
import Darwin
import SwiftSignalKit

// Keep the expensive native decoder bounded independently from the
// document copied by the picker. These are resource budgets, not limits
// of the Telegram theme format.
let maximumImportedThemeBytes = 256 * 1024
let maximumImportedDocumentBytes = 4 * 1024 * 1024

enum ThemeImportError: Error, Equatable {
    case unreadable
    case tooLarge
}

// Complete UTF-8 batches end at LF, or EOF for the last batch. Preserve
// indentation, values and the native Character.isNewline separators. A
// rejected UTF-8 sequence is invalid even inside a discarded comment.
private func appendDefinitions(_ batch: Data, to output: inout Data, isCancelled: () -> Bool) throws {
    guard let text = String(data: batch, encoding: .utf8) else { throw ThemeImportError.unreadable }
    var start = text.startIndex
    var lines = 0
    while start < text.endIndex {
        if lines % 1024 == 0 && isCancelled() { throw ThemeImportError.unreadable }
        let stop = text[start...].firstIndex(where: { $0.isNewline }) ?? text.endIndex
        let next = stop == text.endIndex ? stop : text.index(after: stop)
        let line = text[start ..< stop]
        // PresentationThemeCoder ignores all lines without a colon.
        if line.contains(":") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.hasPrefix("#") && !trimmed.hasPrefix("//") {
                let bytes = text[start ..< next].utf8
                guard bytes.count <= maximumImportedThemeBytes - output.count else { throw ThemeImportError.tooLarge }
                output.append(contentsOf: bytes)
            }
        }
        start = next
        lines += 1
    }
}

// The native import picker has already copied this file. Never follow a final
// symlink, fetch a remote URL or dispose the user's source. The decoder needs
// the complete bytes, but a cancelled import need not finish reading them.
func readLocalThemeCopy(_ url: URL, isCancelled: () -> Bool) throws -> Data {
    guard !isCancelled(), url.isFileURL else { throw ThemeImportError.unreadable }
    if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" { throw ThemeImportError.unreadable }
    let manager = FileManager.default
    do {
        let before = try manager.attributesOfItem(atPath: url.path)
        guard before[.type] as? FileAttributeType == .typeRegular,
              let size = (before[.size] as? NSNumber)?.int64Value, size > 0,
              let volume = before[.systemNumber] as? NSNumber,
              let number = before[.systemFileNumber] as? NSNumber,
              let modified = before[.modificationDate] as? Date else { throw ThemeImportError.unreadable }

        guard size <= Int64(maximumImportedDocumentBytes) else { throw ThemeImportError.tooLarge }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw ThemeImportError.unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, opened.st_dev == volume.int32Value, opened.st_ino == number.uint64Value,
              opened.st_size == size else { throw ThemeImportError.unreadable }
        let compact = size > Int64(maximumImportedThemeBytes)
        var data = Data(capacity: min(Int(size), maximumImportedThemeBytes))
        var pending = Data()
        var remaining = Int(size)
        while remaining > 0 {
            guard !isCancelled(),
                  let chunk = try file.read(upToCount: min(64 * 1024, remaining)), !chunk.isEmpty,
                  chunk.count <= remaining else { throw ThemeImportError.unreadable }
            remaining -= chunk.count
            if !compact {
                data.append(chunk)
            } else if let lf = chunk.lastIndex(of: 10) {
                pending.append(chunk[...lf])
                try appendDefinitions(pending, to: &data, isCancelled: isCancelled)
                pending.removeAll(keepingCapacity: true)
                pending.append(chunk[(lf + 1)...])
            } else {
                pending.append(chunk)
            }
        }
        if !pending.isEmpty {
            try appendDefinitions(pending, to: &data, isCancelled: isCancelled)
        }
        guard !data.isEmpty, !isCancelled() else { throw ThemeImportError.unreadable }
        // A provider can overwrite the same inode and restore the old mtime.
        // Validate the open handle as well as the final directory entry.
        var finished = stat()
        guard fstat(descriptor, &finished) == 0, finished.st_size == size,
              finished.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
              finished.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec else { throw ThemeImportError.unreadable }
        let after = try manager.attributesOfItem(atPath: url.path)
        guard after[.type] as? FileAttributeType == .typeRegular,
              after[.systemNumber] as? NSNumber == volume,
              after[.systemFileNumber] as? NSNumber == number,
              after[.modificationDate] as? Date == modified,
              (after[.size] as? NSNumber)?.int64Value == size else { throw ThemeImportError.unreadable }
        return data
    } catch let error as ThemeImportError {
        throw error
    } catch {
        throw ThemeImportError.unreadable
    }
}

func readImportedThemeFile<Value>(_ url: URL, decode: @escaping (Data) -> Value?) -> Signal<Result<Value, ThemeImportError>, NoError> {
    return Signal<Result<Value, ThemeImportError>, NoError> { subscriber in
        let cancelled = Atomic(value: false)
        Queue.concurrentDefaultQueue().async {
            let result: Result<Value, ThemeImportError>
            do {
                let data = try readLocalThemeCopy(url, isCancelled: { cancelled.with { $0 } })
                guard !cancelled.with({ $0 }) else { return }
                guard let theme = decode(data) else { throw ThemeImportError.unreadable }
                result = .success(theme)
            } catch {
                result = .failure(error as? ThemeImportError ?? .unreadable)
            }
            guard !cancelled.with({ $0 }) else { return }
            subscriber.putNext(result)
            subscriber.putCompletion()
        }
        return ActionDisposable {
            _ = cancelled.swap(true)
        }
    }
    |> deliverOnMainQueue
}
