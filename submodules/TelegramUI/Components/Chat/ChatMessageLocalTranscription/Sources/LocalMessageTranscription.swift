import Foundation
import UIKit
import SwiftSignalKit
import TelegramCore
import TelegramUIPreferences
import AccountContext
import ConvertOpusToAAC
import ChatInputDictation
import ChatInputDictationEngine

func transcriptionLog(_ text: @autoclosure () -> String) {
    #if DEBUG
    NSLog("[Transcription] %@", text())
    #endif
}

/// The decoder or Speech request retains this lease until its last read.
/// Paths belonging to MediaBox are never disposed by this owner.
public final class TranscriptionAudioFile {
    private let box: EngineTempBox
    private let file: EngineTempBox.File
    public var path: String { self.file.path }

    fileprivate init(name: String) {
        let box = EngineTempBox.shared
        self.box = box
        self.file = box.tempFile(fileName: name)
    }

    deinit {
        self.box.dispose(self.file)
    }

    public static func voice(source: String) -> Signal<TranscriptionAudioFile?, NoError> {
        // The experimental Speech path only accepts a complete file.
        return convertedVoice(source: source)
        |> `catch` { _ -> Signal<TranscriptionAudioFile?, NoError> in .single(nil) }
    }

    fileprivate static func convertedVoice(source: String) -> Signal<TranscriptionAudioFile?, OpusConversionError> {
        return convertOpusToAAC(sourcePath: source, maximumDuration: LocalMessageTranscriptionGate.maximumDuration, allocateOutput: {
            let lease = TranscriptionAudioFile(name: "audio.m4a")
            return (lease.path, lease)
        })
        // A stalled header read or writer must not hold the scheduler forever.
        // Disposal cancels the writer on its own queue after any in-flight call.
        |> timeout(120.0, queue: Queue.mainQueue(), alternate: .single(nil))
        |> take(1)
    }
}

/// Voice and video messages transcribed on the device with tinyasr
/// (`docs/superpowers/specs/2026-11-11-tinyasr-message-transcription-design.md`). The queue, the language route and
/// the transcription are `ChatInputDictationEngine`'s (`MessageTranscriptionScheduler`, `MessageTranscriber`); this
/// fetches the message's file, converts a voice message's Opus, decodes, and stores the text on the message
/// (`LocalAudioTranscriptionWriter`, kept on this device). A message the device doesn't write is not sent to the server
/// (the user, 2026-11-24: with on-device transcription on, the server is never used): the reason is stored on it
/// (`failure`) and its bubble says it. App-wide and main-queue: a job outlives the node that asked for it.
public final class LocalMessageTranscription {
    public typealias JobKey = MessageTranscriptionJobKey<AccountRecordId, EngineMessage.Id>
    public typealias Outcome = MessageTranscriptionScheduler<JobKey>.Outcome

    /// A display-only snapshot. The job and interested nodes release it on
    /// cancellation. Reusing a node for another account cannot expose it.
    public struct Preview: Equatable {
        public let key: JobKey
        public let text: String

        public func textIfCurrent(context: AccountContext, messageId: EngineMessage.Id, stableId: UInt32) -> String? {
            return self.matches(context: context, messageId: messageId, stableId: stableId) ? self.text : nil
        }

        public func matches(context: AccountContext, messageId: EngineMessage.Id, stableId: UInt32) -> Bool {
            return self.key.accountId == context.account.id && self.key.messageId == messageId && self.key.stableId == stableId
        }
    }

    public static let shared = LocalMessageTranscription()

    /// Whether Transcribe on a message of `peerId`'s chat takes the on-device path: the speech settings' switch (on by
    /// default without Premium), or always in a secret chat (the guide of 2026-11-24, §8.3: never the server there, and
    /// no Transcribe where this is false), with the models, a device that runs tinyasr, and no dictation killswitch. Any
    /// queue.
    public static func isEnabled(context: AccountContext, peerId: EnginePeer.Id) -> Bool {
        return LocalMessageTranscriptionGate.isEnabled(
            setting: ChatInputDictationModels.speechSettings.transcribesLocally(isPremium: context.isPremium),
            isSecretChat: peerId.namespace == Namespaces.Peer.SecretChat,
            killswitchValue: context.getAppConfigValue(ChatInputDictationModels.killswitchKey),
            speechToTextAllows: ChatInputDictationModels.speechToTextAllows(context: context),
            modelsAvailable: ChatInputDictationModels.isAvailable,
            deviceSupported: DictationDeviceCapability.supportsTinyASR
        )
    }

    /// 0...1 while the message's job downloads a speech model (spec 2026-11-16), nil otherwise; the bubble shows
    /// "Downloading… N%" where the transcription will be.
    public func downloadProgress(for key: JobKey) -> Signal<Double?, NoError> {
        return self.downloadProgressValues.get()
        |> map { values -> Double? in
            return values[key]
        }
        |> distinctUntilChanged
    }

    /// "Downloading… N%", whole percent (`ChatInputDictationDownloadText`).
    public static func downloadText(progress: Double, format: (String) -> String) -> String {
        return ChatInputDictationDownloadText.text(progress: progress, format: format)
    }

    private let downloadProgressValues = ValuePromise<[JobKey: Double]>([:], ignoreRepeated: true)
    private var downloadProgressByMessage: [JobKey: Double] = [:]

    private func setDownloadProgress(_ key: JobKey, _ value: Double?) {
        // Whole percents: the bubble relays out on each change.
        let rounded = value.map { (min(max($0, 0.0), 1.0) * 100.0).rounded(.down) / 100.0 }
        if self.downloadProgressByMessage[key] == rounded {
            return
        }
        self.downloadProgressByMessage[key] = rounded
        self.downloadProgressValues.set(self.downloadProgressByMessage)
    }

    /// The message's local derived data key for the transcription's word times.
    static let wordTimingsKey = LocalAudioTranscriptionMetadata.wordTimingsKey
    /// The message's local derived data key for why the device didn't transcribe it.
    static let failureKey = LocalAudioTranscriptionMetadata.failureKey

    public static func isMadeOnDevice(_ message: EngineMessage) -> Bool {
        return LocalAudioTranscriptionMetadata.isMadeOnDevice(message.attributes)
    }

    /// Whether opening the message's transcription transcribes it anew because it was made the other way than the switch
    /// (or a secret chat) says now (`LocalTranscriptionWay.remakes`; the server's way needs `serverAllowed`).
    /// Main queue (`failedRemakes`).
    public static func makesAnew(_ message: EngineMessage, context: AccountContext, deviceRuns: Bool, serverAllowed: @autoclosure () -> Bool) -> Bool {
        // An Apple Speech result must not start another Apple request each
        // time the same message is reopened with the experiment still on.
        let switchSaysDevice = ChatInputDictationModels.speechSettings.transcribesLocally(isPremium: context.isPremium)
            || message.id.peerId.namespace == Namespaces.Peer.SecretChat
            || context.sharedContext.immediateExperimentalUISettings.localTranscription
        let failedBefore = LocalMessageTranscription.shared.failedRemakes[context.account.id]?[FailedRemakeId(message.id)] == message.stableId
        // Use the same gate result the caller will use to route this tap.
        return LocalTranscriptionWay.remakes(madeOnDevice: LocalMessageTranscription.isMadeOnDevice(message), switchSaysDevice: switchSaysDevice, deviceRuns: deviceRuns, fitsOnDevice: LocalMessageTranscription.fitsOnDevice(message), failedOnDeviceBefore: failedBefore, serverAllowed: serverAllowed())
    }

    /// Whether the message is short enough for the device (`LocalMessageTranscriptionGate.maximumDuration`; one of no
    /// known length is tried).
    public static func fitsOnDevice(_ message: EngineMessage) -> Bool {
        for media in message.media {
            if let file = media as? TelegramMediaFile, let duration = LocalMessageTranscription.duration(file) {
                return duration <= LocalMessageTranscriptionGate.maximumDuration
            }
        }
        return true
    }

    /// Whether the trial cooldown locks Transcribe on the message: never on the device's path
    /// (`LocalMessageTranscriptionGate.isLockedByTrialCooldown`).
    public static func isLockedByTrialCooldown(context: AccountContext, message: EngineMessage, hasText: Bool, cooldownUntil: Int32?, now: Int32) -> Bool {
        return LocalMessageTranscriptionGate.isLockedByTrialCooldown(onDevice: LocalMessageTranscription.isEnabled(context: context, peerId: message.id.peerId), hasText: hasText, cooldownUntil: cooldownUntil, now: now)
    }

    /// Whether Transcribe can act on the message: a cloud one, or any of a secret chat's.
    public static func isTranscribable(_ id: EngineMessage.Id) -> Bool {
        return LocalTranscriptionWay.isTranscribable(messageNamespace: id.namespace, isSecretChat: id.peerId.namespace == Namespaces.Peer.SecretChat)
    }

    private static func hasFinishedText(_ message: EngineMessage) -> Bool {
        for attribute in message.attributes {
            if let attribute = attribute as? AudioTranscriptionMessageAttribute {
                return !attribute.text.isEmpty && !attribute.isPending && attribute.error == nil
            }
        }
        return false
    }

    /// Debug Settings ▸ "Delete Local Transcriptions": every transcription this device made goes, with its mark, reason
    /// and word times (`deleteLocallyMadeTranscriptions`), and the launch's failed remakes are forgotten. The count of
    /// verified changes, including confirmed batches in an incomplete run. Main queue.
    public static func deleteAllMadeOnDevice(context: AccountContext) -> Signal<LocalTranscriptionCleanupResult, NoError> {
        return deferred {
            let accountId = context.account.id
            let owner = LocalMessageTranscription.shared
            guard owner.clearing.insert(accountId).inserted else { return .single(.busy) }
            owner.speechCancellation.putNext(accountId)
            owner.scheduler?.cancel(where: { $0.accountId == accountId })
            owner.failedRemakes.removeValue(forKey: accountId)
            // Keep both device routes closed across page boundaries. Stores
            // already enqueued precede the first page on the account queue.
            return context.engine.messages.deleteLocallyMadeTranscriptions()
            |> afterDisposed {
                Queue.mainQueue().async { owner.clearing.remove(accountId) }
            }
        } |> runOn(Queue.mainQueue())
    }

    private let speechCancellation = ValuePipe<AccountRecordId>()

    /// The experimental Apple recognizer belongs to its node, not the tinyasr
    /// queue. Stop it on deletion or logout too. Both its result and deletion
    /// are delivered on main, before the account's serialized Postbox writes.
    public func observingSpeech(context: AccountContext, result: Signal<String?, NoError>) -> Signal<String?, NoError> {
        return Signal<String?, NoError> { subscriber in
            let account = context.account
            guard !self.clearing.contains(account.id) else {
                subscriber.putNext(nil)
                subscriber.putCompletion()
                return EmptyDisposable
            }
            let disposables = DisposableSet()
            var finished = false
            let finish: (String?) -> Void = { value in
                guard !finished else { return }
                finished = true
                subscriber.putNext(value)
                subscriber.putCompletion()
            }
            disposables.add(self.speechCancellation.signal().start(next: { id in
                if id == account.id { finish(nil) }
            }))
            disposables.add((context.sharedContext.activeAccountContexts
            |> deliverOnMainQueue).start(next: { active in
                if !active.accounts.contains(where: { $0.0 == account.id && $0.1.account === account }) { finish(nil) }
            }))
            if !finished {
                disposables.add((result |> deliverOnMainQueue).start(next: finish, completed: { finish(nil) }))
            }
            return disposables
        }
        |> runOn(.mainQueue())
    }

    /// Why the device didn't transcribe the message, when it didn't (and its transcription is the device's); its bubble
    /// says it in place of the text.
    public static func failure(_ message: EngineMessage) -> LocalTranscriptionFailure? {
        guard LocalMessageTranscription.isMadeOnDevice(message) else {
            return nil
        }
        for attribute in message.attributes {
            if let attribute = attribute as? DerivedDataMessageAttribute {
                return attribute.data[LocalMessageTranscription.failureKey]?.get(LocalTranscriptionFailure.self)
            }
        }
        return nil
    }

    /// The word times of the message's on-device transcription; nil for a server one, or none.
    public static func wordTimings(_ message: EngineMessage) -> TranscriptionWordTimings? {
        guard LocalMessageTranscription.isMadeOnDevice(message) else {
            return nil
        }
        for attribute in message.attributes {
            if let attribute = attribute as? DerivedDataMessageAttribute {
                return attribute.data[LocalMessageTranscription.wordTimingsKey]?.get(TranscriptionWordTimings.self)
            }
        }
        return nil
    }

    private struct Job {
        // SharedAccountContext owns logged-in accounts. A dictation backlog
        // must not extend an account's lifetime after logout.
        weak var context: AccountContext?
        let reference: MessageReference
        let file: TelegramMediaFile
        let replacesOnFailure: Bool
        let writer: LocalAudioTranscriptionWriter
        let previews = ValuePromise<Preview?>(ignoreRepeated: true)
        var wordTimings: EngineCodableEntry?
    }

    // Same key as Postbox storage. Keep both namespaces and the entire
    // message id so a failure cannot suppress a different automatic remake.
    private struct FailedRemakeId: Hashable {
        let peer: Int64
        let namespace: Int32
        let id: Int32

        init(_ message: EngineMessage.Id) {
            self.peer = message.peerId.toInt64()
            self.namespace = message.namespace
            self.id = message.id
        }
    }

    private var scheduler: MessageTranscriptionScheduler<JobKey>?
    /// Only ids, never the job or its context. Evicting a failed id while
    /// the account stays active would retry the same remake on every open.
    private var failedRemakes: [AccountRecordId: [FailedRemakeId: UInt32]] = [:]
    private var clearing = Set<AccountRecordId>()
    private var jobs: [JobKey: Job] = [:]
    private var dictationDisposable: Disposable?
    private var accessDisposable: MetaDisposable?
    private var memoryWarningObserver: NSObjectProtocol?
    private lazy var decodeQueue = Queue(name: "org.telegram.transcription.decode")

    private init() {
        self.scheduler = MessageTranscriptionScheduler(queue: DispatchQueue.main, work: { [weak self] key, update, completion in
            guard let self else {
                completion(.server(.failed))
                return {}
            }
            return self.work(key, update: update, completion: completion)
        }, preview: { [weak self] key, text in
            self?.jobs[key]?.previews.set(Preview(key: key, text: text))
        }, store: { [weak self] key, text, _ in
            guard let job = self?.jobs[key] else { return }
            job.writer.store(text: text, error: nil, wordTimings: job.wordTimings)
        }, failed: { [weak self] key, reason in
            guard let job = self?.jobs[key] else {
                return
            }
            // A remake that failed leaves the other way's finished text as it was.
            guard job.replacesOnFailure else {
                transcriptionLog("\(key.messageId.id): not made anew on the device (\(reason)); the other way's text stays")
                self?.failedRemakes[key.accountId, default: [:]][FailedRemakeId(key.messageId)] = key.stableId
                return
            }
            LocalMessageTranscription.storeFailure(LocalTranscriptionFailure(reason: reason), writer: job.writer)
        })
    }

    private func beginObserving() {
        // A dictation comes first: it cancels a running message job, which starts over when it ends.
        self.dictationDisposable = (ChatInputDictationModels.dictationActivity.get()
        |> deliverOnMainQueue).startStrict(next: { [weak self] active in
            guard let self else { return }
            let interrupted = active ? self.scheduler?.runningKey : nil
            self.scheduler?.setDictationActive(active)
            if let interrupted { self.jobs[interrupted]?.previews.set(nil) }
        })
        self.memoryWarningObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main, using: { [weak self] _ in
            transcriptionLog("memory warning: the running transcription is cancelled")
            self?.scheduler?.memoryWarning()
        })
    }

    /// The speech switch is shared. Changing the primary account alone
    /// keeps admitted jobs in other logged-in accounts independent.
    private func observeAccess(context: AccountContext) {
        let access = MetaDisposable()
        self.accessDisposable = access
        let settings = context.sharedContext.accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.speechRecognitionSettings])
        |> map { data -> SpeechRecognitionSettings in
            data.entries[ApplicationSpecificSharedDataKeys.speechRecognitionSettings]?.get(SpeechRecognitionSettings.self) ?? .defaultSettings
        }
        |> distinctUntilChanged
        access.set((combineLatest(context.sharedContext.activeAccountContexts, settings)
        |> deliverOnMainQueue).startStrict(next: { [weak self, weak access] active, settings in
            guard let self, let access, self.accessDisposable === access else { return }
            // No observer while idle. The first active list of the next
            // batch also drops accounts removed between batches.
            if !self.failedRemakes.isEmpty {
                self.failedRemakes = self.failedRemakes.filter { id, _ in
                    active.accounts.contains(where: { $0.0 == id })
                }
            }
            self.scheduler?.cancel(where: { key in
                guard let context = self.jobs[key]?.context, active.accounts.contains(where: { $0.0 == key.accountId && $0.1.account === context.account }) else {
                    return true
                }
                return key.messageId.peerId.namespace != Namespaces.Peer.SecretChat && !settings.transcribesLocally(isPremium: context.isPremium)
            })
        }))
    }

    /// Starts or joins the on-device transcription of a voice or video
    /// message. Outcomes describe recognition. The rendered text comes
    /// from Postbox, whose queued write may skip a stale result. Disposing
    /// of the signal doesn't stop the job or send it to the server.
    public func transcribe(context: AccountContext, message: EngineMessage, preview: @escaping (Preview?) -> Void) -> Signal<Outcome, NoError> {
        return Signal { [weak self] subscriber in
            guard let self, !self.clearing.contains(context.account.id), let scheduler = self.scheduler,
                  Self.isEnabled(context: context, peerId: message.id.peerId) else {
                subscriber.putNext(.cancelled)
                subscriber.putCompletion()
                return EmptyDisposable
            }
            guard let file = message.media.first(where: { $0 is TelegramMediaFile }) as? TelegramMediaFile else {
                transcriptionLog("\(message.id.id): no file: not transcribed (the server isn't used)")
                LocalMessageTranscription.storeFailure(.failed, writer: context.engine.messages.localAudioTranscriptionWriter(for: message))
                subscriber.putNext(.failed)
                subscriber.putCompletion()
                return EmptyDisposable
            }
            transcriptionLog("\(message.id.id): \(file.isInstantVideo ? "video" : "voice") message, \(LocalMessageTranscription.duration(file).map { String(format: "%.0f s", $0) } ?? "duration unknown"), on the device")
            let key = JobKey(accountId: context.account.id, messageId: message.id, stableId: message.stableId)
            let startsJob = self.jobs[key] == nil
            let wasIdle = self.jobs.isEmpty
            if startsJob {
                // A queued job needs the fetch reference, not the entire message,
                // its associated messages, peer map and other media.
                self.jobs[key] = Job(
                    context: context, reference: MessageReference(message._asMessage()), file: file,
                    replacesOnFailure: LocalTranscriptionWay.failureReplaces(hasFinishedText: Self.hasFinishedText(message), madeOnDevice: Self.isMadeOnDevice(message)),
                    writer: context.engine.messages.localAudioTranscriptionWriter(for: message)
                )
                if wasIdle {
                    // ValuePromise supplies the current dictation state
                    // synchronously, before the first job may start.
                    self.beginObserving()
                    ChatInputDictationModels.holdModels()
                }
            }
            let previews = self.jobs[key]?.previews
            let detach = scheduler.request(key, ended: { [weak self] in
                self?.ended(key)
            }, outcome: { outcome in
                subscriber.putNext(outcome)
                subscriber.putCompletion()
            })
            if wasIdle, self.jobs[key] != nil {
                self.observeAccess(context: context)
            }
            // runOn schedules admission, but disposal can arrive on any queue.
            let previewDisposable = previews?.get().start(next: preview)
            return ActionDisposable {
                previewDisposable?.dispose()
                Queue.mainQueue().async(detach)
            }
        }
        |> runOn(Queue.mainQueue())
    }

    // MARK: - Main queue

    private func ended(_ key: JobKey) {
        self.jobs.removeValue(forKey: key)
        if self.jobs.isEmpty {
            self.dictationDisposable?.dispose()
            self.dictationDisposable = nil
            self.accessDisposable?.dispose()
            self.accessDisposable = nil
            if let observer = self.memoryWarningObserver {
                NotificationCenter.default.removeObserver(observer)
                self.memoryWarningObserver = nil
            }
            ChatInputDictationModels.releaseModelsWhenIdle()
        }
    }

    /// Keeps why the device didn't transcribe the message, then ends its transcription with the error its bubble shows
    /// (`failure` says which): too long, or anything else.
    private static func storeFailure(_ failure: LocalTranscriptionFailure, writer: LocalAudioTranscriptionWriter) {
        writer.store(text: "", error: failure == .tooLong ? .tooLong : .generic, failure: EngineCodableEntry(failure))
    }

    private static func encodedWordTimings(_ outcome: MessageTranscriber.Outcome) -> EngineCodableEntry? {
        guard case let .transcribed(_, _, words) = outcome, !words.isEmpty else { return nil }
        return EngineCodableEntry(TranscriptionWordTimings(words: words))
    }

    /// Fetches, converts and decodes the message's audio, then transcribes it; returns the cancel.
    private func work(_ key: JobKey, update: @escaping (String) -> Void, completion: @escaping (MessageTranscriber.Outcome) -> Void) -> () -> Void {
        guard let job = self.jobs[key], let context = job.context, Self.isEnabled(context: context, peerId: key.messageId.peerId) else {
            completion(.cancelled)
            return {}
        }
        let id = key.messageId
        if let duration = LocalMessageTranscription.duration(job.file), duration > LocalMessageTranscriptionGate.maximumDuration {
            transcriptionLog("\(id.id): \(duration) s, longer than \(Int(LocalMessageTranscriptionGate.maximumDuration)) s: too long")
            completion(.server(.tooLong))
            return {}
        }

        /// Main queue only. The download and decoding are disposed of however the run ends: `startStrict` traps on a
        /// disposable that goes away undisposed, and the scheduler drops the cancel of a run that finished.
        final class Run {
            var isDone = false
            let cancelled = Atomic(value: false)
            // A synchronous error may finish before startStrict returns.
            // DisposableSet also disposes members added after termination.
            let disposables = DisposableSet()
        }
        let run = Run()
        let setProgress: (Double?) -> Void = { [weak self] value in
            self?.setDownloadProgress(key, value)
        }
        let finish: (MessageTranscriber.Outcome) -> Void = { outcome in
            Queue.mainQueue().async {
                guard !run.isDone else {
                    return
                }
                run.isDone = true
                _ = run.cancelled.swap(true)
                setProgress(nil)
                run.disposables.dispose()
                completion(Self.isEnabled(context: context, peerId: id.peerId) ? outcome : .cancelled)
            }
        }
        let transcriber = ChatInputDictationModels.makeMessageTranscriber(context: context, log: { line in
            transcriptionLog("\(id.id): \(line)")
        })

        let file = job.file
        let fetch = context.engine.resources.fetch(reference: FileMediaReference.message(message: job.reference, media: file).resourceReference(file.resource), userLocation: .peer(id.peerId), userContentType: MediaResourceUserContentType(file: file))
        run.disposables.add(fetch.startStrict(error: { _ in
            transcriptionLog("\(id.id): the download failed")
            finish(.server(.failed))
        }))
        guard !run.isDone else { return {} }

        let decodeQueue = self.decodeQueue
        #if DEBUG
        let start = CFAbsoluteTimeGetCurrent()
        #endif
        let isCancelled: () -> Bool = { run.cancelled.with { $0 } }
        let source: Signal<EngineMediaResource.ResourceData?, NoError> = context.engine.resources.data(resource: EngineMediaResource(file.resource))
        |> filter { $0.isComplete }
        |> take(1)
        |> map { Optional($0) }
        |> timeout(120.0, queue: Queue.mainQueue(), alternate: .single(nil))
        let samples = source
        |> mapToSignal { data -> Signal<MessageAudioDecoder.Outcome, NoError> in
            guard let data else { return .single(.failed) }
            if file.isVoice {
                // SoftwareAudioSource already opens a MediaBoxFileCursor.
                return TranscriptionAudioFile.convertedVoice(source: data.storagePath)
                |> deliverOn(decodeQueue)
                |> map { lease -> MessageAudioDecoder.Outcome in
                    guard let lease else { return .failed }
                    return withExtendedLifetime(lease) {
                        MessageAudioDecoder.decode(url: URL(fileURLWithPath: lease.path), isCancelled: isCancelled)
                    }
                }
                |> `catch` { error -> Signal<MessageAudioDecoder.Outcome, NoError> in
                    switch error {
                    case .tooLong: return .single(.tooLong)
                    }
                }
            }
            // AVAudioFile needs plaintext and an extension. Keep the native
            // lease alive through the last read, including cancellation.
            return deferred { () -> Signal<MessageAudioDecoder.Outcome, NoError> in
                guard !isCancelled() else { return .single(.cancelled) }
                guard let lease = data.lease(fileName: "video.mp4") else { return .single(.failed) }
                return .single(withExtendedLifetime(lease) {
                    MessageAudioDecoder.decode(url: lease.url, isCancelled: isCancelled)
                })
            }
            |> runOn(decodeQueue)
        }
        run.disposables.add((samples
        |> deliverOnMainQueue).startStrict(next: { [weak self] outcome in
            guard !run.isDone else {
                return
            }
            guard Self.isEnabled(context: context, peerId: id.peerId) else {
                finish(.cancelled)
                return
            }
            let samples: [Float]
            switch outcome {
            case let .decoded(value):
                samples = value
            case .cancelled:
                finish(.cancelled)
                return
            case .tooLong:
                finish(.server(.tooLong))
                return
            case .failed:
                transcriptionLog("\(id.id): no audio (download, conversion or decoding)")
                finish(.server(.failed))
                return
            }
            #if DEBUG
            transcriptionLog("\(id.id): audio ready in \(Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())) ms, \(samples.count) samples")
            #endif
            transcriber.transcribe(samples, callbackQueue: DispatchQueue.main, downloadProgress: { value in
                if !run.isDone {
                    setProgress(value)
                }
            }, update: { text in
                if !run.isDone {
                    update(text)
                }
            }, completion: { outcome in
                // Prepare the arrays and encode them off both main and the
                // shared Postbox queue. Only the current run may hand them
                // to the scheduler. Cancellation still wins during encoding.
                decodeQueue.async {
                    guard !isCancelled() else { return }
                    let timings = Self.encodedWordTimings(outcome)
                    Queue.mainQueue().async {
                        guard !run.isDone else { return }
                        self?.jobs[key]?.wordTimings = timings
                        finish(outcome)
                    }
                }
            })
        }))

        return {
            run.isDone = true
            _ = run.cancelled.swap(true)
            run.disposables.dispose()
            transcriber.cancel()
            setProgress(nil)
        }
    }

    private static func duration(_ file: TelegramMediaFile) -> Double? {
        for attribute in file.attributes {
            switch attribute {
            case let .Audio(_, duration, _, _, _):
                return Double(duration)
            case let .Video(duration, _, _, _, _, _):
                return duration
            default:
                break
            }
        }
        return nil
    }
}
