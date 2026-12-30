import Foundation

/// A replay cursor is NOT an AuthorizedAccountState.State. It can only be
/// consumed by the supplemental history reader, never by live sync.
struct JerkgramBotHistoryCursor: Equatable, Codable {
    let pts: Int32
    let qts: Int32
    let date: Int32
    let seq: Int32

    var valid: Bool { min(pts, qts, date, seq) >= 0 }

    func includes(_ other: Self) -> Bool {
        pts >= other.pts && qts >= other.qts && date >= other.date && seq >= other.seq
    }

    var start: Self? {
        guard pts > 0, date > 0 else { return nil }
        return Self(pts: 1, qts: 0, date: 1, seq: 0)
    }
}

/// Keep the flat keyed Int32 layout consumed by the 203 Postbox decoder.
/// Versioned fields can be missing on the original v1 installation.
struct JerkgramBotHistoryCheckpoint: Equatable, Codable {
    typealias Cursor = JerkgramBotHistoryCursor
    enum Stop: String {
        case completed, noCandidate, tooLong, limit, deadline, clockChanged, corrupt
        case nonadvancing, rpcError, timeout, cancelled, replaced, loggedOut, softReset, interruptedState
    }
    enum Request: Equatable {
        case state
        case page(Cursor)
    }

    var schema: Int32 = 1
    let owner: Int64
    let peer: Int64
    let testing: Bool
    var generation: String = UUID().uuidString
    var started: Double?
    var deadline: Double?
    var lastWall: Double?
    var original: Cursor?
    var candidate: Cursor?
    var next: Cursor?
    var softResetRecoveryVersion: Int32? = 0
    var historyPolicyVersion: Int32? = 2
    var historyWindow: Int32? = 0
    var historyWindowStart: Cursor?
    var reservedState = false
    var reservedPages: Int32 = 0
    var committedPages: Int32 = 0
    var examined: Int32 = 0
    var inserted: Int32 = 0
    var insertedPeers: Int32 = 0
    var insertedUsers: Int32 = 0
    var insertedChats: Int32 = 0
    var deleteIdsObserved: Int32 = 0
    var skipped: Int32 = 0
    var unsupported: Int32 = 0
    var deletions: Int32 = 0
    var missingReferences: Int32 = 0
    var terminal: String?

    var stop: Stop? {
        get { terminal.flatMap(Stop.init(rawValue:)) }
        set { terminal = newValue?.rawValue }
    }

    var valid: Bool {
        let version = historyPolicyVersion ?? 1
        guard schema == 1, version == 1 || version == 2, (historyWindow ?? 0) >= 0,
              (0...1).contains(softResetRecoveryVersion ?? 0), terminal == nil || stop != nil,
              !generation.isEmpty, generation.utf8.count <= 64,
              (0...32).contains(reservedPages), (0...reservedPages).contains(committedPages),
              (0...(version == 2 ? 160000 : 20000)).contains(examined),
              (0...examined).contains(inserted), (0...examined).contains(skipped),
              (0...320000).contains(insertedPeers), (0...insertedPeers).contains(insertedUsers),
              insertedChats == insertedPeers - insertedUsers, (0...640001).contains(deleteIdsObserved),
              (0...800000).contains(unsupported), (0...320000).contains(deletions),
              (0...3200000).contains(missingReferences) else { return false }
        if reservedState {
            guard let started, let deadline, let lastWall, started.isFinite, lastWall.isFinite,
                  deadline.isFinite, deadline == started + 120, lastWall >= started else { return false }
        } else if started != nil || deadline != nil || lastWall != nil || original != nil { return false }
        if let start = historyWindowStart {
            guard version == 2, start.valid, let next, next.includes(start) else { return false }
        } else if (historyWindow ?? 0) != 0 { return false }
        guard let original else { return candidate == nil && next == nil && reservedPages == 0 }
        guard original.valid else { return false }
        guard let candidate else { return next == nil && stop == .noCandidate }
        guard candidate.valid, candidate.pts > 0, candidate.pts <= original.pts,
              let next, next.includes(candidate) else { return false }
        if version == 2 { return candidate == original.start }
        return candidate.qts == original.qts && candidate.date == original.date && candidate.seq == original.seq
    }

    /// Authorization grants a new generation. A restart can renew only the
    /// exact retained state allowed by the old policy.
    mutating func reopen(at now: Double) {
        guard valid, stop != .corrupt, stop != .loggedOut, stop != .replaced else { return }
        let recover = stop == .softReset && (softResetRecoveryVersion ?? 0) == 0 && reservedState && original == nil
            && examined == 0 && insertedPeers == 0 && deleteIdsObserved == 0
            && unsupported == 0 && deletions == 0 && missingReferences == 0
        if recover || historyPolicyVersion != 2 || (original == nil && (transient || stop == .interruptedState)) {
            self = Self(owner: owner, peer: peer, testing: testing)
            if recover { softResetRecoveryVersion = 1 }
        } else {
            _ = renew(at: now, restarting: true)
        }
    }

    private var transient: Bool { stop == .timeout || stop == .cancelled || stop == .rpcError }

    @discardableResult
    mutating func renew(at now: Double, restarting: Bool = false) -> Bool {
        guard valid, historyPolicyVersion == 2, let next, let initial = historyWindowStart ?? candidate,
              let wall = lastWall, now.isFinite, now >= wall, (historyWindow ?? 0) < Int32.max,
              (restarting && transient) || ((stop == .limit || stop == .deadline) && committedPages > 0 && next != initial)
        else { return false }
        var fresh = Self(owner: owner, peer: peer, testing: testing)
        fresh.generation = generation
        fresh.softResetRecoveryVersion = softResetRecoveryVersion
        fresh.original = original
        fresh.candidate = candidate
        fresh.next = next
        fresh.historyWindow = (historyWindow ?? 0) + 1
        fresh.historyWindowStart = next
        fresh.openWindow(at: now)
        self = fresh
        return true
    }

    private mutating func openWindow(at now: Double) {
        reservedState = true
        started = now
        lastWall = now
        deadline = now + 120
    }

    mutating func check(at now: Double) -> Bool {
        guard terminal == nil else { return false }
        guard valid, now.isFinite else { stop = .corrupt; return false }
        if let wall = lastWall, now < wall { stop = .clockChanged; return false }
        if let deadline, now >= deadline { stop = .deadline; return false }
        if reservedState { lastWall = now }
        return true
    }

    mutating func reserve(at now: Double) -> Request? {
        renew(at: now)
        guard check(at: now) else { return nil }
        guard original != nil else {
            guard !reservedState else { stop = .interruptedState; return nil }
            openWindow(at: now)
            return .state
        }
        guard let next else { stop = .corrupt; return nil }
        guard reservedPages < 32 else { stop = .limit; return nil }
        reservedPages += 1
        return .page(next)
    }

    mutating func accept(_ state: Cursor, unread: Int32, at now: Double) {
        guard check(at: now) else { return }
        guard reservedState, original == nil, state.valid, unread >= 0 else { stop = .corrupt; return }
        original = state
        candidate = state.start
        next = candidate
        historyWindowStart = candidate
        if next == nil { stop = .noCandidate }
    }

    mutating func admit(_ cursor: Cursor, final: Bool, messages: Int, users: Int, chats: Int,
                        updates: Int, encrypted: Int, at now: Double) -> Bool {
        guard check(at: now) else { return false }
        guard let next, reservedPages > committedPages else { stop = .corrupt; return false }
        guard messages <= 5000 && messages <= 160000 - Int(examined), users <= 10000, chats <= 10000 - users,
              updates <= 10000, encrypted <= 10000 else { stop = .limit; return false }
        guard cursor.includes(next), final || cursor != next else { stop = .nonadvancing; return false }
        return true
    }
}
