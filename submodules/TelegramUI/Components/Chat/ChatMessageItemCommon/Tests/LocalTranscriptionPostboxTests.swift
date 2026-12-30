import Foundation
import XCTest
import Postbox
import SwiftSignalKit
import ChatInputDictationEngine
import ChatMessageItemCommon
@testable import TelegramCore

// Run against the native transaction queue, message tag index and seed merger.
final class LocalAudioTranscriptionPostboxTests: XCTestCase {
    private var postbox: Postbox!
    private var directory: URL!

    override func setUpWithError() throws {
        initializeAccountManagement()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-speech-tests-" + UUID().uuidString)
        try open()
    }

    private func open() throws {
        let encryption = ValueBoxEncryptionParameters(forceEncryptionIfNoSet: false, key: try XCTUnwrap(.init(data: Data(count: 32))), salt: try XCTUnwrap(.init(data: Data(count: 16))))
        let opened = try value(openPostbox(basePath: directory.path, seedConfiguration: telegramPostboxSeedConfiguration, encryptionParameters: encryption, timestampForAbsoluteTimeBasedOperations: Int32(Date().timeIntervalSince1970), isMainProcess: true, isTemporary: false, isReadOnly: false, useCopy: false, useCaches: true, removeDatabaseOnError: false)
            |> filter { result in
                if case .upgrading = result { return false }
                return true
            })
        guard case let .postbox(postbox) = opened else {
            throw NSError(domain: "LocalAudioTranscriptionPostboxTests", code: 1)
        }
        self.postbox = postbox
    }

    private func close() throws {
        if let postbox = postbox {
            let _ = try value(postbox.transaction { _ in })
            let _ = try value(postbox.mediaBox.storageBox.all())
            let _ = try value(postbox.mediaBox.cacheStorageBox.all())
            postbox.mediaBox.dataQueue.sync {}
        }
        postbox = nil
        Postbox.sharedQueue.sync {}
    }

    override func tearDownWithError() throws {
        try close()
        if let directory = directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func value<T>(_ signal: Signal<T, NoError>, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let completed = expectation(description: "signal completed")
        let result = Atomic<T?>(value: nil)
        let disposable = (signal |> take(1)).start(next: { value in
            let _ = result.swap(value)
        }, completed: { completed.fulfill() })
        defer { disposable.dispose() }
        wait(for: [completed], timeout: 15)
        return try XCTUnwrap(result.with { $0 }, file: file, line: line)
    }

    private func insert(_ ids: [MessageId], data: [String: CodableEntry] = [:], transcription: AudioTranscriptionMessageAttribute? = nil, tags: MessageTags = [.voiceOrInstantVideo], media: [Media] = []) throws {
        let _ = try value(postbox.transaction { transaction in
            let _ = transaction.addMessages(ids.map { id in
                var attributes: [MessageAttribute] = data.isEmpty ? [] : [DerivedDataMessageAttribute(data: data)]
                if let transcription { attributes.append(transcription) }
                return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: 100, flags: [.Incoming], tags: tags, globalTags: [], localTags: [], forwardInfo: nil, authorId: nil, text: "", attributes: attributes, media: media)
            }, location: .Random)
        })
    }

    private func read(_ id: MessageId) throws -> Message {
        let messages = try value(postbox.transaction { transaction in
            return [id].compactMap { transaction.getMessage($0) }
        })
        return try XCTUnwrap(messages.first)
    }

    func testLateDeviceWriteRejectsReinsertedMessage() throws {
        let id = MessageId(peerId: PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(1)), namespace: Namespaces.Message.Cloud, id: 401)
        try insert([id])
        let first = try read(id)
        let writer = LocalAudioTranscriptionWriter(postbox: postbox, messageId: id, stableId: first.stableId, original: nil)
        let _ = try value(postbox.transaction { transaction in
            transaction.deleteMessages([id], forEachMedia: nil)
        })
        try insert([id])
        XCTAssertNotEqual(try read(id).stableId, first.stableId)
        writer.store(text: "old audio", error: nil)
        XCTAssertFalse(try read(id).attributes.contains { $0 is AudioTranscriptionMessageAttribute })
    }

    func testAppleSpeechIsRemovedOnlyFromTheRequestedPeerAndOnlyOnce() throws {
        let peers = [Int64(1), 2].map { PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value($0)) }
        let ids = peers.map { MessageId(peerId: $0, namespace: Namespaces.Message.Cloud, id: 41) }
        let other = CodableEntry(data: Data([17]))
        try insert(ids, data: ["other": other])
        for id in ids {
            LocalAudioTranscriptionWriter(postbox: postbox, messageId: id, stableId: try read(id).stableId, original: nil).store(text: "speech", error: nil)
        }
        let counts = try value(postbox.transaction { transaction -> [Int] in
            return (0 ..< 2).map { _ in
                LocalAudioTranscriptionWriter.clear(transaction: transaction, peerId: peers[0], namespace: Namespaces.Message.Cloud)
            }
        })
        XCTAssertEqual(counts, [1, 0])
        let first = try read(ids[0])
        let second = try read(ids[1])
        XCTAssertNil(transcribedText(message: EngineMessage(first)))
        XCTAssertEqual(first.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data, ["other": other])
        XCTAssertTrue(LocalAudioTranscriptionMetadata.isMadeOnDevice(second.attributes))
        XCTAssertEqual(transcribedText(message: EngineMessage(second)), .success(text: "speech", isPending: false))
    }

    private final class Run {
        let queue = DispatchQueue(label: "LocalAudioTranscriptionPostboxTests")
        var update: ((String) -> Void)?
        var finish: ((MessageTranscriber.Outcome) -> Void)?
        var preview: String?
        var completed: [MessageTranscriptionScheduler<MessageId>.Outcome] = []
        let writer: LocalAudioTranscriptionWriter
        private(set) lazy var scheduler = MessageTranscriptionScheduler<MessageId>(queue: queue, work: { [weak self] _, update, finish in
            self?.update = update
            self?.finish = finish
            return {}
        }, preview: { [weak self] _, text in
            self?.preview = text
        }, store: { [weak self] _, text, words in
            self?.writer.store(text: text, error: nil, wordTimings: CodableEntry(TranscriptionWordTimings(words: words)))
        }, failed: { _, _ in XCTFail("Unexpected recognizer failure") })

        init(postbox: Postbox, id: MessageId, stableId: UInt32, original: AudioTranscriptionMessageAttribute? = nil) {
            self.writer = LocalAudioTranscriptionWriter(postbox: postbox, messageId: id, stableId: stableId, original: original)
            self.queue.sync {
                self.scheduler.request(id) { [weak self] result in
                    self?.completed.append(result)
                    self?.preview = nil
                }
                self.update?("first")
            }
            self.queue.sync { XCTAssertEqual(self.preview, "first") }
        }

        func end(cancel: Bool) {
            queue.sync {
                if cancel { scheduler.memoryWarning() }
                let final = TinyASRWord(text: "done", start: 0.0, end: 1.0)
                finish?(.transcribed(language: "en", text: final.text, words: [final]))
            }
            queue.sync {
                XCTAssertNil(preview)
                XCTAssertEqual(completed, [cancel ? .cancelled : .local])
            }
        }
    }

    func testCancelAfterPreviewLeavesNoPendingResultAndRetryCanFinish() throws {
        let id = MessageId(peerId: PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(1)), namespace: Namespaces.Message.Cloud, id: 42)
        try insert([id])
        let first = Run(postbox: postbox, id: id, stableId: try read(id).stableId)
        let current = try read(id)
        XCTAssertFalse(current.attributes.contains { $0 is AudioTranscriptionMessageAttribute })
        XCTAssertEqual(transcribedText(message: EngineMessage(current), preview: first.preview), .success(text: "first", isPending: true))
        first.end(cancel: true)
        XCTAssertFalse(try read(id).attributes.contains { $0 is AudioTranscriptionMessageAttribute })
        let retry = Run(postbox: postbox, id: id, stableId: try read(id).stableId)
        retry.end(cancel: false)
        let stored = try read(id)
        XCTAssertEqual(transcribedText(message: EngineMessage(stored)), .success(text: "done", isPending: false))
        XCTAssertTrue(LocalAudioTranscriptionMetadata.isMadeOnDevice(stored.attributes))
        let times = stored.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data[LocalAudioTranscriptionMetadata.wordTimingsKey]
        XCTAssertEqual(times?.get(TranscriptionWordTimings.self)?.words, ["done"])
    }

    func testServerFinalWinsDuringPreviewAndSurvivesClear() throws {
        let id = MessageId(peerId: PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(1)), namespace: Namespaces.Message.Cloud, id: 43)
        try insert([id])
        let run = Run(postbox: postbox, id: id, stableId: try read(id).stableId)
        let _ = try value(postbox.transaction { transaction in
            transaction.updateMessage(id, update: { current in
                var attributes = current.attributes
                let server = AudioTranscriptionMessageAttribute(id: 8, text: "server", isPending: false, didRate: true, error: nil)
                XCTAssertTrue(server.applyServerSnapshot(to: &attributes))
                return .update(StoreMessage(updating: current, attributes: attributes, tags: current.tags))
            })
        })
        let pushed = try read(id)
        XCTAssertEqual(transcribedText(message: EngineMessage(pushed), preview: run.preview), .success(text: "server", isPending: false))
        run.end(cancel: false)
        let deleted = try value(postbox.transaction { transaction in
            LocalAudioTranscriptionWriter.clear(transaction: transaction, peerId: id.peerId, namespace: id.namespace)
        })
        XCTAssertEqual(deleted, 0)
        let stored = try read(id)
        XCTAssertEqual(transcribedText(message: EngineMessage(stored)), .success(text: "server", isPending: false))
        XCTAssertEqual(stored.attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }.first?.didRate, true)
        XCTAssertFalse(LocalAudioTranscriptionMetadata.isMadeOnDevice(stored.attributes))
    }

    func testInterruptedFragmentSurvivesReopenFailureAndRetry() throws {
        let id = MessageId(peerId: PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(4)), namespace: Namespaces.Message.Cloud, id: 44)
        let old = AudioTranscriptionMessageAttribute(id: 0, text: "часть", isPending: true, didRate: false, error: nil)
        let data = [LocalAudioTranscriptionMetadata.markKey: try XCTUnwrap(LocalAudioTranscriptionMetadata.deviceMark), "other": CodableEntry(data: Data([17]))]
        try insert([id], data: data, transcription: old)
        try close()
        try open()
        let original = try read(id)
        XCTAssertEqual(transcribedText(message: EngineMessage(original)), .interrupted(text: "часть"))
        let stored = try XCTUnwrap(original.attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }.first)
        let abandoned = Run(postbox: postbox, id: id, stableId: try read(id).stableId, original: stored)
        XCTAssertEqual(transcribedText(message: EngineMessage(original), preview: abandoned.preview), .success(text: "first", isPending: true))
        abandoned.end(cancel: true)
        XCTAssertEqual(transcribedText(message: EngineMessage(try read(id)), preview: abandoned.preview), .interrupted(text: "часть"))
        LocalAudioTranscriptionWriter(postbox: postbox, messageId: id, stableId: try read(id).stableId, original: stored).store(text: "", error: .generic)
        let afterFailure = try read(id)
        XCTAssertEqual(transcribedText(message: EngineMessage(afterFailure)), .interrupted(text: "часть"))
        XCTAssertEqual(afterFailure.attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }.first, old)
        XCTAssertEqual(afterFailure.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data, data)
        let retry = Run(postbox: postbox, id: id, stableId: try read(id).stableId, original: stored)
        retry.end(cancel: false)
        let final = try read(id)
        XCTAssertEqual(transcribedText(message: EngineMessage(final)), .success(text: "done", isPending: false))
        XCTAssertEqual(final.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data["other"], data["other"])
    }

    private func waitingForRetry() throws -> AudioTranscriptionMessageAttribute {
        typealias Result = AudioTranscriptionMessageAttribute
        let local = Result(id: 0, text: "saved", isPending: false, didRate: false, error: nil)
        var attributes: [MessageAttribute] = [local]
        let pending = Result(id: 42, text: "", isPending: true, didRate: false, error: nil)
        XCTAssertTrue(pending.applyServerReply(to: &attributes, replacing: local))
        let original = try XCTUnwrap(attributes.first as? Result)
        XCTAssertTrue(original.hasWaitingRemake)
        return original
    }

    func testRetryCancellationBeforeInnerSubscription() throws {
        let box = try XCTUnwrap(self.postbox)
        let id = MessageId(peerId: PeerId(Int64(104)), namespace: Namespaces.Message.Cloud, id: 159)
        weak var observed: AudioTranscriptionMessageAttribute?
        var emit: ((AudioTranscriptionMessageAttribute) -> Void)?
        let source = Signal<AudioTranscriptionMessageAttribute, NoError> { subscriber in
            emit = subscriber.putNext
            return EmptyDisposable
        }
        let outer = MetaDisposable()
        var transformed = false
        var constructed = false
        outer.set((source |> mapToSignal { original -> Signal<EngineAudioTranscriptionResult, NoError> in
            let next = AudioTranscriptionRetry.request(postbox: box, messageId: id, stableId: 1, original: original) { _ in
                constructed = true
                return .single(.error)
            }
            transformed = true
            outer.dispose()
            return next
        }).start(next: { _ in XCTFail("Cancelled result") }))
        do {
            let original = try self.waitingForRetry()
            observed = original
            try XCTUnwrap(emit)(original)
        }
        emit = nil
        XCTAssertTrue(transformed)
        XCTAssertFalse(constructed)
        XCTAssertNil(observed, "A dropped inner signal must not retain the request snapshot")
    }

    func testRetryDisposalDoesNotCancelTheNextSubscription() throws {
        let box = try XCTUnwrap(self.postbox)
        let id = MessageId(peerId: PeerId(Int64(104)), namespace: Namespaces.Message.Cloud, id: 160)
        let original = try self.waitingForRetry()
        weak var current: AudioTranscriptionRetry?
        weak var first: AudioTranscriptionRetry?
        weak var candidate: AudioTranscriptionMessageAttribute?
        var starts = 0
        var stops = 0
        let request = AudioTranscriptionRetry.request(postbox: box, messageId: id, stableId: 1, original: original) { retry in
            current = retry
            return Signal { _ in
                starts += 1
                return ActionDisposable { stops += 1 }
            }
        }
        func push() {
            let ready = AudioTranscriptionMessageAttribute(id: 43, text: "ready", isPending: false, didRate: false, error: nil)
            candidate = ready
            AudioTranscriptionRetry.observe(ready, postbox: box, messageId: id, stableId: 1, stored: original)
        }
        XCTAssertNil(current)
        let a = request.start()
        first = current
        XCTAssertNotNil(first)
        push()
        XCTAssertNotNil(candidate)
        let b = request.start()
        XCTAssertNotNil(current)
        XCTAssertFalse(first === current)
        XCTAssertNil(candidate, "Supersession must release the old candidate")
        push()
        XCTAssertNotNil(candidate)
        a.dispose()
        a.dispose()
        XCTAssertNil(first)
        XCTAssertNotNil(candidate, "Disposing an older retry must leave the current one registered")
        let pending = AudioTranscriptionMessageAttribute(id: 43, text: "", isPending: true, didRate: false, error: nil)
        XCTAssertEqual(current?.resolve(pending, postbox: box, messageId: id, stableId: 1)?.text, "ready")
        XCTAssertNil(candidate)
        b.dispose()
        XCTAssertNil(current)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(stops, 2)
    }

    func testSecondRemakeCorrelatesEarlyFinalOnlyWithLiveRequest() throws {
        typealias Result = AudioTranscriptionMessageAttribute
        let mark = try XCTUnwrap(LocalAudioTranscriptionMetadata.deviceMark)
        let other = CodableEntry(data: Data([45]))
        for early in [true, false] {
            let id = MessageId(peerId: PeerId(Int64(104)), namespace: Namespaces.Message.Cloud, id: early ? 41 : 42)
            let local = Result(id: 0, text: "saved", isPending: false, didRate: false, error: nil)
            try insert([id], data: [LocalAudioTranscriptionMetadata.markKey: mark, "other": other], transcription: local)
            let first = Result(id: 42, text: "", isPending: true, didRate: false, error: nil)
            XCTAssertTrue(try value(postbox.transaction { tx in
                AudioTranscriptionUpdate.reply(first, replacing: local).apply(transaction: tx, messageId: id)
            }))
            try close()
            try open()
            let message = try read(id)
            let original = try XCTUnwrap(message.attributes.compactMap { $0 as? Result }.first)
            let retry = try XCTUnwrap(AudioTranscriptionRetry(postbox: postbox, messageId: id, stableId: message.stableId, original: original))
            defer { retry.cancel() }
            let final = Result(id: 43, text: "ready", isPending: false, didRate: false, error: nil)
            func push() throws -> Bool {
                try self.value(self.postbox.transaction { tx in
                    AudioTranscriptionUpdate.push(final).apply(transaction: tx, messageId: id, pushSource: self.postbox)
                })
            }
            if early {
                XCTAssertFalse(try push())
                let row = try read(id)
                XCTAssertTrue(LocalAudioTranscriptionMetadata.isMadeOnDevice(row.attributes))
                XCTAssertEqual(row.attributes.compactMap { $0 as? Result }.first, local)
            }
            let pending = Result(id: 43, text: "", isPending: true, didRate: false, error: nil)
            let result = try value(postbox.transaction { tx in
                AudioTranscriptionUpdate.applyResponse(pending, replacing: original, retry: retry,
                    postbox: self.postbox, transaction: tx, messageId: id, stableId: message.stableId)
            })
            XCTAssertEqual(result?.isPending, !early)
            if !early { XCTAssertTrue(try push()) }
            XCTAssertTrue(try value(postbox.verifyStoredMessageAttributes([id], expectedStableId: message.stableId, matches: {
                $0.compactMap { $0 as? Result } == [final]
            })))
            XCTAssertFalse(try value(postbox.verifyStoredMessageAttributes([id], expectedStableId: message.stableId &+ 1, matches: { _ in true })))
            XCTAssertFalse(try value(postbox.verifyStoredMessageAttributes([], matches: { _ in true })))
            try close()
            try open()
            let row = try read(id)
            XCTAssertEqual(row.attributes.compactMap { $0 as? Result }.first, final)
            XCTAssertFalse(LocalAudioTranscriptionMetadata.isMadeOnDevice(row.attributes))
            XCTAssertEqual(row.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data["other"], other)
        }
    }

    func testServerRemakeAcrossReopenKeepsLocalVoiceAndVideoUntilMatchingFinal() throws {
        typealias Result = AudioTranscriptionMessageAttribute
        typealias Metadata = LocalAudioTranscriptionMetadata
        let other = CodableEntry(data: Data([17]))
        let peer = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(90))
        let controlPeer = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(91))
        let untouched = MessageId(peerId: controlPeer, namespace: Namespaces.Message.Cloud, id: 91)
        try insert([untouched], data: ["other": other])
        Run(postbox: postbox, id: untouched, stableId: try read(untouched).stableId).end(cancel: false)
        let untouchedVersion = try read(untouched).stableVersion

        for video in [false, true] {
            let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: video ? 92 : 91)
            let mediaId = Int64(id.id)
            let kind: TelegramMediaFileAttribute = video
                ? .Video(duration: 1, size: PixelDimensions(width: 320, height: 320), flags: [.instantRoundVideo], preloadSize: nil, coverTime: nil, videoCodec: nil)
                : .Audio(isVoice: true, duration: 1, title: nil, performer: nil, waveform: nil)
            let media = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: mediaId), partialReference: nil, resource: LocalFileMediaResource(fileId: mediaId), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: video ? "video/mp4" : "audio/ogg", size: 1024, attributes: [kind], alternativeRepresentations: [])
            try insert([id], data: ["other": other], media: [media])
            Run(postbox: postbox, id: id, stableId: try read(id).stableId).end(cancel: false)

            func deviceResult() throws -> Result {
                let message = try read(id)
                let result = try XCTUnwrap(message.attributes.compactMap { $0 as? Result }.first)
                XCTAssertEqual(result.id, 0)
                XCTAssertFalse(result.didRate)
                XCTAssertEqual(transcribedText(message: EngineMessage(message)), .success(text: "done", isPending: false))
                XCTAssertTrue(Metadata.isMadeOnDevice(message.attributes))
                let fields = try XCTUnwrap(message.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data)
                XCTAssertEqual(fields["other"], other)
                XCTAssertEqual(fields[Metadata.wordTimingsKey]?.get(TranscriptionWordTimings.self)?.words, ["done"])
                return result
            }
            func apply(_ update: AudioTranscriptionUpdate) throws -> Bool {
                return try self.value(self.postbox.transaction { transaction in
                    update.apply(transaction: transaction, messageId: id)
                })
            }
            func snapshot(_ text: String, pending: Bool = false, task: Int64 = 42, error: Result.TranscriptionError? = nil) -> Result {
                return Result(id: task, text: text, isPending: pending, didRate: false, error: error)
            }

            let original = try deviceResult()
            let pending = snapshot(video ? "draft" : "", pending: true)
            XCTAssertTrue(try apply(video ? .push(pending) : .reply(pending, replacing: original)))
            XCTAssertFalse(try apply(.push(snapshot("part", pending: true))))
            try close()
            try open()
            let current = try deviceResult()
            let waiting = try read(id).stableVersion
            XCTAssertFalse(try apply(.rate(0)))
            XCTAssertFalse(try apply(.rate(42)))
            XCTAssertFalse(try apply(.reply(snapshot("", task: 0, error: .generic), replacing: current)))
            XCTAssertFalse(try apply(.push(snapshot("other job", task: 4))))
            XCTAssertFalse(try apply(.push(snapshot(""))))
            XCTAssertFalse(try apply(.reply(snapshot("stale", task: 4), replacing: original)))
            XCTAssertEqual(try read(id).stableVersion, waiting)
            _ = try deviceResult()

            let final = snapshot("server")
            XCTAssertTrue(try apply(video ? .reply(final, replacing: original) : .push(final)))
            XCTAssertTrue(try apply(.rate(42)))
            let finished = try read(id).stableVersion
            XCTAssertFalse(try apply(.rate(42)))
            XCTAssertFalse(try apply(.push(final)))
            XCTAssertFalse(try apply(.push(snapshot("late", pending: true))))
            XCTAssertFalse(try apply(.reply(snapshot("late"), replacing: original)))
            try close()
            try open()
            let message = try read(id)
            XCTAssertEqual(message.stableVersion, finished)
            XCTAssertEqual(transcribedText(message: EngineMessage(message)), .success(text: "server", isPending: false))
            XCTAssertFalse(Metadata.isMadeOnDevice(message.attributes))
            let stored = try XCTUnwrap(message.attributes.compactMap { $0 as? Result }.first)
            XCTAssertEqual(stored.id, 42)
            XCTAssertTrue(stored.didRate)
            XCTAssertEqual(message.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data, ["other": other])
            let control = try read(untouched)
            XCTAssertEqual(control.stableVersion, untouchedVersion)
            XCTAssertTrue(Metadata.isMadeOnDevice(control.attributes))
            XCTAssertEqual(transcribedText(message: EngineMessage(control)), .success(text: "done", isPending: false))
        }
    }

    func testClearedRemakeRejectsLateReplyAndDeviceWriteAfterReopen() throws {
        let id = MessageId(peerId: PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(91)), namespace: Namespaces.Message.Cloud, id: 42)
        let other = CodableEntry(data: Data([55]))
        try insert([id], data: ["other": other])
        Run(postbox: postbox, id: id, stableId: try read(id).stableId).end(cancel: false)
        let original = try XCTUnwrap(read(id).attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }.first)
        let pending = AudioTranscriptionMessageAttribute(id: 42, text: "", isPending: true, didRate: false, error: nil)
        XCTAssertTrue(try value(postbox.transaction { transaction in
            AudioTranscriptionUpdate.reply(pending, replacing: original).apply(transaction: transaction, messageId: id)
        }))
        let waiting = try XCTUnwrap(read(id).attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }.first)
        XCTAssertEqual(try value(LocalTranscriptionCleanup.run(postbox: postbox, peers: { _ in [id.peerId] })), .finished(verified: 1, batches: 1))
        try close()
        try open()
        let final = AudioTranscriptionMessageAttribute(id: 42, text: "late", isPending: false, didRate: false, error: nil)
        XCTAssertFalse(try value(postbox.transaction { transaction in
            AudioTranscriptionUpdate.reply(final, replacing: waiting).apply(transaction: transaction, messageId: id)
        }))
        LocalAudioTranscriptionWriter(postbox: postbox, messageId: id, stableId: try read(id).stableId, original: original).store(text: "late local", error: nil)
        let cleared = try read(id)
        XCTAssertNil(transcribedText(message: EngineMessage(cleared)))
        XCTAssertEqual(cleared.attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data, ["other": other])
    }

    #if JERKGRAM_PERF_AUDIT
    func testInterruptedCleanupScanReopensWithExactRemainder() throws {
        let peer = PeerId(Int64(100))
        let local = AudioTranscriptionMessageAttribute(id: 0, text: "ready", isPending: false, didRate: false, error: nil)
        let mark = try XCTUnwrap(LocalAudioTranscriptionMetadata.deviceMark)
        let ids = (1 ... 97).map { MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: Int32($0)) }
        let other = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 98)
        let faults: [(HistoryReadFault, Int, Int, Int)] = [
            (.peers, 0, 0, 0), (.page, 0, 0, 0), (.page, 1, 31, 1),
            (.page, 3, 95, 3), (.page, 4, 97, 4), (.body, 40, 31, 1), (.verification, 0, 0, 0)
        ]
        for (kind, after, verified, batches) in faults {
            try close()
            let previous = directory!
            directory = previous.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { directory = previous }
            try open()
            try insert([other], transcription: local)
            try insert(ids, data: [LocalAudioTranscriptionMetadata.markKey: mark], transcription: local)
            let _ = try value(postbox.transaction { tx in
                tx.updatePeerChatListInclusion(peer, inclusion: .ifHasMessagesOrOneOf(groupId: .root, pinningIndex: nil, minTimestamp: nil))
            })
            try close()
            try open()
            XCTAssertEqual(try value(postbox.transaction { $0.checkedChatListPeerIds() ?? [] }), [peer])
            postbox.interruptHistoryReadForTesting(kind, after: after)
            XCTAssertEqual(try value(LocalTranscriptionCleanup.run(postbox: postbox)), .incomplete(verified: verified, batches: batches))
            try close()
            try open()
            let remaining = kind == .verification ? 66 : ids.count - verified
            let survivors = try value(postbox.transaction { tx in
                ids.filter { id in
                    guard let row = tx.getMessage(id) else { return false }
                    return LocalAudioTranscriptionMetadata.isMadeOnDevice(row.attributes)
                }
            })
            XCTAssertEqual(survivors, Array(ids.prefix(remaining)))
            guard case let .finished(count, _) = try value(LocalTranscriptionCleanup.run(postbox: postbox)) else {
                return XCTFail("Retry did not finish")
            }
            XCTAssertEqual(count, remaining)
            try close()
            try open()
            XCTAssertEqual(try value(LocalTranscriptionCleanup.run(postbox: postbox)), .finished(verified: 0, batches: 0))
            XCTAssertEqual(try read(other).attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }.first, local)
        }
    }
    #endif

    func testCleanupPagesIdenticalTimestampsAndReopensWithoutTouchingOtherResults() throws {
        let marker = try XCTUnwrap(LocalAudioTranscriptionMetadata.deviceMark)
        let other = CodableEntry(data: Data([34]))
        let peers = (1 ... 17).map { PeerId(Int64($0)) }
        let peer = try XCTUnwrap(peers.last)
        let local = AudioTranscriptionMessageAttribute(id: 0, text: "local", isPending: false, didRate: false, error: nil)
        let server = AudioTranscriptionMessageAttribute(id: 45, text: "cloud", isPending: false, didRate: false, error: nil)
        let ids = (1 ... 97).map { MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: Int32($0)) }
        let foreign = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 98)
        let unmarked = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 99)
        try insert(ids, data: [LocalAudioTranscriptionMetadata.markKey: marker, "other": other], transcription: local)
        try insert([foreign], transcription: server)
        try insert([unmarked], transcription: local)
        func clear() throws -> LocalTranscriptionCleanupResult {
            return try self.value(LocalTranscriptionCleanup.run(postbox: self.postbox, peers: { _ in peers }))
        }
        guard case let .finished(verified, batches) = try clear() else { return XCTFail("Cleanup incomplete") }
        XCTAssertEqual(verified, 97)
        XCTAssertGreaterThanOrEqual(batches, 4)
        try close()
        try open()
        XCTAssertEqual(try clear(), .finished(verified: 0, batches: 0))
        for id in ids {
            let attributes = try read(id).attributes
            XCTAssertFalse(attributes.contains { $0 is AudioTranscriptionMessageAttribute })
            XCTAssertEqual(attributes.compactMap { $0 as? DerivedDataMessageAttribute }.first?.data, ["other": other])
        }
        for (id, expected) in [(foreign, "cloud"), (unmarked, "local")] {
            let attributes = try read(id).attributes
            XCTAssertEqual(attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }.first?.text, expected)
        }
    }

    func testTaggedAttributeScanMatchesFullRenderingAndRespectsLimits() throws {
        let mark = try XCTUnwrap(LocalAudioTranscriptionMetadata.deviceMark)
        let old = AudioTranscriptionMessageAttribute(id: 0, text: "fragment", isPending: true, didRate: false, error: nil)
        let namespace = Namespaces.Message.Cloud
        for size in [1, 32, 257] {
            let peerId = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(Int64(size)))
            let ids = (1 ... size).map { MessageId(peerId: peerId, namespace: namespace, id: Int32($0)) }
            let outside = MessageId(peerId: peerId, namespace: namespace, id: Int32(size + 1))
            let marked = ids.filter { $0.id % 17 == 1 }
            try insert(marked, data: [LocalAudioTranscriptionMetadata.markKey: mark], transcription: old)
            if size > 1 { try insert(ids.filter { $0.id % 17 != 1 }, transcription: old) }
            try insert([outside], data: [LocalAudioTranscriptionMetadata.markKey: mark], transcription: old, tags: [])
            let _ = try value(postbox.transaction { transaction in
                var reference: [MessageId] = []
                let begin = DispatchTime.now().uptimeNanoseconds
                transaction.scanMessages(peerId: peerId, namespace: namespace, tag: .voiceOrInstantVideo, { message in
                    if LocalAudioTranscriptionMetadata.isMadeOnDevice(message.attributes) { reference.append(message.id) }
                    return true
                })
                let full = DispatchTime.now().uptimeNanoseconds - begin
                var actual: [MessageId] = []
                let start = DispatchTime.now().uptimeNanoseconds
                transaction.scanMessageAttributes(peerId: peerId, namespace: namespace, tag: .voiceOrInstantVideo, limit: Int.max, { id, attributes in
                    if LocalAudioTranscriptionMetadata.isMadeOnDevice(attributes) { actual.append(id) }
                    return true
                })
                let attributes = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(reference, marked)
                XCTAssertEqual(actual, Array(marked.reversed()))
                for limit in [0, 1, 10, 31, 32, 33, size] {
                    var visited: [MessageId] = []
                    transaction.scanMessageAttributes(peerId: peerId, namespace: namespace, tag: .voiceOrInstantVideo, limit: limit, { id, _ in
                        visited.append(id)
                        return true
                    })
                    XCTAssertEqual(visited, Array(ids.reversed().prefix(limit)))
                }
                var visited = 0
                transaction.scanMessageAttributes(peerId: peerId, namespace: namespace, tag: .voiceOrInstantVideo, limit: Int.max, { _, _ in
                    visited += 1
                    return false
                })
                XCTAssertEqual(visited, 1)
                let deleting = DispatchTime.now().uptimeNanoseconds
                let count = LocalAudioTranscriptionWriter.clear(transaction: transaction, peerId: peerId, namespace: namespace)
                let elapsed = DispatchTime.now().uptimeNanoseconds - deleting
                XCTAssertEqual(count, marked.count)
                FileHandle.standardError.write(Data("postbox voice=\(size) full_ns=\(full) attributes_ns=\(attributes) clear_body_ns=\(elapsed)\n".utf8))
            })
            XCTAssertTrue(LocalAudioTranscriptionMetadata.isMadeOnDevice(try read(outside).attributes))
            XCTAssertNil(transcribedText(message: EngineMessage(try read(ids[0]))))
            if size > 1 {
                XCTAssertEqual(transcribedText(message: EngineMessage(try read(ids[1]))), .success(text: "fragment", isPending: true))
            }
        }
    }
}
