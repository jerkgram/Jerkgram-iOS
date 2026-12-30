import Foundation

/// Message identifiers belong to one account's Postbox. A second account
/// can see the same channel post without sharing a job, result or progress.
public struct MessageTranscriptionJobKey<AccountId: Hashable, MessageId: Hashable>: Hashable {
    public let accountId: AccountId
    public let messageId: MessageId
    public let stableId: UInt32

    public init(accountId: AccountId, messageId: MessageId, stableId: UInt32) {
        self.accountId = accountId
        self.messageId = messageId
        self.stableId = stableId
    }
}

/// The app-wide queue of on-device message transcriptions
/// (`docs/superpowers/specs/2026-11-11-tinyasr-message-transcription-design.md`, flow step 5), generic over the key
/// (an account and message id in the app) so it runs in host tests without the app's types:
/// - one job at a time, in request order; a request for a key already queued or running joins it (a video message's
///   bubble has two Transcribe buttons);
/// - the job outlives whoever asked: scrolling away or leaving the chat doesn't stop it;
/// - a dictation comes first: it cancels the running job, which starts over when the dictation ends; nothing starts
///   meanwhile;
/// - a memory warning cancels the running job (its requesters hear `.cancelled`); the queue goes on.
///
/// Confined to `queue`: every method is called on it, and every callback the work makes is brought onto it.
public final class MessageTranscriptionScheduler<Key: Hashable> {
    public enum Outcome: Equatable {
        /// tinyasr produced text and passed it to the message writer.
        /// Only the subsequent Postbox update can confirm a stored result.
        case local
        /// The device could not transcribe it. The failure handler may
        /// keep an existing final. There is no server fallback.
        case failed
        case cancelled
    }

    /// Starts the work for `key` and returns its cancel. `update` and `completion` may be called on any queue.
    public typealias Work = (_ key: Key, _ update: @escaping (String) -> Void, _ completion: @escaping (MessageTranscriber.Outcome) -> Void) -> () -> Void

    private let queue: DispatchQueue
    private let work: Work
    private let preview: (Key, String) -> Void
    private let store: (Key, String, [TinyASRWord]) -> Void
    private let failed: (Key, MessageServerReason) -> Void

    private var queued: ArraySlice<Key> = []
    private final class Listeners {
        let ended: () -> Void
        var nextIndex = 0
        var callbacks: [(index: Int, notify: (Outcome) -> Void)] = []

        init(ended: @escaping () -> Void) {
            self.ended = ended
        }

        func notify(_ outcome: Outcome) {
            let callbacks = self.callbacks
            self.callbacks = []
            for callback in callbacks { callback.notify(outcome) }
        }
    }

    private var listeners: [Key: Listeners] = [:]
    public private(set) var runningKey: Key?
    private var runningCancel: (() -> Void)?
    /// Bumped for every run started or abandoned: a run's late callbacks are ignored.
    private var generation = 0
    private var isDictationActive = false

    public var queuedKeys: [Key] {
        return Array(self.queued)
    }

    /// Only a terminal outcome reaches storage. A preview belongs to the running
    /// job and must never create persistent pending work.
    public init(queue: DispatchQueue, work: @escaping Work, preview: @escaping (Key, String) -> Void, store: @escaping (Key, String, [TinyASRWord]) -> Void, failed: @escaping (Key, MessageServerReason) -> Void) {
        self.queue = queue
        self.work = work
        self.preview = preview
        self.store = store
        self.failed = failed
    }

    /// One lifetime per key. The first request owns `ended`, independently
    /// of its subscription. The returned function detaches only this listener
    /// on the scheduler queue. An old handle cannot detach a new run.
    @discardableResult
    public func request(_ key: Key, ended: @escaping () -> Void = {}, outcome: @escaping (Outcome) -> Void) -> () -> Void {
        let existing = self.listeners[key]
        let listeners = existing ?? Listeners(ended: ended)
        let index = listeners.nextIndex
        listeners.nextIndex += 1
        listeners.callbacks.append((index, outcome))
        if existing == nil {
            self.listeners[key] = listeners
            self.queued.append(key)
            self.startNext()
        }
        return { [weak listeners] in
            listeners?.callbacks.removeAll { $0.index == index }
        }
    }

    public func setDictationActive(_ active: Bool) {
        guard self.isDictationActive != active else {
            return
        }
        self.isDictationActive = active
        if active {
            if let run = self.abandonRunning() {
                // Its requesters keep waiting: it starts over after the dictation, first.
                self.queued.insert(run.key, at: self.queued.startIndex)
                run.cancel?()
            }
        } else {
            self.startNext()
        }
    }

    /// Remove the selected jobs before notifying listeners. A late callback
    /// from an abandoned generation cannot recreate an explicitly cleared result.
    public func cancel(where matches: (Key) -> Bool) {
        var removed: [Key] = []
        let cancelRunning = self.runningKey.map(matches) ?? false
        if let key = self.runningKey, cancelRunning { removed.append(key) }
        self.queued.removeAll { key in
            guard matches(key) else { return false }
            removed.append(key)
            return true
        }
        if self.queued.isEmpty { self.queued = [] }
        // Detach the entire batch before any cancellation callback can
        // synchronously request a second run for a different removed key.
        let batch = removed.compactMap { self.listeners.removeValue(forKey: $0) }
        let interrupted = cancelRunning ? self.abandonRunning() : nil
        for listeners in batch { listeners.ended() }
        interrupted?.cancel?()
        for listeners in batch { listeners.notify(.cancelled) }
        self.startNext()
    }

    public func memoryWarning() {
        if let run = self.abandonRunning() {
            let listeners = self.listeners.removeValue(forKey: run.key)
            listeners?.ended()
            run.cancel?()
            listeners?.notify(.cancelled)
        }
        self.startNext()
    }

    // MARK: - Private

    private func startNext() {
        guard self.runningKey == nil, !self.isDictationActive, !self.queued.isEmpty else {
            return
        }
        let key = self.queued.removeFirst()
        // Popping a slice does not move the remaining keys. Discard its
        // consumed storage geometrically, including when the queue drains.
        if self.queued.startIndex >= self.queued.count {
            self.queued = Array(self.queued)[...]
        }
        self.runningKey = key
        self.generation += 1
        let generation = self.generation
        let queue = self.queue
        let cancel = self.work(key, { [weak self] text in
            queue.async { [weak self] in
                guard let self, self.generation == generation, self.runningKey == key else {
                    return
                }
                self.preview(key, text)
            }
        }, { [weak self] outcome in
            queue.async { [weak self] in
                self?.finished(key, generation: generation, outcome: outcome)
            }
        })
        if self.generation == generation, self.runningKey == key {
            self.runningCancel = cancel
        } else {
            // Work may have synchronously caused cancellation or a retry
            // before returning its cancellation handle.
            cancel()
        }
    }

    private func finished(_ key: Key, generation: Int, outcome: MessageTranscriber.Outcome) {
        guard self.generation == generation, self.runningKey == key else {
            return
        }
        self.runningKey = nil
        self.runningCancel = nil
        let listeners = self.listeners.removeValue(forKey: key)
        let result: Outcome
        switch outcome {
        case let .transcribed(_, text, words):
            self.store(key, text, words)
            result = .local
        case let .server(reason):
            self.failed(key, reason)
            result = .failed
        case .cancelled:
            result = .cancelled
        }
        listeners?.ended()
        listeners?.notify(result)
        self.startNext()
    }

    /// Detach before cancellation. Work can synchronously re-enter the
    /// scheduler when cancellation clears its progress or releases a resource.
    private func abandonRunning() -> (key: Key, cancel: (() -> Void)?)? {
        guard let key = self.runningKey else {
            return nil
        }
        self.generation += 1
        self.runningKey = nil
        let cancel = self.runningCancel
        self.runningCancel = nil
        return (key, cancel)
    }

}
