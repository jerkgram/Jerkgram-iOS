import Foundation

/// Device-wide typography is independent of the current account and of portable chat backups.
public enum JerkgramFontChoice: Hashable, Codable {
    case system
    case rounded
    case serif
    case imported(String)
}

public enum JerkgramFontError: Error {
    case invalid, duplicate, limit, unavailable, library, stale
}

/// Only this index publishes a change. Files named by a UUID are immutable after import.
struct JerkgramFontIndex: Codable, Equatable {
    struct Face: Codable, Equatable {
        let family: String
        let postScript: String
        let weight: Double
        let italic: Bool
        let variable: Bool

        static func valid(_ name: String) -> Bool {
            !name.isEmpty && name.utf8.count <= 256 && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
                && name.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
                }
        }
    }

    struct File: Codable, Equatable {
        let id: UUID
        let bytes: Int
        var faces: [Face]
    }

    static let maxFile = 32 * 1024 * 1024
    static let maxLibrary = 64 * 1024 * 1024
    static let maxFaces = 96
    var version = 1
    var generation = UUID()
    var files: [File] = []
    var choice: JerkgramFontChoice = .system

    var families: [String] {
        Set(files.flatMap { $0.faces.map(\.family) }).sorted()
    }

    func activeFiles() -> [File] {
        guard case let .imported(family) = choice else { return [] }
        return files.compactMap { file in
            let active = file.faces.filter { $0.family == family }
            return active.isEmpty ? nil : File(id: file.id, bytes: file.bytes, faces: active)
        }
    }

    func validate() throws {
        guard version == 1, files.count <= Self.maxFaces, Set(files.map(\.id)).count == files.count,
              files.allSatisfy({ (1 ... Self.maxFile).contains($0.bytes) && !$0.faces.isEmpty }),
              files.reduce(0, { $0 + $1.bytes }) <= Self.maxLibrary else { throw JerkgramFontError.library }
        let faces = files.flatMap(\.faces)
        guard faces.count <= Self.maxFaces, Set(faces.map(\.postScript)).count == faces.count,
              faces.allSatisfy({ Face.valid($0.family) && Face.valid($0.postScript) && $0.weight.isFinite }),
              !(choice.isImport && activeFiles().isEmpty) else { throw JerkgramFontError.library }
    }

    /// Return the faces to publish. Reimport of the same collection after deleting one of
    /// its families restores just that family in the existing blob. A name match is insufficient.
    @discardableResult
    mutating func add(_ file: File, identical: (File) throws -> Bool = { _ in false }) throws -> [Face] {
        let existing = Set(files.flatMap { $0.faces.map(\.postScript) })
        let missing = file.faces.filter { !existing.contains($0.postScript) }
        guard !file.faces.isEmpty else { throw JerkgramFontError.invalid }
        if missing.count != file.faces.count {
            guard !missing.isEmpty, let i = files.firstIndex(where: { stored in
                stored.bytes == file.bytes && stored.faces.count + missing.count == file.faces.count
                    && stored.faces.allSatisfy { file.faces.contains($0) }
            }), try identical(files[i]) else { throw JerkgramFontError.duplicate }
            guard files.reduce(missing.count, { $0 + $1.faces.count }) <= Self.maxFaces else { throw JerkgramFontError.limit }
            files[i].faces.append(contentsOf: missing)
            return missing
        }
        guard file.bytes <= Self.maxFile, files.reduce(file.bytes, { $0 + $1.bytes }) <= Self.maxLibrary,
              files.reduce(file.faces.count, { $0 + $1.faces.count }) <= Self.maxFaces else { throw JerkgramFontError.limit }
        files.append(file)
        return missing
    }

    mutating func remove(_ family: String) {
        for i in files.indices { files[i].faces.removeAll { $0.family == family } }
        files.removeAll { $0.faces.isEmpty }
        if choice == .imported(family) { choice = .system }
    }

    /// Keep a real italic face when present, then select the nearest weight in that family.
    static func distance(_ face: Face, weight: Double, italic: Bool) -> Double {
        let delta = face.variable ? 0 : abs(face.weight - weight)
        return (face.italic == italic ? 0 : 4) + delta
    }
}

extension JerkgramFontChoice {
    var isImport: Bool {
        if case .imported = self { return true }
        return false
    }
}

/// Access only on the font I/O queue. A failed write cannot replace the last usable index.
struct JerkgramFontDisk {
    typealias Index = JerkgramFontIndex
    let folder: URL
    private var manifest: URL { folder.appendingPathComponent("library.json") }
    private func blob(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".font") }

    static func read(_ url: URL, limit: Int) throws -> Data {
        guard url.isFileURL else { throw JerkgramFontError.invalid }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let count = properties.fileSize, count > 0 else { throw JerkgramFontError.invalid }
        guard count <= limit else { throw JerkgramFontError.limit }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: count + 1), data.count == count else { throw JerkgramFontError.invalid }
        return data
    }

    static func source(_ url: URL) throws -> Data {
        guard ["ttf", "otf", "ttc", "otc"].contains(url.pathExtension.lowercased()) else { throw JerkgramFontError.invalid }
        let data = try read(url, limit: Index.maxFile)
        guard data.count >= 12 else { throw JerkgramFontError.invalid }
        let tag = Array(data.prefix(4))
        if tag == Array("ttcf".utf8) {
            let count = data[8 ..< 12].reduce(0) { ($0 << 8) | Int($1) }
            guard (1 ... Index.maxFaces).contains(count), data.count >= 12 + count * 4 else {
                throw JerkgramFontError.invalid
            }
        } else if tag != [0, 1, 0, 0] && tag != Array("OTTO".utf8) && tag != Array("true".utf8) {
            throw JerkgramFontError.invalid
        }
        return data
    }

    func load() throws -> Index {
        do {
            let data = try Self.read(manifest, limit: 256 * 1024)
            let index = try JSONDecoder().decode(Index.self, from: data)
            try index.validate()
            return index
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Index()
        } catch {
            // Never replace a newer, corrupt or temporarily inaccessible catalogue.
            throw JerkgramFontError.library
        }
    }

    func data(_ file: Index.File) throws -> Data {
        let data = try Self.read(blob(file.id), limit: file.bytes)
        guard data.count == file.bytes else { throw JerkgramFontError.unavailable }
        return data
    }

    func commit(_ next: Index, additions: [UUID: Data]) throws {
        try next.validate()
        let encoded = try JSONEncoder().encode(next)
        guard encoded.count <= 256 * 1024 else { throw JerkgramFontError.limit }
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        var directory = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #endif
        var created: [URL] = []
        do {
            for (id, data) in additions {
                let url = blob(id)
                try data.write(to: url, options: .withoutOverwriting)
                created.append(url)
            }
            try encoded.write(to: manifest, options: .atomic)
        } catch {
            for url in created { try? manager.removeItem(at: url) }
            throw error
        }
        clean(next)
    }

    func clean(_ index: Index) {
        let keep = Set(index.files.map(\.id))
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard url.pathExtension == "font", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  !keep.contains(id), (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
