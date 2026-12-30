import Foundation

/// Why the device doesn't transcribe a message. It isn't sent to the server either (the user, 2026-11-24): the app keeps
/// the reason on the message for its bubble (`LocalTranscriptionFailure`).
public enum MessageServerReason: Equatable {
    /// tinyasr wrote nothing.
    case noSpeech
    /// tinylid hears a language no pack writes (its top class, `other` included).
    case otherLanguage(String)
    /// Longer than transcribing on the device is allowed for.
    case tooLong
    /// tinylid, the VAD or the pack isn't on the device, or doesn't load.
    case noModel
    /// Fetching, decoding or tinyasr failed before any text.
    case failed
}

/// One model request on the recognition worker. The library only starts a
/// download here and calls back asynchronously. A timed-out identifier must
/// not publish progress, wake or unregister the next pack request.
final class MessageModelPreparation {
    private final class Step {
        let signal = DispatchSemaphore(value: 0)
        var answer: Bool?
    }

    private let lock = NSLock()
    private var current: Step?
    private var cancelled = false

    var isCancelled: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.cancelled
    }

    func cancel() {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.cancelled else { return }
        self.cancelled = true
        self.current?.signal.signal()
    }

    func wait(timeout: Double?, callbackQueue: DispatchQueue, progress: @escaping (Double?) -> Void,
              start: (@escaping (Double) -> Void, @escaping (Bool) -> Void) -> () -> Void) -> Bool {
        let step = Step()
        self.lock.lock()
        guard !self.cancelled else {
            self.lock.unlock()
            return false
        }
        self.current = step
        self.lock.unlock()

        let deadline = timeout.map { DispatchTime.now() + $0 } ?? .distantFuture
        // Never hold the lock over a call into the library. It may answer
        // immediately, or cancellation may arrive while starting the request.
        let release = start({ [weak self, weak step] value in
            guard let self, let step else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.cancelled, self.current === step, step.answer == nil else { return }
            callbackQueue.async { progress(value) }
        }, { [weak self, weak step] answer in
            guard let self, let step else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.cancelled, self.current === step, step.answer == nil else { return }
            step.answer = answer
            step.signal.signal()
        })

        let timedOut = step.signal.wait(timeout: deadline) == .timedOut
        self.lock.lock()
        self.current = nil
        let interrupted = self.cancelled || timedOut
        let ready = !interrupted && step.answer == true
        self.lock.unlock()
        if interrupted { release() }
        callbackQueue.async { progress(nil) }
        return ready
    }
}

/// One message transcribed on the device, as the integration guide's §7.2 does it: the first 90 s cut to speech by
/// energy (`SpeechTrim`), tinylid on the first 30 s of that, then the route (sure at 0.60 → `routeFor`, unsure →
/// `routeAmong`, no verdict → the default route; never the dictation's `other` mapping, and no sibling rule), then
/// tinyasr's whole-file mode in the route's languages, the text reported as it grows. Only a language no pack writes,
/// or a step that fails, ends `.server(reason)`: not written here (and never sent to the server by the app). Runs on a
/// queue of its own; the models come from the dictation's store.
public final class MessageTranscriber {
    public struct Configuration {
        /// Seconds of the message cut to speech for tinylid.
        public var head: Double = 90.0
        /// Seconds of speech tinylid hears.
        public var languageWindow: Double = 30.0
        /// Seconds of speech a verdict needs.
        public var minimumSpeech: Double = 0.5
        /// A verdict is sure at this.
        public var sureBar: Double = 0.60
        /// The first time, how long tinylid's download is waited for before the default route is taken.
        public var identifierWait: Double = 30.0
        public var beam: UInt32 = DictationDeviceCapability.beamWidth
        /// The pack's code for a label that has several (`TinyASRLanguageCodes`: "uz": "uz-Cyrl", picked in Speech to
        /// Text); none: the model's default.
        public var preferredCodes: [String: String] = [:]
        /// The text so far is reported at most this often (seconds).
        public var updateInterval: Double = 0.5
        /// Tests: tinylid's scores for the speech, in place of the model.
        public var identify: (([Float]) -> [String: Double]?)?

        public init() {
        }
    }

    public enum Outcome: Equatable {
        /// `words`: the text's words with their times (`TranscriptionWordTimings`).
        case transcribed(language: String, text: String, words: [TinyASRWord])
        case server(MessageServerReason)
        case cancelled
    }

    /// What a message needs before a step runs: tinylid, then the route's pack (with the VAD every pack needs).
    public enum Need: Equatable {
        case languageIdentifier
        case recognizer(TinyASRPack)
    }

    /// Where a message goes (`decide`). Values only.
    public struct Route: Equatable {
        /// A pack, or nil for the server.
        public var route: SpeechRoute?
        /// Why the server, when `route` is nil.
        public var server: MessageServerReason?

        public init(route: SpeechRoute?, server: MessageServerReason?) {
            self.route = route
            self.server = server
        }
    }

    /// The guide's §8.3 route: tinylid's top class sure at `sureBar` → `routeFor`; `other` on top at `sureBar` → an
    /// unknown language; otherwise unsure → `routeAmong` (`other` under the bar too: until 2026-11-25 it was unknown at
    /// any share); no verdict (`scores` nil or empty: too little speech, no model) or `nospeech` on top → the starting
    /// route. A language no route writes, or `routeAmong` finding none → unknown (`server`: the reason).
    public static func decide(scores: [String: Double]?, speechSeconds: Double, routing: SpeechRouting, sureBar: Double) -> Route {
        guard let scores, let verdict = SpeechVerdict.judge(scores, speechSeconds: speechSeconds, confirmed: nil) else {
            let route = routing.startingRoute()
            return Route(route: route, server: route == nil ? .noModel : nil)
        }
        if verdict.language == "nospeech" {
            let route = routing.startingRoute()
            return Route(route: route, server: route == nil ? .noModel : nil)
        }
        guard verdict.probability >= sureBar else {
            let route = routing.routeAmong(scores, current: nil)
            // No route for an unsure verdict (no model of it on the device, §7.3): an unknown language, never one a listed
            // model writes by name ("Russian can't be transcribed on this phone yet" was false: the review of phase 4).
            let language = SpeechVerdict.catchAll.contains(verdict.language) || routing.hasModel(for: verdict.language) ? "other" : verdict.language
            return Route(route: route, server: route == nil ? .otherLanguage(language) : nil)
        }
        if SpeechVerdict.catchAll.contains(verdict.language) {
            // A language tinylid can't name (`other` on top, sure) is one no pack writes.
            return Route(route: nil, server: .otherLanguage(verdict.language))
        }
        let route = routing.route(for: verdict.language, current: nil, isSure: true)
        return Route(route: route, server: route == nil ? .otherLanguage(verdict.language) : nil)
    }

    /// A message's routing (the guide of 2026-11-24, §8.3): someone else's speech, so no candidates (never the keyboard's;
    /// the server's chat languages, `messages.getTranscriptionLangs`, aren't asked, as on Android) and no sibling rule.
    /// With no verdict it starts on the first downloaded model, else the first listed (`startingRoute`); an unsure
    /// verdict counts only downloaded models (`routeAmong`, §7.3: a model that isn't downloaded counts only for a
    /// candidate); a sure one may download (`route(for:)`).
    public static func routing(packs: [TinyASRPack], downloaded: Set<TinyASRPack>, qualities: [TinyASRPack: [String: Int]] = [:], fileLanguages: [TinyASRPack: [String]] = [:]) -> SpeechRouting {
        return SpeechRouting(packs: packs, downloaded: downloaded, candidates: [], systemLanguages: [], siblingRule: false, qualities: qualities, fileLanguages: fileLanguages)
    }

    private let store: DictationModelStore
    private let routing: () -> SpeechRouting
    public typealias Prepare = (Need, @escaping (Double) -> Void, @escaping (Bool) -> Void) -> () -> Void
    private let startPreparation: Prepare
    private let preparation = MessageModelPreparation()
    private let configuration: Configuration
    private let log: ((String) -> Void)?
    private let queue = DispatchQueue(label: "org.telegram.transcription", qos: .userInitiated)

    /// `routing`: the packs, those downloaded, and the default candidates (`siblingRule` false, `systemLanguages`
    /// empty). `prepare` starts the library request and returns its release handle.
    /// The recognition worker waits for completion, cancellation or the identification deadline.
    public init(store: DictationModelStore, routing: @escaping () -> SpeechRouting, prepare: @escaping Prepare, configuration: Configuration = Configuration(), log: ((String) -> Void)? = nil) {
        self.store = store
        self.routing = routing
        self.startPreparation = prepare
        self.configuration = configuration
        self.log = log
    }

    /// `downloadProgress`: 0...1 while a step's models download, then nil; `update`: the text so far, at most every
    /// `updateInterval` s; `completion` once. All on `callbackQueue`.
    public func transcribe(_ samples: [Float], callbackQueue: DispatchQueue, downloadProgress: @escaping (Double?) -> Void, update: @escaping (String) -> Void, completion: @escaping (Outcome) -> Void) {
        self.queue.async {
            let outcome = self.run(samples, callbackQueue: callbackQueue, downloadProgress: downloadProgress, update: update)
            callbackQueue.async {
                completion(outcome)
            }
        }
    }

    /// Wakes the model wait or stops between tinyasr's pieces.
    public func cancel() {
        self.preparation.cancel()
    }

    private var isCancelled: Bool {
        return self.preparation.isCancelled
    }

    // MARK: - On the queue

    private func prepare(_ need: Need, wait: Double? = nil, callbackQueue: DispatchQueue, downloadProgress: @escaping (Double?) -> Void) -> Bool {
        return self.preparation.wait(timeout: wait, callbackQueue: callbackQueue, progress: downloadProgress) { progress, completion in
            return self.startPreparation(need, progress, completion)
        }
    }

    private func run(_ samples: [Float], callbackQueue: DispatchQueue, downloadProgress: @escaping (Double?) -> Void, update: @escaping (String) -> Void) -> Outcome {
        if self.isCancelled { return .cancelled }
        guard samples.count <= MessageAudioSamples.maximumCount else { return .server(.tooLong) }
        let rate = Double(DictationAudioStore.sampleRate)
        let start = CFAbsoluteTimeGetCurrent()
        let routing = self.routing()

        // Which language: tinylid on the speech of the first 90 s, waited for at most `identifierWait` the first time.
        var scores: [String: Double]?
        let ranges = SpeechTrim.keptRanges(of: samples, prefixSamples: Int(self.configuration.head * rate), limitSamples: Int(self.configuration.languageWindow * rate))
        let speechSamples = ranges.reduce(0) { $0 + $1.count }
        let speech = Double(speechSamples) / rate
        self.log?("\(String(format: "%.1f", Double(samples.count) / rate)) s of audio, \(String(format: "%.1f", speech)) s of speech heard")
        if self.isCancelled { return .cancelled }
        if speech >= self.configuration.minimumSpeech {
            var window: [Float] = []
            window.reserveCapacity(speechSamples)
            for range in ranges {
                window += samples[range]
            }
            if let identify = self.configuration.identify {
                scores = identify(window)
            } else if self.prepare(.languageIdentifier, wait: self.configuration.identifierWait, callbackQueue: callbackQueue, downloadProgress: downloadProgress), let identifier = self.languageIdentifier() {
                scores = identifier.predict(window, exact: false)
            } else {
                self.log?("tinylid isn't here after \(String(format: "%.1f", self.configuration.identifierWait)) s or can't be had: the default route")
            }
        } else {
            self.log?("under \(self.configuration.minimumSpeech) s of speech: no verdict")
        }
        if self.isCancelled {
            return .cancelled
        }

        // The route (`decide`).
        let decision = MessageTranscriber.decide(scores: scores, speechSeconds: speech, routing: routing, sureBar: self.configuration.sureBar)
        if let scores, !scores.isEmpty {
            self.log?("language: \(MessageTranscriber.describe(scores)) → \(decision.route.map(MessageTranscriber.describe) ?? "server")")
        } else {
            self.log?("the default route: \(decision.route.map(MessageTranscriber.describe) ?? "none")")
        }
        if self.isCancelled {
            return .cancelled
        }
        let route = decision.route
        if route == nil, let server = decision.server {
            return .server(server)
        }
        guard case let .pack(pack, languages)? = route else {
            return .server(.noModel)
        }

        // tinyasr.
        guard self.prepare(.recognizer(pack), callbackQueue: callbackQueue, downloadProgress: downloadProgress) else {
            if self.isCancelled {
                return .cancelled
            }
            self.log?("\(pack.name) can't be had → server")
            return .server(.noModel)
        }
        if self.isCancelled {
            return .cancelled
        }
        guard let models = self.recognizerModels(pack) else {
            self.log?("\(pack.name) doesn't load → server")
            return .server(.noModel)
        }
        if self.isCancelled { return .cancelled }
        guard let file = TinyASRFile(models: models, samples: samples, languages: languages, beam: self.configuration.beam, preferredCodes: self.configuration.preferredCodes) else {
            self.log?("tinyasr refused \(languages.joined(separator: ",")) → server")
            return .server(.failed)
        }
        var transcript = MessageTranscript()
        var lastUpdate: CFAbsoluteTime = 0.0
        var firstText: CFAbsoluteTime?
        while !self.isCancelled, let piece = file.next() {
            if self.isCancelled {
                self.log?("cancelled after \(transcript.words.count) words")
                return .cancelled
            }
            let before = transcript.words.count
            transcript.append(piece)
            guard transcript.words.count > before else { continue }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastUpdate >= self.configuration.updateInterval {
                lastUpdate = now
                if firstText == nil {
                    firstText = now
                }
                let text = transcript.text
                callbackQueue.async {
                    update(text)
                }
            }
        }
        if self.isCancelled { return .cancelled }
        let text = transcript.text
        if text.isEmpty {
            self.log?("tinyasr wrote nothing → server")
            return .server(.noSpeech)
        }
        let language = file.language
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let firstMilliseconds = firstText.map { Int((($0 - start) * 1000.0).rounded()) } ?? 0
        self.log?("\(language) on \(pack.name): \(transcript.words.count) words, first text in \(firstMilliseconds) ms, real-time factor \(String(format: "%.3f", elapsed / (Double(samples.count) / rate))), threads \(models.threads)")
        return .transcribed(language: language, text: text, words: transcript.words)
    }

    /// The store's models, waited for here (never on the store's own queue).
    private func languageIdentifier() -> TinyLIDModel? {
        final class Box: @unchecked Sendable {
            var value: TinyLIDModel?
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        self.store.languageIdentifier { model in
            box.value = model
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    private func recognizerModels(_ pack: TinyASRPack) -> TinyASRModels? {
        final class Box: @unchecked Sendable {
            var value: TinyASRModels?
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        self.store.recognizerModels(pack) { models in
            box.value = models
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    private static func describe(_ route: SpeechRoute) -> String {
        switch route {
        case let .pack(pack, languages):
            return "route \(pack.name) [\(languages.joined(separator: ","))]"
        case let .system(language):
            return "system \(language)"
        }
    }

    /// The top classes, for the log.
    private static func describe(_ scores: [String: Double]) -> String {
        let top = scores.sorted(by: { $0.value > $1.value }).prefix(3).map { "\($0.key) \(String(format: "%.2f", $0.value))" }
        return "top \(top.joined(separator: ", "))"
    }
}
