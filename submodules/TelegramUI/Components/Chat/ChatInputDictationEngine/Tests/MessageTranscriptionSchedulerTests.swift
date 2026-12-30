import Foundation
import XCTest
@testable import ChatInputDictationEngine
#if !TRANSCRIPTION_HOST && canImport(AVFoundation)
import AVFoundation
#endif

/// The one-at-a-time queue of message transcriptions, with a fake work the test finishes by hand.
final class MessageTranscriptionSchedulerTests: XCTestCase {
    private final class Fake {
        var started: [String] = []
        var cancelled: [String] = []
        var updates: [String: (String) -> Void] = [:]
        var completions: [String: (MessageTranscriber.Outcome) -> Void] = [:]
        var previews: [(String, String)] = []
        var stored: [(String, String)] = []
        var storedWords: [[TinyASRWord]] = []
        var failures: [(String, MessageServerReason)] = []
    }

    private let queue = DispatchQueue(label: "MessageTranscriptionSchedulerTests")
    private let fake = Fake()

    private func makeScheduler() -> MessageTranscriptionScheduler<String> {
        let fake = self.fake
        return MessageTranscriptionScheduler<String>(queue: self.queue, work: { key, update, completion in
            fake.started.append(key)
            fake.updates[key] = update
            fake.completions[key] = completion
            return {
                fake.cancelled.append(key)
            }
        }, preview: { key, text in
            fake.previews.append((key, text))
        }, store: { key, text, words in
            fake.stored.append((key, text))
            fake.storedWords.append(words)
        }, failed: { key, reason in
            fake.failures.append((key, reason))
        })
    }

    /// Lets the scheduler's hops onto its queue run.
    private func drain() {
        self.queue.sync {
        }
    }

    #if !TRANSCRIPTION_HOST && canImport(AVFoundation)
    func testDecodingCanStopBetweenReadsWithoutARecognitionModel() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
            buffer.frameLength = 48000
            let channel = try XCTUnwrap(buffer.floatChannelData).pointee
            for index in 0 ..< 48000 { channel[index] = Float(sin(Double(index) / 20) * 0.1) }
            for _ in 0 ..< 4 { try file.write(from: buffer) }
        }
        var checks = 0
        let result = MessageAudioDecoder.decode(url: url, isCancelled: {
            checks += 1
            return checks >= 5
        })
        guard case .cancelled = result else { return XCTFail("Cancelled during conversion") }
        let decoded = try XCTUnwrap(MessageAudioDecoder.decode(url: url))
        XCTAssertEqual(Double(decoded.count), 64000.0, accuracy: 100.0)
    }
    #endif

    func testExpiredIdentifierCannotSignalOrHideTheNextModelRequest() {
        let wait = MessageModelPreparation()
        var oldAnswer: ((Bool) -> Void)?
        var oldProgress: ((Double) -> Void)?
        var released: [String] = []
        var values: [Double?] = []
        let progress: (Double?) -> Void = { values.append($0) }
        XCTAssertFalse(wait.wait(timeout: 0, callbackQueue: queue, progress: progress) { update, completion in
            oldProgress = update
            oldAnswer = completion
            return { released.append("identifier") }
        })
        XCTAssertFalse(wait.wait(timeout: 1, callbackQueue: queue, progress: progress) { update, _ in
            oldProgress?(0.9)
            oldAnswer?(true)
            update(0.3)
            wait.cancel()
            wait.cancel()
            return { released.append("pack") }
        })
        XCTAssertFalse(wait.wait(timeout: 1, callbackQueue: queue, progress: progress) { _, _ in
            XCTFail("Already cancelled")
            return {}
        })
        drain()
        XCTAssertEqual(released, ["identifier", "pack"])
        XCTAssertEqual(values, [nil, 0.3, nil])
    }

    func testSynchronousCompletionWinsOnlyOnceAndEndsProgress() {
        let wait = MessageModelPreparation()
        var values: [Double?] = []
        XCTAssertTrue(wait.wait(timeout: nil, callbackQueue: queue, progress: { values.append($0) }) { update, completion in
            update(0.4)
            completion(true)
            update(0.8)
            completion(false)
            return { XCTFail("Finished request") }
        })
        drain()
        XCTAssertEqual(values, [0.4, nil])
    }

    func testCommittedPiecesKeepSpacesAndJoinedWordsAcrossBoundaries() {
        var transcript = MessageTranscript()
        var all: [TinyASRWord] = []
        for (text, joins) in [("Дом", false), ("", false), ("ик", true), ("क", false), ("ि", true), ("🌲", true), ("лес", false)] {
            let word = TinyASRWord(text: text, start: 1.0, end: 1.5, joinsPrevious: joins)
            if !text.isEmpty { all.append(word) }
            transcript.append([word])
            XCTAssertEqual(transcript.words, all)
            XCTAssertEqual(transcript.text, TinyASRWord.joinedText(all))
        }
        XCTAssertEqual(transcript.text, "Домик कि🌲 лес")
    }

    func testAudioBudgetUsesActualOutputWhenReportedLengthIsWrong() throws {
        XCTAssertNil(MessageAudioSamples(frames: 1, rate: .nan, tail: 1))
        XCTAssertNil(MessageAudioSamples(frames: 1, rate: .infinity, tail: 1))
        XCTAssertNil(MessageAudioSamples(frames: 1, rate: 0, tail: 1))
        let oversized = try XCTUnwrap(MessageAudioSamples(frames: .max, rate: 1, tail: 1024))
        XCTAssertLessThan(oversized.values.capacity, 4096)
        var samples = try XCTUnwrap(MessageAudioSamples(frames: -1, rate: 48000, tail: 1))
        let second = [Float](repeating: 0, count: 16000)
        try second.withUnsafeBufferPointer { buffer in
            for _ in 0 ..< 1200 { XCTAssertTrue(samples.append(buffer)) }
            let first = UnsafeBufferPointer(start: try XCTUnwrap(buffer.baseAddress), count: 1)
            XCTAssertFalse(samples.append(first))
            XCTAssertEqual(samples.values.count, 19200000)
        }
        #if !TRANSCRIPTION_HOST && canImport(AVFoundation)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard case .cancelled = MessageAudioDecoder.decode(url: url, isCancelled: { true }) else {
            return XCTFail("Cancellation must precede file I/O")
        }
        #endif
    }

    func testEqualMessageIdsJoinOnlyWithinOneAccount() {
        typealias Key = MessageTranscriptionJobKey<Int64, String>
        let first = Key(accountId: 7, messageId: "channel:101", stableId: 1)
        let second = Key(accountId: 8, messageId: first.messageId, stableId: 1)
        let replacement = Key(accountId: 7, messageId: first.messageId, stableId: 2)
        var started: [Key] = []
        var stored: [Key: String] = [:]
        var completions: [Key: (MessageTranscriber.Outcome) -> Void] = [:]
        var notified: [Key] = []
        let scheduler = MessageTranscriptionScheduler<Key>(queue: self.queue, work: { key, _, completed in
            started.append(key)
            completions[key] = completed
            return {}
        }, preview: { _, _ in XCTFail() }, store: { key, text, _ in
            stored[key] = text
        }, failed: { _, _ in
            XCTFail("unexpected failure")
        })
        self.queue.sync {
            for key in [first, second, first, replacement] {
                scheduler.request(key, outcome: { _ in notified.append(key) })
            }
            XCTAssertEqual(started, [first])
            XCTAssertEqual(scheduler.queuedKeys, [second, replacement])
            completions[first]?(.transcribed(language: "en", text: "one", words: []))
        }
        self.queue.sync {
            XCTAssertEqual(started, [first, second])
            XCTAssertEqual(stored, [first: "one"])
            XCTAssertEqual(notified, [first, first])
            completions[first]?(.transcribed(language: "en", text: "late", words: []))
            completions[second]?(.transcribed(language: "en", text: "two", words: []))
        }
        self.queue.sync {
            XCTAssertEqual(stored, [first: "one", second: "two"])
            XCTAssertEqual(notified, [first, first, second])
            XCTAssertEqual(scheduler.runningKey, replacement)
            completions[replacement]?(.transcribed(language: "en", text: "new", words: []))
        }
        self.queue.sync {
            XCTAssertEqual(stored[replacement], "new")
            XCTAssertEqual(notified, [first, first, second, replacement])
            XCTAssertNil(scheduler.runningKey)
        }
    }

    func testJobsRunOneAtATimeInOrder() {
        let scheduler = self.makeScheduler()
        var outcomes: [String: MessageTranscriptionScheduler<String>.Outcome] = [:]
        self.queue.sync {
            scheduler.request("a", outcome: { outcomes["a"] = $0 })
            scheduler.request("b", outcome: { outcomes["b"] = $0 })
        }
        XCTAssertEqual(self.queue.sync { scheduler.runningKey }, "a")
        XCTAssertEqual(self.queue.sync { scheduler.queuedKeys }, ["b"])
        XCTAssertEqual(self.fake.started, ["a"])
        self.fake.completions["a"]?(.transcribed(language: "ru", text: "привет", words: []))
        self.drain()
        XCTAssertEqual(self.queue.sync { scheduler.runningKey }, "b")
        XCTAssertEqual(self.fake.started, ["a", "b"])
        XCTAssertEqual(self.queue.sync { outcomes["a"] }, .local)
    }

    /// A video message's bubble has two nodes with a Transcribe button each: both asking runs one job.
    func testASecondRequestJoinsTheRunningJob() {
        let scheduler = self.makeScheduler()
        var outcomes: [MessageTranscriptionScheduler<String>.Outcome] = []
        self.queue.sync {
            scheduler.request("a", outcome: { outcomes.append($0) })
            scheduler.request("a", outcome: { outcomes.append($0) })
        }
        XCTAssertEqual(self.fake.started, ["a"])
        self.fake.completions["a"]?(.transcribed(language: "en", text: "hello", words: []))
        self.drain()
        XCTAssertEqual(self.queue.sync { outcomes }, [.local, .local])
        XCTAssertEqual(self.fake.started, ["a"])
    }

    #if !R4_BEFORE
    func testLeavingEveryNodeReleasesItsCaptureAndKeepsOneJobUntilTerminal() {
        final class Node {}
        let scheduler = self.makeScheduler()
        var ended = 0
        var staleDetach: (() -> Void)?
        self.queue.sync {
            scheduler.setDictationActive(true)
            for _ in 0 ..< 10000 {
                weak var observed: Node?
                do {
                    let node = Node()
                    observed = node
                    let detach = scheduler.request("a", ended: { ended += 1 }) { [node] _ in
                        XCTFail("Detached node received a callback: \(node)")
                    }
                    detach()
                    detach()
                    staleDetach = detach
                }
                XCTAssertNil(observed)
            }
            XCTAssertEqual(ended, 0)
            XCTAssertEqual(scheduler.queuedKeys, ["a"])
            scheduler.setDictationActive(false)
            scheduler.setDictationActive(true)
            scheduler.setDictationActive(false)
            self.fake.completions["a"]?(.transcribed(language: "en", text: "done", words: []))
        }
        self.drain()
        XCTAssertEqual(self.fake.stored.map(\.1), ["done"])
        XCTAssertEqual(ended, 1)
        self.queue.sync {
            var notified = 0
            scheduler.request("a", ended: { ended += 1 }) { outcome in
                XCTAssertEqual(outcome, .cancelled)
                XCTAssertEqual(ended, 2)
                notified += 1
            }
            staleDetach?()
            scheduler.memoryWarning()
            XCTAssertEqual(notified, 1)
        }
    }

    func testDetachedOwnerAndJoinedListenerHaveIndependentLifetimesOnBatchCancel() {
        let scheduler = self.makeScheduler()
        var ended: [String] = []
        var notified: [String] = []
        self.queue.sync {
            for key in ["a", "b"] {
                let detach = scheduler.request(key, ended: { ended.append(key) }) { _ in XCTFail("Detached") }
                scheduler.request(key, ended: { XCTFail("A join cannot own the job") }) { result in
                    XCTAssertEqual(ended, ["a", "b"])
                    XCTAssertEqual(result, .cancelled)
                    notified.append(key)
                    if key == "a" {
                        scheduler.request("b") { _ in notified.append("retry") }
                    }
                }
                detach()
            }
            scheduler.cancel(where: { _ in true })
            XCTAssertEqual(notified, ["a", "b"])
            XCTAssertEqual(scheduler.runningKey, "b")
            scheduler.memoryWarning()
            XCTAssertEqual(notified, ["a", "b", "retry"])
        }
    }

    func testSynchronousCancelReentrySeesOnlyNewJobOwner() {
        var scheduler: MessageTranscriptionScheduler<String>!
        var ended = 0
        var runs = 0
        scheduler = MessageTranscriptionScheduler(queue: queue, work: { key, _, _ in
            runs += 1
            guard runs == 1 else { return {} }
            return {
                XCTAssertEqual(ended, 1)
                scheduler.request(key, ended: { ended += 1 }) { _ in }
            }
        }, preview: { _, _ in XCTFail() }, store: { _, _, _ in XCTFail() }, failed: { _, _ in XCTFail() })
        queue.sync {
            scheduler.request("a", ended: { ended += 1 }) { _ in }
            scheduler.cancel(where: { _ in true })
            XCTAssertEqual(runs, 2)
            XCTAssertEqual(scheduler.runningKey, "a")
            scheduler.memoryWarning()
            XCTAssertEqual(ended, 2)
            scheduler = nil
        }
    }
    #endif

    func testPreviewNeverReachesTheWriterAndOnlyTheFinalHasWords() {
        let scheduler = self.makeScheduler()
        self.queue.sync { () -> Void in
            scheduler.request("a", outcome: { _ in })
        }
        self.fake.updates["a"]?("x")
        self.drain()
        self.fake.completions["a"]?(.transcribed(language: "en", text: "x y", words: [TinyASRWord(text: "x", start: 0.0, end: 0.2), TinyASRWord(text: "y", start: 0.3, end: 0.5)]))
        self.drain()
        XCTAssertEqual(self.fake.previews.map { "\($0.0) \($0.1)" }, ["a x"])
        XCTAssertEqual(self.fake.stored.map { "\($0.0) \($0.1)" }, ["a x y"])
        XCTAssertEqual(self.fake.storedWords.map(\.count), [2])
    }

    /// With on-device transcription on, the server is never used (the user, 2026-11-24): a message the device can't
    /// write fails with its reason, which the app stores on the message for the bubble to show, and nothing is sent.
    func testAMessageTheDeviceCantWriteFailsWithItsReason() {
        let scheduler = self.makeScheduler()
        var outcome: MessageTranscriptionScheduler<String>.Outcome?
        self.queue.sync { () -> Void in
            scheduler.request("a", outcome: { outcome = $0 })
        }
        self.fake.completions["a"]?(.server(.otherLanguage("de")))
        self.drain()
        XCTAssertEqual(self.fake.failures.map(\.0), ["a"])
        XCTAssertEqual(self.fake.failures.map(\.1), [.otherLanguage("de")])
        XCTAssertEqual(self.queue.sync { outcome }, .failed)
        XCTAssertTrue(self.fake.stored.isEmpty)
    }

    /// The next job starts after a failed one.
    func testTheQueueGoesOnAfterAFailure() {
        let scheduler = self.makeScheduler()
        self.queue.sync {
            scheduler.request("a", outcome: { _ in })
            scheduler.request("b", outcome: { _ in })
        }
        self.fake.completions["a"]?(.server(.tooLong))
        self.drain()
        XCTAssertEqual(self.fake.started, ["a", "b"])
        XCTAssertEqual(self.fake.failures.map(\.1), [.tooLong])
    }

    func testADictationCancelsAndLaterRestartsTheRunningJob() {
        let scheduler = self.makeScheduler()
        var outcome: MessageTranscriptionScheduler<String>.Outcome?
        self.queue.sync {
            scheduler.request("a", outcome: { outcome = $0 })
            scheduler.setDictationActive(true)
        }
        XCTAssertEqual(self.fake.cancelled, ["a"])
        XCTAssertNil(self.queue.sync { scheduler.runningKey })
        XCTAssertNil(self.queue.sync { outcome }, "the requester still waits")
        self.queue.sync {
            scheduler.setDictationActive(false)
        }
        XCTAssertEqual(self.fake.started, ["a", "a"])
        self.fake.completions["a"]?(.transcribed(language: "ru", text: "да", words: []))
        self.drain()
        XCTAssertEqual(self.queue.sync { outcome }, .local)
    }

    func testNothingStartsDuringADictation() {
        let scheduler = self.makeScheduler()
        self.queue.sync {
            scheduler.setDictationActive(true)
            scheduler.request("a", outcome: { _ in })
        }
        XCTAssertEqual(self.fake.started, [])
        self.queue.sync {
            scheduler.setDictationActive(false)
        }
        XCTAssertEqual(self.fake.started, ["a"])
    }

    func testCancellationAfterPreviewOrWhilePreviewIsQueuedNeverStoresWork() {
        for delivered in [false, true] {
            for reason in ["memory", "access", "dictation"] {
                let scheduler = self.makeScheduler()
                let key = reason + String(delivered)
                var outcomes: [MessageTranscriptionScheduler<String>.Outcome] = []
                self.queue.sync {
                    scheduler.request(key) { outcomes.append($0) }
                    if delivered { self.fake.updates[key]?("visible") }
                }
                self.queue.sync {
                    if !delivered { self.fake.updates[key]?("queued") }
                    let late = self.fake.completions[key]
                    switch reason {
                    case "memory": scheduler.memoryWarning()
                    case "access": scheduler.cancel(where: { _ in true })
                    default:
                        scheduler.setDictationActive(true)
                        scheduler.setDictationActive(false)
                        scheduler.memoryWarning()
                    }
                    late?(.transcribed(language: "en", text: "orphan", words: []))
                }
                self.drain()
                XCTAssertEqual(outcomes, [.cancelled])
                XCTAssertEqual(self.fake.previews.filter { $0.0 == key }.map(\.1), delivered ? ["visible"] : [])
                XCTAssertTrue(self.fake.stored.isEmpty)
                XCTAssertTrue(self.fake.failures.isEmpty)
            }
        }
    }

    func testAMemoryWarningCancelsAndMovesOn() {
        let scheduler = self.makeScheduler()
        var outcomes: [String: MessageTranscriptionScheduler<String>.Outcome] = [:]
        self.queue.sync {
            scheduler.request("a", outcome: { outcomes["a"] = $0 })
            scheduler.request("b", outcome: { outcomes["b"] = $0 })
            scheduler.memoryWarning()
        }
        XCTAssertEqual(self.fake.cancelled, ["a"])
        XCTAssertEqual(self.queue.sync { outcomes["a"] }, .cancelled)
        XCTAssertEqual(self.queue.sync { scheduler.runningKey }, "b")
    }

    func testLateCallbacksOfACancelledRunAreIgnored() {
        let scheduler = self.makeScheduler()
        self.queue.sync { () -> Void in
            scheduler.request("a", outcome: { _ in })
        }
        let oldUpdate = self.fake.updates["a"]
        let oldCompletion = self.fake.completions["a"]
        self.queue.sync {
            scheduler.setDictationActive(true)
        }
        oldUpdate?("late")
        oldCompletion?(.cancelled)
        self.drain()
        XCTAssertTrue(self.fake.stored.isEmpty)
        XCTAssertTrue(self.fake.previews.isEmpty)
        XCTAssertEqual(self.queue.sync { scheduler.queuedKeys }, ["a"], "still waiting to restart")
    }

    /// The speech settings' switch decides (on by default without Premium), with the models and a device that runs
    /// tinyasr.
    func testGateFollowsTheSetting() {
        typealias Gate = LocalMessageTranscriptionGate
        XCTAssertTrue(Gate.isEnabled(setting: true, killswitchValue: nil, speechToTextAllows: true, modelsAvailable: true, deviceSupported: true))
        XCTAssertFalse(Gate.isEnabled(setting: false, killswitchValue: nil, speechToTextAllows: true, modelsAvailable: true, deviceSupported: true))
        XCTAssertFalse(Gate.isEnabled(setting: true, killswitchValue: nil, speechToTextAllows: true, modelsAvailable: false, deviceSupported: true))
        XCTAssertFalse(Gate.isEnabled(setting: true, killswitchValue: nil, speechToTextAllows: true, modelsAvailable: true, deviceSupported: false))
        // 20 minutes since 2026-11-25 (5 before): about 212 MB over the loaded model at its peak, measured on the Mac
        // (`MessageMemoryMeasurementTests`); the guide's 82 minutes would be about 650 MB on a 3 GB phone.
        XCTAssertEqual(Gate.maximumDuration, 1200.0)
    }

    func testKillswitchWins() {
        XCTAssertFalse(LocalMessageTranscriptionGate.isEnabled(setting: true, killswitchValue: true, speechToTextAllows: true, modelsAvailable: true, deviceSupported: true))
    }

    func testAccountClearCancelsWaitingAndRunningJobsWithoutTouchingOtherAccount() {
        let scheduler = self.makeScheduler()
        var cancelled: [String] = []
        self.queue.sync {
            for key in ["a1", "b1", "a2", "b2"] {
                scheduler.request(key) { outcome in
                    if outcome == .cancelled { cancelled.append(key) }
                }
            }
            scheduler.request("a1") { outcome in
                if outcome == .cancelled { cancelled.append("joined") }
            }
            scheduler.cancel(where: { $0.hasPrefix("a") })
            XCTAssertEqual(cancelled, ["a1", "joined", "a2"])
            XCTAssertEqual(scheduler.runningKey, "b1")
            XCTAssertEqual(scheduler.queuedKeys, ["b2"])
            self.fake.updates["a1"]?("late")
            self.fake.completions["a1"]?(.transcribed(language: "en", text: "late", words: []))
            self.fake.completions["b1"]?(.transcribed(language: "en", text: "ok", words: []))
        }
        self.drain()
        XCTAssertEqual(self.fake.cancelled, ["a1"])
        XCTAssertEqual(self.fake.stored.map { $0.1 }, ["ok"])
        XCTAssertEqual(self.fake.started, ["a1", "b1", "b2"])
    }

    func testReentrantRetryDoesNotInheritCancellationOfOldQueuedJob() {
        let scheduler = self.makeScheduler()
        var results: [MessageTranscriptionScheduler<String>.Outcome] = []
        self.queue.sync {
            scheduler.request("a") { _ in
                scheduler.request("b") { results.append($0) }
            }
            scheduler.request("b") { results.append($0) }
            scheduler.cancel(where: { _ in true })
            XCTAssertEqual(results, [.cancelled])
            XCTAssertEqual(scheduler.runningKey, "b")
            self.fake.completions["b"]?(.transcribed(language: "en", text: "ok", words: []))
        }
        self.drain()
        XCTAssertEqual(results, [.cancelled, .local])
    }

    func testReentrantCancellationDuringStartCannotStealTheRetryHandle() {
        var scheduler: MessageTranscriptionScheduler<String>!
        var cancelled: [String] = []
        var results: [MessageTranscriptionScheduler<String>.Outcome] = []
        scheduler = MessageTranscriptionScheduler(queue: self.queue, work: { key, _, _ in
            if key == "first" {
                scheduler.memoryWarning()
            }
            return { cancelled.append(key) }
        }, preview: { _, _ in XCTFail() }, store: { _, _, _ in XCTFail() }, failed: { _, _ in XCTFail() })
        self.queue.sync {
            scheduler.request("first") { outcome in
                results.append(outcome)
                scheduler.request("retry") { results.append($0) }
            }
            XCTAssertEqual(scheduler.runningKey, "retry")
            XCTAssertEqual(cancelled, ["first"])
            scheduler.memoryWarning()
            XCTAssertEqual(cancelled, ["first", "retry"])
            XCTAssertEqual(results, [.cancelled, .cancelled])
            scheduler = nil
        }
    }

    func testRetryDuringStoreIsIndependentOfTheFinishedListeners() {
        var scheduler: MessageTranscriptionScheduler<String>!
        var results: [MessageTranscriptionScheduler<String>.Outcome] = []
        var finish: ((MessageTranscriber.Outcome) -> Void)?
        scheduler = MessageTranscriptionScheduler(queue: self.queue, work: { _, _, completion in
            finish = completion
            return {}
        }, preview: { _, _ in XCTFail() }, store: { key, _, _ in
            scheduler.request(key) { results.append($0) }
        }, failed: { _, _ in XCTFail() })
        self.queue.sync {
            scheduler.request("a") { results.append($0) }
            finish?(.transcribed(language: "en", text: "ok", words: []))
        }
        self.queue.sync {
            XCTAssertEqual(results, [.local])
            XCTAssertEqual(scheduler.runningKey, "a")
            scheduler.cancel(where: { _ in true })
            XCTAssertEqual(results, [.local, .cancelled])
            scheduler = nil
        }
    }

    func testQueueRetainsOrderAcrossCompactionCancellationAndDictation() {
        let scheduler = self.makeScheduler()
        let keys = (0 ..< 65).map(String.init)
        var finished: [String] = []
        self.queue.sync {
            scheduler.setDictationActive(true)
            for key in keys {
                scheduler.request(key) { _ in finished.append(key) }
            }
            scheduler.setDictationActive(false)
        }
        for key in keys.prefix(12) {
            self.queue.sync {
                XCTAssertEqual(scheduler.runningKey, key)
                self.fake.completions[key]?(.transcribed(language: "en", text: key, words: []))
            }
        }
        self.queue.sync {
            scheduler.setDictationActive(true)
            XCTAssertEqual(scheduler.queuedKeys, Array(keys.dropFirst(12)))
            scheduler.cancel(where: { $0 == "14" || $0 == "61" })
            scheduler.setDictationActive(false)
        }
        for key in keys.dropFirst(12) where key != "14" && key != "61" {
            self.queue.sync {
                XCTAssertEqual(scheduler.runningKey, key)
                self.fake.completions[key]?(.transcribed(language: "en", text: key, words: []))
            }
        }
        self.queue.sync {
            XCTAssertNil(scheduler.runningKey)
            XCTAssertTrue(scheduler.queuedKeys.isEmpty)
            XCTAssertEqual(finished.count, keys.count)
            XCTAssertEqual(Set(finished), Set(keys))
        }
    }
}
