import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi

/// A bot checkpoint occupies the original Postbox preference. Reads require
/// the record, environment, self peer and a recognized wire version.
struct JerkgramBotHistoryOwner {
    typealias Checkpoint = JerkgramBotHistoryCheckpoint
    let record: Int64
    let peer: PeerId
    let testing: Bool

    private static let key: ValueBoxKey = {
        let key = ValueBoxKey(length: 4)
        key.setInt32(0, value: 0x4A470002)
        return key
    }()

    func authorized(_ tx: Transaction) -> Bool {
        guard let state = tx.getState() as? AuthorizedAccountState, state.peerId == peer,
              state.isTestingEnvironment == testing, let user = tx.getPeer(peer) as? TelegramUser else { return false }
        return user.botInfo != nil
    }

    private func matches(_ value: Checkpoint) -> Bool {
        value.owner == record && value.testing == testing && value.peer == peer.toInt64() && value.valid
    }

    func read(_ tx: Transaction, initialize: Bool = false) -> Checkpoint? {
        guard authorized(tx) else { return nil }
        switch tx.checkedPreferencesEntry(key: Self.key) {
        case .failed:
            return nil
        case .missing:
            return initialize ? Checkpoint(owner: record, peer: peer.toInt64(), testing: testing) : nil
        case let .entry(entry):
            guard let saved = entry.get(Checkpoint.self), matches(saved) else { return nil }
            return saved
        }
    }

    @discardableResult
    func save(_ value: Checkpoint, in tx: Transaction) -> Bool {
        guard matches(value), let entry = PreferencesEntry(value) else { return false }
        tx.setPreferencesEntry(key: Self.key, value: entry)
        return true
    }

    /// Called only when committing a new, confirmed bot login. Do not
    /// overwrite a future version or an unrelated stored owner.
    func newLogin(_ tx: Transaction) {
        guard read(tx, initialize: true) != nil else { return }
        save(Checkpoint(owner: record, peer: peer.toInt64(), testing: testing), in: tx)
    }
}

/// One bounded reader per main bot account. It uses the account network
/// without occupying the live state manager's operation queue.
final class JerkgramBotHistory {
    private typealias Checkpoint = JerkgramBotHistoryCheckpoint
    private enum Answer {
        case state(Api.updates.State)
        case page(Api.updates.Difference, JerkgramBotHistoryCursor)
    }
    private let owner: JerkgramBotHistoryOwner
    private let postbox: Postbox
    private let network: Network
    private let removed: MessagesRemovedContext
    private let queue = Queue(name: "org.jerkgram.bot.history", qos: .utility)
    private let stopped = Atomic(value: false)
    private let operation = MetaDisposable()
    private let records = MetaDisposable()
    private var active: Atomic<Bool>?
    private var timer: SwiftSignalKit.Timer?
    private var windowEnd: Double?
    private var generation: String?

    init(owner: JerkgramBotHistoryOwner, postbox: Postbox, network: Network, removed: MessagesRemovedContext) {
        self.owner = owner
        self.postbox = postbox
        self.network = network
        self.removed = removed
    }

    func start(_ manager: AccountManager<TelegramAccountManagerTypes>) {
        let record = self.owner.record
        let testing = self.owner.testing
        self.records.set((manager.accountRecords()
        |> map { view -> Bool in
            guard let current = view.records.first(where: { $0.id.int64 == record }) else { return false }
            return jerkgramBotRecordAllowed(current.attributes, testing: testing)
        }
        |> distinctUntilChanged).start(next: { [weak self] active in
            if !active { self?.cancel(.loggedOut); return }
            self?.queue.async { [weak self] in self?.reserve(after: nil) }
        }))
    }

    func cancel(_ reason: JerkgramBotHistoryCheckpoint.Stop) {
        guard !self.stopped.swap(true) else { return }
        self.records.dispose()
        self.operation.dispose()
        self.queue.async {
            self.close()
            self.mark(reason)
        }
    }

    private var uptime: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    private func close() {
        _ = self.active?.swap(false)
        self.active = nil
        self.timer?.invalidate()
        self.timer = nil
        self.operation.set(nil)
    }

    private func mark(_ reason: Checkpoint.Stop) {
        guard let generation = self.generation else { return }
        let owner = self.owner
        let _ = self.postbox.transaction { tx -> Void in
            guard var live = owner.read(tx), live.generation == generation, live.terminal == nil else { return }
            live.stop = reason
            owner.save(live, in: tx)
        }.startStandalone()
    }

    private func fail(_ reason: Checkpoint.Stop, attempt: Atomic<Bool>) {
        guard self.active === attempt else { return }
        self.close()
        self.records.dispose()
        self.mark(reason)
    }

    private func reserve(after previous: Checkpoint?) {
        guard !self.stopped.with({ $0 }), self.active == nil else { return }
        let owner = self.owner
        let stopped = self.stopped
        let attempt = Atomic(value: true)
        self.active = attempt
        let now = Date().timeIntervalSince1970
        let continuing = previous?.terminal == nil
        if let deadline = previous?.deadline, continuing {
            if self.windowEnd == nil { self.windowEnd = self.uptime + min(120, max(0, deadline - now)) }
        } else {
            self.windowEnd = self.uptime + 120
        }
        let remaining = min((self.windowEnd ?? self.uptime) - self.uptime,
                            continuing ? (previous?.deadline ?? (now + 120)) - now : 120)
        guard remaining > 0 else { self.fail(.deadline, attempt: attempt); return }
        let timer = SwiftSignalKit.Timer(timeout: min(10, remaining), repeat: false, completion: { [weak self] in
            self?.fail(remaining <= 10 ? .deadline : .timeout, attempt: attempt)
        }, queue: self.queue)
        self.timer = timer
        timer.start()

        // Persist the reservation *before* dispatch. Reading it in a second
        // transaction also handles a storage failure at the commit boundary.
        let postbox = self.postbox
        let prepared = postbox.transaction { tx -> (Checkpoint, Checkpoint.Request?)? in
            guard !stopped.with({ $0 }), attempt.with({ $0 }),
                  var live = owner.read(tx, initialize: previous == nil) else { return nil }
            let now = Date().timeIntervalSince1970
            if let previous {
                guard live == previous else { return nil }
            } else {
                live.reopen(at: now)
                guard live.terminal == nil else { return nil }
            }
            let request = live.reserve(at: now)
            guard attempt.with({ $0 }), !stopped.with({ $0 }), owner.save(live, in: tx) else { return nil }
            return (live, request)
        }
        |> mapToSignal { prepared -> Signal<(Checkpoint, Checkpoint.Request?)?, NoError> in
            guard let prepared else { return .single(nil) }
            return postbox.transaction { tx -> (Checkpoint, Checkpoint.Request?)? in
                guard !stopped.with({ $0 }), attempt.with({ $0 }), owner.read(tx) == prepared.0 else { return nil }
                return prepared
            }
        }
        |> deliverOn(self.queue)
        self.operation.set(prepared.start(next: { [weak self] result in
            guard let self, self.active === attempt, !self.stopped.with({ $0 }) else { return }
            guard let (saved, request) = result else { self.close(); self.records.dispose(); return }
            self.generation = saved.generation
            guard let request else { self.next(saved); return }
            var checked = saved
            let now = Date().timeIntervalSince1970
            guard checked.check(at: now) else { self.fail(checked.stop ?? .corrupt, attempt: attempt); return }
            if let deadline = saved.deadline {
                self.windowEnd = min(self.windowEnd ?? self.uptime + 120, self.uptime + (deadline - now))
            }
            self.fetch(request, saved: saved, attempt: attempt)
        }))
    }

    private func fetch(_ request: Checkpoint.Request, saved: Checkpoint, attempt: Atomic<Bool>) {
        let holder = MetaDisposable()
        self.operation.set(holder)
        func consume<T, E>(_ source: Signal<T, E>, answer: @escaping (T) -> Answer) {
            holder.set((source |> take(1) |> deliverOn(self.queue)).start(next: { [weak self] result in
                guard let self, self.active === attempt, !self.stopped.with({ $0 }) else { return }
                self.apply(answer(result), saved: saved, attempt: attempt)
            }, error: { [weak self] _ in
                self?.fail(.rpcError, attempt: attempt)
            }))
        }
        switch request {
        case .state:
            consume(self.network.request(Api.functions.updates.getState(), automaticFloodWait: false), answer: Answer.state)
        case let .page(cursor):
            consume(self.network.request(Api.functions.updates.getDifference(flags: 0, pts: cursor.pts, ptsLimit: nil,
                ptsTotalLimit: nil, date: cursor.date, qts: cursor.qts, qtsLimit: nil), automaticFloodWait: false),
                answer: { .page($0, cursor) })
        }
    }

    private func apply(_ answer: Answer, saved: Checkpoint, attempt: Atomic<Bool>) {
        let owner = self.owner
        let removed = self.removed
        let stopped = self.stopped
        func eligible() -> Bool { attempt.with { $0 } && !stopped.with { $0 } }
        let signal = self.postbox.transaction { tx -> Checkpoint? in
            guard eligible(), var live = owner.read(tx), live == saved else { return nil }
            let now = Date().timeIntervalSince1970
            switch answer {
            case let .state(state):
                switch state {
                case let .state(data):
                    live.accept(JerkgramBotHistoryCursor(state), unread: data.unreadCount, at: now)
                }
            case let .page(result, cursor):
                if let page = JerkgramBotHistoryPage(result, from: cursor) {
                    guard page.apply(transaction: tx, owner: owner.peer, removed: removed, checkpoint: &live,
                                     now: now, active: eligible) else { return nil }
                } else {
                    live.stop = .tooLong
                }
            }
            // Once page insertion starts its cursor must commit with it,
            // even if the account is being closed concurrently.
            return owner.save(live, in: tx) ? live : nil
        }
        |> deliverOn(self.queue)
        self.operation.set(signal.start(next: { [weak self] value in
            guard let self, self.active === attempt, !self.stopped.with({ $0 }) else { return }
            guard let value else { self.close(); self.records.dispose(); return }
            self.next(value)
        }))
    }

    private func next(_ saved: Checkpoint) {
        self.close()
        if saved.terminal != nil {
            var probe = saved
            guard probe.renew(at: Date().timeIntervalSince1970) else { self.records.dispose(); return }
            self.queue.after(1) { [weak self] in self?.reserve(after: saved) }
        } else {
            self.queue.justDispatch { [weak self] in self?.reserve(after: saved) }
        }
    }
}
