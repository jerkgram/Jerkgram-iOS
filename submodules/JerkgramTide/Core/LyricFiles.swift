import Foundation

struct TideTrack: Equatable {
    let namespace: Int32
    let id: Int64
    let duration: Double
    let query: TrackQuery?
    var hints = TideSearchHints()
    var name: String { "file-\(namespace)-\(id).json" }
}

enum SearchPermission: String, Codable {
    // A prior "enabled" grants metadata search only. The new value
    // requires an explicit opt-in and fails closed on older clients.
    case undecided, enabled, disabled, enabledWithISRC

    var automated: Bool { self == .enabled || self == .enabledWithISRC }
}

// Coarse local diagnostics, with no account, media or service identifiers.
enum CacheEvent: Int {
    case idle = 0, restoring, miss, stale, restored, migrated, deferred, blocked
    case automatic, manual, conflict, failed, forgotten, improved
}

// Serialize read/check/write across all instances, including recreated panels.
// The denial outlives views and does not retain an Account or any track data.
@globalActor
actor TideDisk {
    static let shared = TideDisk()
}

@TideDisk
final class LyricFiles {
    nonisolated let root: URL
    private static var pendingDenials = Set<URL>()
    var denialPending: Bool { Self.pendingDenials.contains(root) }
    private let fs = FileManager.default
    private var choice: URL { root.appendingPathComponent("search.json") }
    private struct Entry: Codable {
        // Keep v1 readable on rollback. The parser revision only describes
        // derived metadata. Always decode the raw payload at playback time.
        var version = 1
        var parserRevision: Int? = 1
        let track: String
        let duration: Double
        let value: SavedLyrics
    }

    // Codable normally drops unknown keys. Never silently trim or rewrite
    // a newer envelope, including an extension inside a nested record.
    private struct CheckedEntry: Decodable {
        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        let entry: Entry
        init(from decoder: Decoder) throws {
            typealias Fields = KeyedDecodingContainer<Key>
            func check(_ fields: Fields, _ known: Set<String>) throws {
                guard fields.allKeys.allSatisfy({ known.contains($0.stringValue) }) else { throw LookupFailure.invalid }
            }
            let file = try decoder.container(keyedBy: Key.self)
            try check(file, ["version", "parserRevision", "track", "duration", "value"])
            let value = try file.nestedContainer(keyedBy: Key.self, forKey: Key(stringValue: "value"))
            try check(value, ["hit", "ttml", "manual", "shift", "editID"])
            let hit = try value.nestedContainer(keyedBy: Key.self, forKey: Key(stringValue: "hit"))
            try check(hit, ["source", "title", "artist", "duration", "isrc", "record", "verifiedQuality", "alternateDuration"])
            let key = Key(stringValue: "record")
            if hit.contains(key), try !hit.decodeNil(forKey: key) {
                try check(hit.nestedContainer(keyedBy: Key.self, forKey: key),
                          ["id", "trackName", "artistName", "duration", "instrumental", "hasWordSync",
                           "lyricsfile", "syncedLyrics", "plainLyrics"])
            }
            entry = try Entry(from: decoder)
            guard entry.version == 1, entry.parserRevision == nil || entry.parserRevision == 1,
                  (1...3600).contains(entry.duration), (-5...5).contains(entry.value.shift) else {
                throw LookupFailure.invalid
            }
        }
    }

    nonisolated init(account: URL) { root = account.standardizedFileURL.appendingPathComponent("JerkgramTide-v1", isDirectory: true) }

    private func checkDirectory(_ url: URL) throws {
        let attributes = try fs.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw LookupFailure.invalid }
    }

    private func write(_ data: Data, to url: URL) throws {
        try Task.checkCancellation()
        // Never recreate a removed Telegram account.
        try checkDirectory(root.deletingLastPathComponent())
        if !fs.fileExists(atPath: root.path) {
            try fs.createDirectory(at: root, withIntermediateDirectories: false)
        }
        try checkDirectory(root)
        #if os(iOS)
        var folder = root
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    private func read(_ url: URL, max: Int) throws -> Data? {
        do {
            // Neither account nor cache may alias a different account's data.
            try checkDirectory(root.deletingLastPathComponent())
            try checkDirectory(root)
            let attrs = try fs.attributesOfItem(atPath: url.path)
            guard (attrs[.type] as? FileAttributeType) == .typeRegular,
                  let length = attrs[.size] as? NSNumber, length.intValue <= max else { throw LookupFailure.oversized }
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile { return nil }
          catch CocoaError.fileNoSuchFile { return nil }
    }

    private func storedPermission() throws -> SearchPermission {
        guard let data = try read(choice, max: 256) else { return .undecided }
        return try JSONDecoder().decode(SearchPermission.self, from: data)
    }

    func permission() throws -> SearchPermission {
        if denialPending {
            // Recover on first access after iOS unlock, remount or track change.
            try? setPermission(.disabled)
            return .disabled
        }
        return try storedPermission()
    }

    static func retryPending() -> Set<URL> {
        var recovered = Set<URL>()
        for folder in Array(pendingDenials) {
            let store = LyricFiles(account: folder.deletingLastPathComponent())
            do {
                try store.setPermission(.disabled)
                recovered.insert(folder)
            } catch {
                // Keep the denial in effect, including when no panel is alive.
            }
        }
        return recovered
    }

    func setPermission(_ value: SearchPermission) throws {
        if value == .disabled { Self.pendingDenials.insert(root) }
        _ = try storedPermission() // leave an unknown file intact
        try write(JSONEncoder().encode(value), to: choice)
        Self.pendingDenials.remove(root)
    }

    private func entry(at url: URL) throws -> Entry? {
        guard let bytes = try read(url, max: 3_145_728) else { return nil }
        let entry = try JSONDecoder().decode(CheckedEntry.self, from: bytes).entry
        guard entry.track == url.lastPathComponent else { throw LookupFailure.invalid }
        return entry
    }

    private func persist(_ entry: Entry, at url: URL) throws -> Int {
        let data = try JSONEncoder().encode(entry)
        guard data.count <= 3_145_728 else { throw LookupFailure.oversized }
        try write(data, to: url)
        return data.count
    }

    // Keep the observed value even when an older cache entry is not
    // applicable. A subsequent manual pick must still compare against it.
    struct Snapshot {
        let stored: SavedLyrics?
        let selection: Result<LyricSelection?, Error>
        let event: CacheEvent
        let durationDelta: Double?
    }

    func snapshot(_ track: TideTrack) throws -> Snapshot {
        try Task.checkCancellation()
        let url = root.appendingPathComponent(track.name)
        guard let current = try entry(at: url) else {
            return Snapshot(stored: nil, selection: .success(nil), event: .miss, durationDelta: nil)
        }
        let delta = track.duration - current.duration
        let result = Result { try decode(current, for: track) }
        guard case let .success(selection) = result else {
            return Snapshot(stored: current.value, selection: result, event: .blocked, durationDelta: delta)
        }
        guard var selected = selection else {
            return Snapshot(stored: current.value, selection: result, event: .stale, durationDelta: delta)
        }
        guard current.parserRevision == nil else {
            return Snapshot(stored: current.value, selection: result, event: .restored, durationDelta: delta)
        }
        // One non-suspending TideDisk turn from the legacy read to the
        // atomic rename. Do not shift the matching window on every reopen.
        if selected.saved.hit.source == .lib { selected.saved.hit.verifiedQuality = selected.quality }
        if selected.saved.editID == nil { selected.saved.editID = UUID() }
        let updated = Entry(track: current.track, duration: current.duration, value: selected.saved)
        do {
            _ = try persist(updated, at: url)
            return Snapshot(stored: selected.saved, selection: .success(selected), event: .migrated, durationDelta: delta)
        } catch {
            try Task.checkCancellation()
            // Protected storage or a full disk. Keep the existing CAS value
            // and the freshly parsed score, then retry on the next open.
            return Snapshot(stored: current.value, selection: result, event: .deferred, durationDelta: delta)
        }
    }

    func restore(_ track: TideTrack) throws -> LyricSelection? {
        try snapshot(track).selection.get()
    }

    private func decode(_ entry: Entry, for track: TideTrack) throws -> LyricSelection? {
        if entry.value.corrected {
            // Same media id, including a refined container duration. Never
            // discard an edit to initiate a new automatic match.
            guard TrackQuery.compatible(entry.duration, track.duration) else { throw LookupFailure.mismatch }
            return try LyricSelection(saved: entry.value, lyrics: entry.value.decode(duration: track.duration))
        }
        // Preserve the strict 1.5 s cutoff even when subtracting two
        // fractional decimal durations rounds the boundary down by one ULP.
        let margin = max(entry.duration.ulp, track.duration.ulp)
        guard abs(entry.duration - track.duration) < 1.5 - margin else { return nil }
        if !entry.value.manual {
            guard let query = track.query, entry.value.hit.matches(query) else { return nil }
        }
        return try LyricSelection(saved: entry.value, lyrics: entry.value.decode(duration: track.duration))
    }

    // Keep v1 lyric files rollback-readable. This separate, protected
    // account ledger holds only local edit tokens and wall-clock seconds.
    // The rolling limits cover attempts, including cancellation and misses.
    private struct RefreshLedger: Codable {
        var version = 1
        var attempts: [String: Double] = [:]
        var quiet: [String: Double] = [:]

        mutating func expire(at now: Double) {
            attempts = attempts.filter { now - $0.value < 7 * 86400 }
            quiet = quiet.filter { now - $0.value < 7 * 86400 }
        }

        mutating func silence(_ token: UUID, at now: Double) {
            quiet[token.uuidString] = now
            if quiet.count > 192, let oldest = quiet.min(by: { $0.value < $1.value }) {
                quiet[oldest.key] = nil
            }
        }
    }

    private var ledgerURL: URL { root.appendingPathComponent("refresh-v1.json") }

    private func ledger(at now: Double) throws -> RefreshLedger {
        guard now.isFinite, now > 0 else { throw LookupFailure.invalid }
        guard let data = try read(ledgerURL, max: 32_768) else { return RefreshLedger() }
        var state = try JSONDecoder().decode(RefreshLedger.self, from: data)
        guard state.version == 1, state.quiet.count <= 192, state.attempts.count <= 84,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 3 else { throw LookupFailure.invalid }
        for records in [state.attempts, state.quiet] {
            guard records.allSatisfy({ UUID(uuidString: $0.key)?.uuidString == $0.key && $0.value > 0 }) else {
                throw LookupFailure.invalid
            }
        }
        state.expire(at: now)
        return state
    }

    func authorizeRefresh() throws {
        try Task.checkCancellation()
        guard !denialPending, try storedPermission().automated else { throw CancellationError() }
    }

    func authorizeRecording() throws {
        try Task.checkCancellation()
        guard !denialPending, try storedPermission() == .enabledWithISRC else { throw CancellationError() }
    }

    func reserveRefresh(_ track: TideTrack, expected: SavedLyrics, next: UUID,
                        now: Double = Date().timeIntervalSince1970) throws -> Bool {
        try authorizeRefresh()
        guard !expected.corrected, let token = expected.editID?.uuidString,
              let query = track.query, expected.hit.matches(query) else { return false }
        var state = try ledger(at: now)
        guard state.attempts[token] == nil, state.quiet[token] == nil,
              state.attempts.values.allSatisfy({ now - $0 >= 60 }),
              state.attempts.values.filter({ now - $0 < 86400 }).count < 12,
              let current = try entry(at: root.appendingPathComponent(track.name)),
              current.parserRevision == 1, current.value == expected else { return false }
        state.attempts[token] = now
        // Reserve both identities before sending anything. A successful
        // refresh cannot provoke a second check when the panel reopens.
        state.silence(next, at: now)
        try write(JSONEncoder().encode(state), to: ledgerURL)
        return true
    }

    func commitRefresh(_ candidate: SavedLyrics, for track: TideTrack, replacing expected: SavedLyrics) throws {
        try authorizeRefresh()
        // No suspension between the consent check, compare and atomic write.
        // Do not move the original duration window on each upgrade.
        let url = root.appendingPathComponent(track.name)
        guard !candidate.corrected, !expected.corrected, let query = track.query,
              candidate.hit.matches(query), let current = try entry(at: url),
              current.parserRevision == 1, current.value == expected,
              TrackQuery.compatible(candidate.hit.duration, current.duration) else { throw LookupFailure.mismatch }
        let bytes = try persist(Entry(track: current.track, duration: current.duration, value: candidate), at: url)
        trim(excluding: url, bytes: bytes)
    }

    func save(_ saved: SavedLyrics, for track: TideTrack, replacing old: SavedLyrics? = nil, fresh: Bool = false) throws {
        try Task.checkCancellation()
        let url = root.appendingPathComponent(track.name)
        let previous = try entry(at: url)
        // Compare and mutate in one TideDisk turn, including first inserts.
        guard previous?.value == old else { throw LookupFailure.mismatch }
        guard (1...3600).contains(track.duration), (-5...5).contains(saved.shift) else { throw LookupFailure.invalid }
        let bytes = try persist(Entry(track: track.name, duration: track.duration, value: saved), at: url)
        trim(excluding: url, bytes: bytes)
        if fresh, !saved.corrected, let token = saved.editID {
            // A foreground lookup just queried the catalogs. An error in
            // this optional book-keeping must not undo the committed entry.
            let now = Date().timeIntervalSince1970
            if var state = try? ledger(at: now) {
                state.silence(token, at: now)
                try? write(JSONEncoder().encode(state), to: ledgerURL)
            }
        }
    }

    func forget(_ track: TideTrack, expecting old: SavedLyrics) throws {
        try Task.checkCancellation()
        let url = root.appendingPathComponent(track.name)
        guard try entry(at: url)?.value == old else { throw LookupFailure.mismatch }
        try fs.removeItem(at: url)
    }

    private func trim(excluding current: URL, bytes: Int) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fs.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        let entries = urls.compactMap { url -> (URL, Date, Int)? in
            guard url != current, url.lastPathComponent.hasPrefix("file-"), url.pathExtension == "json",
                  let info = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, info.contentModificationDate ?? .distantPast, info.fileSize ?? 0)
        }.sorted { $0.1 > $1.1 }
        var total = bytes
        for (i, element) in entries.enumerated() {
            total += element.2
            guard i >= 95 || total > 24 * 1024 * 1024 else { continue }
            // Never silently evict a manual correction or unreadable version.
            if let old = try? entry(at: element.0), !old.value.corrected {
                try? fs.removeItem(at: element.0)
            }
        }
    }
}

// One owner per playback session. A revision, rather than a message id alone,
// invalidates a late A response after A → B → A or a permission change.
@MainActor
final class LyricDesk {
    private let files: LyricFiles
    private let search: LyricSearch
    private var operation: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var refreshID: UUID?
    private var refreshActive = false
    private var holdPresentation = false
    private var staged: LyricSelection?
    private var attempted = false
    private var searchHints = TideSearchHints()
    private var lookupQuota = TideLookupQuota()
    private var awaitingHints = false
    var refreshing: Bool { refreshID != nil }
    private final class Member {
        weak var desk: LyricDesk?
        init(_ desk: LyricDesk) { self.desk = desk }
    }
    private static var members: [Member] = []
    private static var consentWrites: [URL: Task<Void, Never>] = [:]
    // A replacement session can be created before the old editor finishes
    // writing. Only the exact account/file pair should wait for that write.
    private static var writes: [URL: (id: UUID, job: Task<Void, Never>)] = [:]

    // Separate the optimistic shift from the last successful disk commit.
    // Queued edits of a track advance the same baseline only after rename.
    private final class Baseline {
        var saved: SavedLyrics? {
            didSet { upgradedFrom = nil }
        }
        private var upgradedFrom: UUID?
        var blocked = false

        func advance(_ result: SavedLyrics, from token: UUID) {
            guard saved?.editID == token, saved?.corrected == false else { return }
            saved = result
            upgradedFrom = token
        }

        func deletionTarget(_ requested: SavedLyrics) -> SavedLyrics {
            guard let token = upgradedFrom, requested.editID == token, let saved else { return requested }
            return saved
        }
    }

    private(set) var warning: TideLyricNotice?
    private(set) var editVersion = 0
    private var revision = 0
    private(set) var permission: SearchPermission = .undecided
    private(set) var changing = false
    private(set) var track: TideTrack?
    private(set) var cacheEvent: CacheEvent = .idle
    private(set) var cacheDurationDelta: Double?
    private(set) var contentRevision = 0
    private(set) var selection: LyricSelection? {
        didSet {
            if oldValue?.lyrics != selection?.lyrics { contentRevision &+= 1 }
        }
    }
    private var baseline = Baseline()
    private(set) var choices: ([LyricHit], TrackQuery)?
    private(set) var message = TideLyricNotice.none
    private(set) var fetching = false
    private(set) var restoring = false
    var changed: (() -> Void)?

    init(files: LyricFiles, search: LyricSearch = LyricSearch()) {
        self.files = files
        self.search = search
        Self.members.removeAll { $0.desk == nil }
        Self.members.append(Member(self))
    }

    // An updated document changes row indices. Never rebuild a live reading
    // surface under a finger, manual scroll, or VoiceOver focus. The caller
    // is already updating the screen or tearing it down when releasing.
    func holdRefreshPresentation(_ held: Bool) {
        holdPresentation = held
        if !held, let staged { publishRefresh(staged) }
    }

    private func publishRefresh(_ result: LyricSelection) {
        staged = nil
        cacheEvent = .improved
        editVersion &+= 1
        selection = result
    }

    // Only advance peers that still observe this exact automatic version.
    // The edit queue can now compare a concurrent user edit against the
    // completed rename. Unrelated or stale corrections keep their own CAS.
    private static func committed(_ result: LyricSelection, root: URL, track: TideTrack, token: UUID) {
        var notify: [LyricDesk] = []
        for desk in members.compactMap(\.desk) where desk.files.root == root && desk.track?.name == track.name {
            guard desk.baseline.saved?.editID == token, desk.baseline.saved?.corrected == false else { continue }
            desk.baseline.advance(result.saved, from: token)
            // The same file can be opened with a slightly different
            // playback duration. It shares the disk revision above, but
            // its visible score was decoded against a different clock.
            guard desk.track == track, desk.selection?.saved.editID == token, !desk.restoring else { continue }
            if desk.holdPresentation {
                desk.staged = result
            } else {
                desk.publishRefresh(result)
                notify.append(desk)
            }
        }
        // Do not call UI code halfway through updating the matching peers.
        for desk in notify { desk.changed?() }
    }

    // Called by the expanded screen, never a library sweep or OS
    // background job. Repeated playback ticks do not create new tasks.
    func setRefreshActive(_ active: Bool) {
        guard active != refreshActive else { return }
        refreshActive = active
        if active { refreshIfPossible() }
        else {
            cancelRefresh()
            attempted = false
        }
    }

    private func cancelRefresh() {
        refreshID = nil
        refresh?.cancel()
        refresh = nil
    }

    private func stopCompetingRefresh() {
        for desk in Self.members.compactMap(\.desk)
            where desk.files.root == files.root && desk.track?.name == track?.name {
            desk.cancelRefresh()
        }
    }

    private func refreshIfPossible() {
        guard refreshActive, !attempted, staged == nil, choices == nil, !fetching, !restoring, !changing,
              permission.automated, !baseline.blocked, Self.consentWrites[files.root] == nil,
              cacheEvent == .restored || cacheEvent == .migrated,
              let item = track, let query = item.query, let old = selection,
              old.mayImprove, let token = old.saved.editID else { return }
        attempted = true
        let key = files.root.appendingPathComponent(item.name)
        let id = UUID()
        refreshID = id
        refresh = Task(priority: .utility) { [weak self, files, search, baseline] in
            defer {
                if self?.refreshID == id { self?.cancelRefresh() }
            }
            do {
                // Debounce skips. Keep the cached selection visible and
                // editable throughout, without affecting the transport UI.
                try await Task.sleep(nanoseconds: 1_500_000_000)
                guard self?.refreshID == id, Self.writes[key] == nil,
                      try await files.reserveRefresh(item, expected: old.saved, next: id) else { return }
                var client = search
                client.authorize = { try await files.authorizeRefresh() }
                guard var better = try await client.improvement(over: old, query: query) else { return }
                try Task.checkCancellation()
                guard let self, self.refreshID == id, self.permission.automated,
                      self.selection?.saved.editID == token, baseline.saved?.editID == token,
                      Self.writes[key] == nil, let job = self.refresh else { return }
                better.saved.editID = id
                // Editors that start during the atomic rename must await
                // this turn, including replacement desks for the same file.
                // A user edit queued behind this rename can outlive its
                // panel. Retain the matching baselines, not the controllers.
                let pending = Self.members.compactMap(\.desk).filter {
                    $0.files.root == files.root && $0.track?.name == item.name && $0.baseline.saved?.editID == token
                }.map(\.baseline)
                Self.writes[key] = (id, job)
                defer { if Self.writes[key]?.id == id { Self.writes[key] = nil } }
                try await files.commitRefresh(better.saved, for: item, replacing: old.saved)
                Self.committed(better, root: files.root, track: item, token: token)
                for previous in pending { previous.advance(better.saved, from: token) }
            } catch {
                // Missing data, stale writes and network errors are silent.
                // A manual selection, error banner or shift always wins.
            }
        }
    }

    /// An interruption stops lookups. A pending removal or consent write
    /// with a visible selection still owns its completion on this track.
    /// Return true only if the caller needs to reopen after revalidation.
    func suspendRequests() -> Bool {
        setRefreshActive(false)
        guard fetching || restoring || changing else { return false }
        if !fetching && selection != nil { return false }
        let reopen = selection == nil
        cancel()
        return reopen
    }

    func cancel() {
        awaitingHints = false
        cancelRefresh()
        revision &+= 1
        editVersion &+= 1
        operation?.cancel()
        operation = nil
        choices = nil
        message = .none
        fetching = false
        restoring = false
    }

    func reset() {
        cancel()
        attempted = false
        staged = nil
        holdPresentation = false
        refreshActive = false
        selection = nil
        baseline = Baseline()
        cacheEvent = .idle
        cacheDurationDelta = nil
        track = nil
        searchHints = TideSearchHints()
        lookupQuota = TideLookupQuota()
        permission = .undecided
        warning = nil
    }

    func open(_ item: TideTrack) {
        if track == item && restoring && cacheEvent == .restoring { return }
        reset()
        track = item
        searchHints = item.hints
        restoring = true
        cacheEvent = .restoring
        let stamp = revision
        let pending = Self.consentWrites[files.root]
        let saving = Self.writes[files.root.appendingPathComponent(item.name)]?.job
        operation = Task { [weak self, files] in
            await pending?.value
            await saving?.value
            do {
                // An unreadable permission file must prevent automatic HTTP
                // without hiding an independent, readable offline selection.
                let allowed = try? await files.permission()
                let pendingDenial = await files.denialPending
                guard let self, self.revision == stamp else { return }
                self.permission = allowed ?? .disabled
                if allowed == nil {
                    self.message = .permissionUnavailable
                }
                if pendingDenial { self.warning = .unsavedDenial }
                let snapshot = try await files.snapshot(item)
                guard self.revision == stamp else { return }
                self.baseline.saved = snapshot.stored
                self.cacheEvent = snapshot.event
                self.cacheDurationDelta = snapshot.durationDelta
                let cached = try snapshot.selection.get()
                self.restoring = false
                self.selection = cached
                if self.permission.automated && cached == nil { self.automatic() }
                else { self.refreshIfPossible() }
                self.changed?()
            } catch {
                guard let self, self.revision == stamp else { return }
                self.restoring = false
                self.cacheEvent = .blocked
                self.baseline.blocked = true
                self.message = error as? LookupFailure == .mismatch
                    ? .durationChanged
                    : .storageUnavailable
                self.changed?()
            }
        }
    }

    static func retryDenials() {
        Task {
            let recovered = await LyricFiles.retryPending()
            for desk in members.compactMap(\.desk) where recovered.contains(desk.files.root) && desk.warning != nil {
                desk.warning = nil
                if desk.message == .unsavedDenial { desk.message = .none }
                desk.changed?()
            }
        }
    }

    func allow(_ enabled: Bool, includeISRC: Bool = false) {
        guard !changing, !restoring, track != nil, Self.consentWrites[files.root] == nil else { return }
        cancel()
        changing = true
        let stamp = revision
        let value: SearchPermission = enabled ? (includeISRC ? .enabledWithISRC : .enabled) : .disabled
        Self.consentWrites[files.root] = Task { [weak self, files] in
            defer {
                Self.consentWrites[files.root] = nil
                self?.changing = false
                if self?.revision == stamp && enabled { self?.refreshIfPossible() }
                self?.changed?()
            }
            do {
                try await files.setPermission(value)
                guard let self, self.revision == stamp else { return }
                self.warning = nil
                self.permission = value
                if enabled && self.selection == nil {
                    self.lookupQuota = TideLookupQuota()
                    self.automatic()
                }
            } catch {
                guard let self, self.revision == stamp else { return }
                if !enabled { self.warning = .unsavedDenial }
                self.message = self.warning ?? .consentFailed
            }
        }
        if enabled { attempted = false }
        if !enabled {
            permission = .disabled
            // Install the write barrier before notifying other panels. A
            // concurrent restore can then resume offline with its edits.
            for other in Self.members.compactMap(\.desk) where other !== self && other.files.root == files.root {
                if other.restoring, other.cacheEvent == .restoring, let item = other.track {
                    other.cancel()
                    other.open(item)
                } else if other.fetching { other.cancel() }
                other.cancelRefresh()
                other.permission = .disabled
                other.changed?()
            }
        }
        changed?()
    }

    // Search sheet defaults only. Preserve the Telegram display metadata.
    var suggestedQuery: TrackQuery? {
        guard let track else { return nil }
        if let source = track.query, !source.incompleteTitle { return source }
        if let source = track.query {
            let settled = searchHints.resolve(title: source.title, artist: source.artist, duration: track.duration)
            if let catalog = settled.catalog, !catalog.incompleteTitle { return catalog }
        }
        let hints = searchHints.queries(duration: track.duration, fallbackTitle: track.query?.title)
        guard let source = track.query else {
            return hints.first ?? searchHints.manualProposal(duration: track.duration)
        }
        return hints.first(where: { source.sameLocalTitle($0) && !$0.artist.isEmpty }) ?? source
    }

    private func automatic() {
        guard !baseline.blocked, baseline.saved?.corrected != true else {
            message = .verifySelection
            return
        }
        guard permission.automated, let track else { return }
        let query = track.query ?? searchHints.queries(duration: track.duration).first
        guard query != nil || (permission == .enabledWithISRC && suggestedISRC != nil) else {
            awaitingHints = true
            message = .missingTitle
            return
        }
        start(query, manual: false, suggestionsOnly: track.query == nil, initial: true)
    }

    // The local resource can become available after the Document or the
    // initial lookup. It never interrupts playback, a picker or an edit.
    func updateHints(_ hints: TideSearchHints, for item: TideTrack) {
        guard item == track, hints != searchHints else { return }
        searchHints = hints
        resumeHints()
    }

    private func resumeHints() {
        guard awaitingHints, let track, !restoring, !fetching, !changing, permission.automated,
              !baseline.blocked, baseline.saved?.corrected != true, selection == nil, choices == nil else { return }
        let lead = track.query?.artist.isEmpty == false ? track.query?.terms.artists.first : nil
        let next = searchHints.queries(duration: track.duration, lead: lead, fallbackTitle: track.query?.title)
            .first(where: { $0 != track.query && track.query?.terms.preservesVersion($0.terms) != false })
        if permission == .enabledWithISRC && suggestedISRC != nil {
            start(track.query ?? next, manual: false, suggestionsOnly: track.query == nil)
        } else if let next {
            start(next, manual: false, suggestionsOnly: true)
        }
    }

    var suggestedISRC: String? { track == nil ? nil : searchHints.isrc }

    func manual(_ title: String?, _ artist: String?, isrc: String? = nil) {
        guard let track else { return }
        let query = TrackQuery.manual(title, artist, track.duration)
        if let isrc {
            guard isrc == suggestedISRC else { return }
            if query != nil || TideSearchHints.isMissingTitle(title) {
                start(query, manual: true, isrc: isrc, artist: artist)
                return
            }
        }
        guard let query else {
            message = .invalidTrack
            changed?()
            return
        }
        start(query, manual: true)
    }

    // Explicit entry is distinct from the embedded-code path. Invalid
    // input must not fall through to a metadata request.
    func manualRecording(_ raw: String?, title: String?, artist: String?) {
        guard let track, let code = TideEmbeddedTags.canonicalISRC(raw) else {
            message = .invalidISRC
            changed?()
            return
        }
        let query = TrackQuery.manual(title, artist, track.duration)
        guard query != nil || TideSearchHints.isMissingTitle(title) else {
            message = .invalidTitle
            changed?()
            return
        }
        start(query, manual: true, isrc: code, artist: artist, enteredCode: true)
    }

    func choose(_ index: Int) {
        guard let (options, query) = choices, options.indices.contains(index) else { return }
        choose(index, in: options, query: query)
    }

    func choose(_ index: Int, in options: [LyricHit], query: TrackQuery) {
        guard options.indices.contains(index) else { return }
        start(query, manual: true, hit: options[index])
    }

    func dismissChoices() { choices = nil }

    private func start(_ query: TrackQuery?, manual: Bool, hit: LyricHit? = nil,
                       suggestionsOnly: Bool = false, initial: Bool = false,
                       isrc: String? = nil, artist: String? = nil, enteredCode: Bool = false) {
        // An explicit new query supersedes an in-flight lookup. Never
        // replace it with an automatic request or a stale picker action.
        let permitsCode = !manual && permission == .enabledWithISRC
        guard let track, query?.duration == track.duration || (query == nil && (manual ? isrc != nil : permitsCode)), !restoring,
              !fetching || (manual && hit == nil) else { return }
        if manual { stopCompetingRefresh() }
        cancel()
        fetching = true
        message = .searching
        let stamp = revision
        var client = search
        if !manual { client.authorize = { [files] in try await files.authorizeRefresh() } }
        let quota = manual ? TideLookupQuota() : lookupQuota
        let isOriginal = query == track.query
        operation = Task { [weak self, client, files] in
            var usedHints = TideSearchHints()
            do {
                try await Task.sleep(nanoseconds: manual ? 100_000_000 : 650_000_000)
                if isOriginal || suggestionsOnly { usedHints = self?.searchHints ?? track.hints }
                let result: SearchOutcome
                if let isrc, manual {
                    guard enteredCode || self?.suggestedISRC == isrc else { throw LookupFailure.mismatch }
                    result = try await client.recording(isrc, duration: track.duration, query: query,
                                                        artist: artist, original: track.query)
                    guard enteredCode || self?.suggestedISRC == isrc else { throw LookupFailure.mismatch }
                } else if let query, let hit {
                    result = .selected(try await client.load(hit, query: query, manual: true))
                } else {
                    var byCode: SearchOutcome?
                    if permitsCode, let code = usedHints.isrc {
                        var direct = client
                        direct.authorize = {
                            try await files.authorizeRecording()
                            try await quota.take()
                        }
                        do {
                            let lead = TideSearchHints.isMissingArtist(usedHints.documentArtist)
                                ? usedHints.artist : usedHints.documentArtist
                            let options = try await direct.recording(code, duration: track.duration, query: query,
                                artist: lead, original: track.query)
                            guard self?.suggestedISRC == code else { throw LookupFailure.mismatch }
                            // The ISRC is only a hint. Incomplete tags, alternate
                            // titles and transliterations always require a tap.
                            if case let .options(rows, _) = options, let exact = rows.first,
                               !suggestionsOnly, let original = track.query, exact.matches(original) {
                                let result = try await direct.load(exact, query: original, manual: false)
                                guard self?.suggestedISRC == code else { throw LookupFailure.mismatch }
                                byCode = .selected(result)
                            } else {
                                byCode = options
                            }
                        } catch let error as LookupFailure {
                            // A missing card, wrong tag or unavailable TTML
                            // should leave ordinary metadata lookup available.
                            if query == nil || error == .offline { throw error }
                        }
                    }
                    if let byCode {
                        result = byCode
                    } else if let query {
                        result = try await client.search(query, manual: manual, hints: usedHints, quota: quota,
                                                         suggestionsOnly: suggestionsOnly)
                    } else { throw LookupFailure.missing }
                }
                guard let self, self.revision == stamp, manual || self.permission.automated else { return }
                self.fetching = false
                self.message = .none
                switch result {
                case let .selected(found):
                    self.cacheEvent = manual ? .manual : .automatic
                    self.save(found)
                case let .options(options, query): self.choices = (options, query)
                }
                self.changed?()
            } catch {
                guard let self, self.revision == stamp else { return }
                self.fetching = false
                let failure = error as? LookupFailure ?? .unavailable
                self.message = .lookup(failure)
                if initial && (failure == .missing || failure == .mismatch) {
                    self.awaitingHints = true
                    if usedHints != self.searchHints { self.resumeHints() }
                }
                self.changed?()
            }
        }
        changed?()
    }

    func adjust(_ delta: Double) {
        guard !restoring, !fetching, var value = selection, delta.isFinite else { return }
        stopCompetingRefresh()
        value.saved.shift = min(5, max(-5, value.saved.shift + delta))
        save(value)
        changed?()
    }

    private func conflict(_ snapshot: LyricFiles.Snapshot?) {
        staged = nil
        baseline = Baseline()
        baseline.saved = snapshot?.stored
        baseline.blocked = snapshot == nil || snapshot?.event == .blocked
        cacheEvent = .conflict
        cacheDurationDelta = snapshot?.durationDelta
        selection = try? snapshot?.selection.get()
        editVersion &+= 1
        message = .staleSelection
        changed?()
    }

    private func enqueue(_ track: TideTrack, _ change: @escaping @MainActor () async -> Void) {
        let url = files.root.appendingPathComponent(track.name)
        let previous = Self.writes[url]?.job
        let id = UUID()
        let job = Task {
            await previous?.value
            await change()
            if Self.writes[url]?.id == id { Self.writes[url] = nil }
        }
        Self.writes[url] = (id, job)
    }

    private func save(_ result: LyricSelection) {
        guard let track else { return }
        var found = result
        if found.saved.hit.source == .lib && (cacheEvent == .deferred || cacheEvent == .failed) {
            found.saved.hit.verifiedQuality = found.quality
        }
        found.saved.editID = UUID()
        editVersion &+= 1
        staged = nil
        selection = found
        let fresh = cacheEvent == .automatic
        let stamp = revision
        enqueue(track) { [weak self, files, baseline] in
            do {
                try await files.save(found.saved, for: track, replacing: baseline.saved, fresh: fresh)
                baseline.saved = found.saved
                baseline.blocked = false
                if let self, self.revision == stamp, self.cacheEvent == .failed {
                    self.cacheEvent = found.saved.manual ? .manual : .automatic
                    self.message = .none
                    self.changed?()
                }
            }
            catch LookupFailure.mismatch {
                let current = try? await files.snapshot(track)
                guard let self, self.revision == stamp else { return }
                self.conflict(current)
            }
            catch {
                guard let self, self.revision == stamp else { return }
                self.cacheEvent = .failed
                self.message = .saveFailed
                self.changed?()
            }
        }
    }

    func forget() {
        guard let track, let expected = staged?.saved ?? selection?.saved, !restoring, !fetching else { return }
        stopCompetingRefresh()
        cancel()
        let stamp = revision
        restoring = true
        enqueue(track) { [weak self, files, baseline] in
            do {
                try await files.forget(track, expecting: baseline.deletionTarget(expected))
                guard let self, self.revision == stamp else { return }
                self.staged = nil
                self.selection = nil
                self.baseline = Baseline()
                self.cacheEvent = .forgotten
                self.cacheDurationDelta = nil
                self.message = .removed
            } catch LookupFailure.mismatch {
                let current = try? await files.snapshot(track)
                guard let self, self.revision == stamp else { return }
                self.restoring = false
                self.conflict(current)
                return
            } catch {
                guard let self, self.revision == stamp else { return }
                self.cacheEvent = .failed
                self.message = .removalFailed
            }
            if self?.revision == stamp { self?.restoring = false; self?.changed?() }
        }
        changed?()
    }

    deinit {
        operation?.cancel()
        refresh?.cancel()
    }
}
