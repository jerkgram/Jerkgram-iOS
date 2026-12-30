import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class AudioTranscriptionResultTests: XCTestCase {
    private typealias Result = AudioTranscriptionMessageAttribute

    private func snapshot(_ text: String, id: Int64 = 12, pending: Bool = false, rated: Bool = false) -> Result {
        return Result(id: id, text: text, isPending: pending, didRate: rated, error: nil)
    }

    func testFinalCorrectionsAndLatePartials() {
        let partial = self.snapshot("дом 🏠 дом", pending: true)
        let final = self.snapshot("дом 🏠 том", rated: true)
        XCTAssertEqual(final.resolvingServerSnapshot(after: partial), final)
        XCTAssertEqual(partial.resolvingServerSnapshot(after: final), final)
        XCTAssertEqual(self.snapshot("дом").resolvingServerSnapshot(after: final), self.snapshot("дом", rated: true))
        XCTAssertEqual(self.snapshot("").resolvingServerSnapshot(after: partial), self.snapshot(partial.text))
    }

    func testReadyServerResultRejectsUnusableReplacements() {
        let ready = self.snapshot("done", id: 33, rated: true)
        for value in [self.snapshot("", id: 17, pending: true), self.snapshot("draft", id: 17, pending: true),
                      self.snapshot("", id: 17), self.snapshot(" \n ", id: 33),
                      Result(id: 0, text: "", isPending: false, didRate: false, error: .tooLong)] {
            var push: [MessageAttribute] = [ready]
            var reply = push
            XCTAssertFalse(value.applyServerSnapshot(to: &push))
            XCTAssertEqual(push.first as? Result, ready)
            XCTAssertFalse(value.applyServerReply(to: &reply, replacing: ready))
            XCTAssertEqual(reply.first as? Result, ready)
        }
        var values: [MessageAttribute] = [ready]
        XCTAssertFalse(self.snapshot(" \t", id: 0).applyLocalSnapshot(to: &values, metadata: nil, replacing: ready))
        XCTAssertEqual(values.first as? Result, ready)
        let next = self.snapshot("different job", id: 17)
        XCTAssertTrue(next.applyServerSnapshot(to: &values))
        XCTAssertEqual(values.first as? Result, next)
        XCTAssertFalse(ready.applyServerSnapshot(to: &values))
    }

    func testSeparateIdentifiersAndLocalOwner() {
        let rated = self.snapshot("first", rated: true)
        for id: Int64 in [0, 13] {
            let other = self.snapshot("", id: id, pending: true)
            XCTAssertEqual(other.resolvingServerSnapshot(after: rated), other)
            XCTAssertEqual(other.merge(withPrevious: rated), other)
        }
    }

    func testFailureKeepsOnlyExistingServerText() {
        let failure = Result(id: 0, text: "", isPending: false, didRate: false, error: .generic)
        let partial = self.snapshot("one", pending: true, rated: true)
        XCTAssertEqual(failure.resolvingServerSnapshot(after: partial), self.snapshot("one", rated: true))
        XCTAssertEqual(failure.resolvingServerSnapshot(after: self.snapshot("", pending: true)), failure)
        let tooLong = Result(id: 0, text: "", isPending: false, didRate: false, error: .tooLong)
        XCTAssertEqual(tooLong.resolvingServerSnapshot(after: partial), tooLong)
    }

    private typealias Metadata = LocalAudioTranscriptionMetadata

    private func data(_ attributes: [MessageAttribute]) -> [String: CodableEntry] {
        let derived = attributes.compactMap { $0 as? DerivedDataMessageAttribute }
        XCTAssertLessThanOrEqual(derived.count, 1)
        return derived.first?.data ?? [:]
    }

    func testLocalReplacementIsAtomicAndCorrectsTimesEvenWithSameText() {
        let mark = CodableEntry(data: Data([1]))
        let unrelated = CodableEntry(data: Data([2]))
        let oldTimes = CodableEntry(data: Data([40, 100]))
        let newTimes = CodableEntry(data: Data([45, 99]))
        var attributes: [MessageAttribute] = [DerivedDataMessageAttribute(data: ["other": unrelated])]
        let result = self.snapshot("дом 🏠 дом", id: 0)
        let first = Metadata(mark: mark, wordTimings: oldTimes, failure: nil)
        XCTAssertTrue(result.applyLocalSnapshot(to: &attributes, metadata: first, replacing: nil))
        XCTAssertFalse(result.applyLocalSnapshot(to: &attributes, metadata: first, replacing: result))
        let second = Metadata(mark: mark, wordTimings: newTimes, failure: nil)
        XCTAssertTrue(result.applyLocalSnapshot(to: &attributes, metadata: second, replacing: result))
        XCTAssertEqual(self.data(attributes), ["other": unrelated, Metadata.markKey: mark, Metadata.wordTimingsKey: newTimes])
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [result])

        let partial = self.snapshot("том", id: 0, pending: true)
        let latest = attributes.compactMap { $0 as? Result }.first
        XCTAssertTrue(partial.applyLocalSnapshot(to: &attributes, metadata: Metadata(mark: mark, wordTimings: nil, failure: nil), replacing: latest))
        XCTAssertEqual(self.data(attributes), ["other": unrelated, Metadata.markKey: mark])
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [partial])
        let server = self.snapshot("server", rated: true)
        XCTAssertTrue(server.applyServerSnapshot(to: &attributes))
        XCTAssertFalse(server.applyServerSnapshot(to: &attributes))
        XCTAssertEqual(self.data(attributes), ["other": unrelated])
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [server])
    }

    func testDeviceFailureReasonOnlyWhenNoReadableText() {
        let mark = CodableEntry(data: Data([1]))
        let reason = CodableEntry(data: Data([3]))
        let failure = Result(id: 0, text: "", isPending: false, didRate: false, error: .generic)
        let failed = Metadata(mark: mark, wordTimings: nil, failure: reason)
        var attributes: [MessageAttribute] = []
        XCTAssertTrue(failure.applyLocalSnapshot(to: &attributes, metadata: failed, replacing: nil))
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [failure])
        XCTAssertEqual(self.data(attributes)[Metadata.failureKey], reason)
        let partial = self.snapshot("первый 🏠", id: 0, pending: true)
        XCTAssertTrue(partial.applyLocalSnapshot(to: &attributes, metadata: Metadata(mark: mark, wordTimings: nil, failure: nil), replacing: failure))
        XCTAssertNil(self.data(attributes)[Metadata.failureKey])
        let progress = attributes.compactMap { $0 as? Result }.first
        // A failed retry cannot turn a fragment written by a legacy client
        // into a final the recognizer never produced.
        XCTAssertFalse(failure.applyLocalSnapshot(to: &attributes, metadata: failed, replacing: progress))
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [partial])
        XCTAssertEqual(self.data(attributes), [Metadata.markKey: mark])
    }

    func testDeviceFailureAfterConcurrentServerResultPreservesFinishedServerTextAndRating() throws {
        let mark = CodableEntry(data: Data([1]))
        let server = self.snapshot("готово", rated: true)
        var attributes: [MessageAttribute] = [server]
        let partial = self.snapshot("го", id: 0, pending: true)
        XCTAssertFalse(partial.applyLocalSnapshot(to: &attributes, metadata: Metadata(mark: mark, wordTimings: nil, failure: nil), replacing: nil))
        let failure = Result(id: 0, text: "", isPending: false, didRate: false, error: .tooLong)
        XCTAssertFalse(failure.applyLocalSnapshot(to: &attributes, metadata: Metadata(mark: mark, wordTimings: nil, failure: CodableEntry(data: Data([4]))), replacing: nil))
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [server])
        XCTAssertTrue(self.data(attributes).isEmpty)
        let final = self.snapshot("исправлено", id: 0)
        let details = Metadata(mark: mark, wordTimings: nil, failure: nil)
        XCTAssertFalse(final.applyLocalSnapshot(to: &attributes, metadata: details, replacing: nil))
        XCTAssertFalse(final.applyLocalSnapshot(to: &attributes, metadata: details, replacing: self.snapshot("before")))
        XCTAssertTrue(self.data(attributes).isEmpty)
        XCTAssertTrue(final.applyLocalSnapshot(to: &attributes, metadata: details, replacing: server))
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [final])
        XCTAssertFalse(server.applyServerSnapshot(to: &attributes))
        XCTAssertEqual(self.data(attributes), [Metadata.markKey: mark])
        let retry = try XCTUnwrap(attributes.first as? Result)
        XCTAssertTrue(server.applyServerReply(to: &attributes, replacing: retry))
        XCTAssertEqual(attributes.count, 1)
    }

    func testPushedCorrectionWinsOverConcurrentRequestEvenAcrossIdentifiers() throws {
        let start = self.snapshot("start", id: 21, pending: true)
        let pushed = self.snapshot("corrected", id: 7)
        var attributes: [MessageAttribute] = [start]
        XCTAssertTrue(pushed.applyServerSnapshot(to: &attributes))
        XCTAssertFalse(self.snapshot("late", id: 21).applyServerReply(to: &attributes, replacing: start))
        XCTAssertFalse(self.snapshot("late", id: 7).applyServerReply(to: &attributes, replacing: start))
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [pushed])
        let current = try XCTUnwrap(attributes.first as? Result)
        XCTAssertFalse(self.snapshot("fresh", id: 9).applyServerReply(to: &attributes, replacing: pushed))
        XCTAssertTrue(self.snapshot("fresh", id: 9).applyServerReply(to: &attributes, replacing: current))
    }

    func testRequestFailureDoesNotStripDeviceMetadata() {
        let mark = CodableEntry(data: Data([1]))
        let times = CodableEntry(data: Data([2]))
        let local = self.snapshot("local", id: 0)
        var attributes: [MessageAttribute] = []
        XCTAssertTrue(local.applyLocalSnapshot(to: &attributes, metadata: Metadata(mark: mark, wordTimings: times, failure: nil), replacing: nil))
        let failure = Result(id: 0, text: "", isPending: false, didRate: false, error: .generic)
        XCTAssertFalse(failure.applyServerReply(to: &attributes, replacing: local))
        XCTAssertEqual(self.data(attributes), [Metadata.markKey: mark, Metadata.wordTimingsKey: times])
        XCTAssertTrue(self.snapshot("server").applyServerReply(to: &attributes, replacing: local))
        XCTAssertTrue(self.data(attributes).isEmpty)
    }

    func testPendingServerRemakeRetainsDeviceResultAcrossMergeAndReload() throws {
        for pushFirst in [false, true] {
            let device = self.snapshot("готово", id: 0)
            let other = CodableEntry(data: Data([3]))
            let fields = [Metadata.markKey: try XCTUnwrap(Metadata.deviceMark), Metadata.wordTimingsKey: CodableEntry(data: Data([2])), "other": other]
            var values: [MessageAttribute] = [device, DerivedDataMessageAttribute(data: fields)]
            let pending = self.snapshot(pushFirst ? "partial" : "", id: 42, pending: true)
            if pushFirst {
                XCTAssertTrue(pending.applyServerSnapshot(to: &values))
            } else {
                XCTAssertTrue(pending.applyServerReply(to: &values, replacing: device))
            }
            let encoder = PostboxEncoder()
            try XCTUnwrap(values.first as? Result).merge(withPrevious: device).encode(encoder)
            let reopened = Result(decoder: PostboxDecoder(buffer: encoder.makeReadBufferAndReset()))
            values[0] = reopened
            XCTAssertEqual(reopened, device)
            for stale in [self.snapshot("more", id: 42, pending: true), self.snapshot("", id: 42), self.snapshot(" \n", id: 42), self.snapshot("wrong job", id: 101)] {
                XCTAssertFalse(stale.applyServerSnapshot(to: &values))
            }
            for reason: Result.TranscriptionError in [.generic, .tooLong] {
                let error = Result(id: 0, text: "", isPending: false, didRate: false, error: reason)
                XCTAssertFalse(error.applyServerReply(to: &values, replacing: reopened))
            }
            XCTAssertEqual(self.data(values), fields)
            XCTAssertTrue(Metadata.isMadeOnDevice(values))
            let final = self.snapshot("окончательно", id: 42)
            if pushFirst {
                XCTAssertTrue(final.applyServerReply(to: &values, replacing: device))
            } else {
                XCTAssertTrue(final.applyServerSnapshot(to: &values))
            }
            XCTAssertEqual(values.first as? Result, final)
            XCTAssertEqual(self.data(values), ["other": other])
            XCTAssertFalse(pending.applyServerSnapshot(to: &values))
            XCTAssertFalse(final.applyServerSnapshot(to: &values))
            XCTAssertFalse(final.applyServerReply(to: &values, replacing: device))
        }
    }

    func testDeviceRemakeTracksOnlyCurrentJobEvenWhenServerReusesAnId() throws {
        let old = self.snapshot("old", id: 42, rated: true)
        let device = self.snapshot("local", id: 0)
        var values: [MessageAttribute] = [old]
        XCTAssertTrue(device.applyLocalSnapshot(to: &values, metadata: nil, replacing: old))
        let original = try XCTUnwrap(values.first as? Result)
        let retry = self.snapshot("", id: 42, pending: true)
        XCTAssertFalse(retry.applyServerSnapshot(to: &values))
        XCTAssertTrue(retry.applyServerReply(to: &values, replacing: original))
        values[0] = try XCTUnwrap(values.first as? Result).merge(withPrevious: original)
        let waiting = try XCTUnwrap(values.first as? Result)
        XCTAssertEqual(waiting, device)
        XCTAssertFalse(self.snapshot("stale", id: 42).applyServerReply(to: &values, replacing: old))
        XCTAssertTrue(self.snapshot("draft", id: -8, pending: true).applyServerReply(to: &values, replacing: waiting))
        let next = try XCTUnwrap(values.first as? Result)
        XCTAssertFalse(old.applyServerSnapshot(to: &values))
        XCTAssertFalse(old.applyServerReply(to: &values, replacing: waiting))
        XCTAssertTrue(retry.applyServerReply(to: &values, replacing: next))
        let final = self.snapshot("finished", id: 42)
        XCTAssertFalse(final.applyServerReply(to: &values, replacing: original))
        XCTAssertFalse(self.snapshot("stale", id: -8).applyServerSnapshot(to: &values))
        XCTAssertTrue(final.applyServerSnapshot(to: &values))
        XCTAssertEqual(values.first as? Result, final)
    }

    func testDeviceCorrectionRetiresPendingServerRemake() throws {
        let local = self.snapshot("done", id: 0)
        var values: [MessageAttribute] = [local]
        XCTAssertTrue(self.snapshot("", pending: true).applyServerReply(to: &values, replacing: local))
        let pending = try XCTUnwrap(values.first as? Result)
        let corrected = Metadata(mark: Metadata.deviceMark, wordTimings: CodableEntry(data: Data([5])), failure: nil)
        XCTAssertFalse(local.applyLocalSnapshot(to: &values, metadata: corrected, replacing: local))
        XCTAssertTrue(local.applyLocalSnapshot(to: &values, metadata: corrected, replacing: pending))
        values[0] = try XCTUnwrap(values.first as? Result).merge(withPrevious: pending)
        XCTAssertFalse(self.snapshot("late").applyServerSnapshot(to: &values))
        XCTAssertFalse(self.snapshot("late").applyServerReply(to: &values, replacing: pending))
        XCTAssertEqual(values.first as? Result, local)
        XCTAssertTrue(Metadata.isMadeOnDevice(values))
    }

    func testPredecessorCannotReappearAfterCorrectionRatingAndReload() throws {
        let start = self.snapshot("first", id: 501, pending: true)
        var attributes: [MessageAttribute] = [start]
        XCTAssertTrue(self.snapshot("second", id: 3).applyServerSnapshot(to: &attributes))
        XCTAssertTrue(self.snapshot("revised", id: 3).applyServerSnapshot(to: &attributes))
        let encoded = PostboxEncoder()
        try XCTUnwrap(attributes.first as? Result).withDidRate().encode(encoded)
        let current = Result(decoder: PostboxDecoder(buffer: encoded.makeReadBufferAndReset()))
        attributes = [current]
        for late in [self.snapshot("old", id: 501, pending: true), self.snapshot("old", id: 501)] {
            XCTAssertFalse(late.applyServerSnapshot(to: &attributes))
        }
        XCTAssertEqual(current, self.snapshot("revised", id: 3, rated: true))
        XCTAssertTrue(self.snapshot("third", id: 1).applyServerSnapshot(to: &attributes))
        var independent: [MessageAttribute] = []
        XCTAssertTrue(start.applyServerSnapshot(to: &independent))
    }

    func testLateRPCDoesNotRewindPushedProgress() {
        let start = self.snapshot("one", id: 30, pending: true)
        var attributes: [MessageAttribute] = [start]
        let pushed = self.snapshot("two", id: 4, pending: true)
        XCTAssertTrue(pushed.applyServerSnapshot(to: &attributes))
        XCTAssertFalse(start.applyServerReply(to: &attributes, replacing: start))
        XCTAssertFalse(self.snapshot("late", id: 4, pending: true).applyServerReply(to: &attributes, replacing: start))
        XCTAssertFalse(Result(id: 0, text: "", isPending: false, didRate: false, error: .generic).applyServerReply(to: &attributes, replacing: start))
        XCTAssertTrue(self.snapshot("final", id: 4).applyServerReply(to: &attributes, replacing: start))
    }

    func testOutOfOrderChainsSurviveDeviceRemakeRatingAndReload() throws {
        let ids: [Int64] = [72, 1, 504, -5, 6]
        var attributes: [MessageAttribute] = []
        for id in ids {
            XCTAssertTrue(self.snapshot("server", id: id).applyServerSnapshot(to: &attributes))
        }
        let encoder = PostboxEncoder()
        try XCTUnwrap(attributes.first as? Result).withDidRate().encode(encoder)
        let rated = Result(decoder: PostboxDecoder(buffer: encoder.makeReadBufferAndReset()))
        attributes = [rated]
        for id in ids.dropLast() {
            XCTAssertFalse(self.snapshot("late", id: id).applyServerSnapshot(to: &attributes))
        }
        let local = self.snapshot("local", id: 0)
        XCTAssertTrue(local.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: rated))
        for id in ids {
            XCTAssertFalse(self.snapshot("late", id: id).applyServerSnapshot(to: &attributes))
        }
        let current = try XCTUnwrap(attributes.first as? Result)
        XCTAssertFalse(self.snapshot("requested", id: 6).applyServerReply(to: &attributes, replacing: local))
        XCTAssertTrue(self.snapshot("requested", id: 6).applyServerReply(to: &attributes, replacing: current))
        XCTAssertFalse(self.snapshot("late", id: 72).applyServerSnapshot(to: &attributes))
    }

    func testLegacyPredecessorAndBoundedJobHistory() throws {
        let legacy = PostboxEncoder()
        legacy.encodeInt64(8, forKey: "id")
        legacy.encodeInt64(7, forKey: "prevId")
        var attributes: [MessageAttribute] = [Result(decoder: PostboxDecoder(buffer: legacy.makeReadBufferAndReset()))]
        XCTAssertFalse(self.snapshot("old", id: 7).applyServerSnapshot(to: &attributes))
        for id in 9 ... 40 {
            XCTAssertTrue(self.snapshot("current", id: Int64(id)).applyServerSnapshot(to: &attributes))
        }
        let encoded = PostboxEncoder()
        try XCTUnwrap(attributes.first as? Result).encode(encoded)
        let decoder = PostboxDecoder(buffer: encoded.makeReadBufferAndReset())
        XCTAssertEqual(decoder.decodeOptionalInt64ForKey("prevId"), 39)
        XCTAssertEqual(decoder.decodeInt64ArrayForKey("olderIds"), (24 ... 38).reversed().map { Int64($0) })
    }

    func testPostboxMergeCannotResurrectLastLocalTimingOrFailure() {
        let field = CodableEntry(data: Data([1]))
        let only = DerivedDataMessageAttribute(data: [Metadata.markKey: field, Metadata.wordTimingsKey: field, Metadata.failureKey: field])
        XCTAssertNil(Metadata.retainedAfterMerge(only, replacement: self.snapshot("server")))
        XCTAssertTrue(Metadata.retainedAfterMerge(only, replacement: nil) === only)
        XCTAssertTrue(Metadata.retainedAfterMerge(only, replacement: self.snapshot("device", id: 0)) === only)
        let mixed = DerivedDataMessageAttribute(data: [Metadata.wordTimingsKey: field, "other": field])
        XCTAssertEqual(Metadata.retainedAfterMerge(mixed, replacement: self.snapshot("server"))?.data, ["other": field])
    }

    func testServerProgressOwnsTheMessageDuringLocalDecode() {
        let first = self.snapshot("older", id: 44)
        let server = self.snapshot("", id: 3, pending: true)
        var attributes: [MessageAttribute] = [server]
        let local = self.snapshot("decoded", id: 0)
        XCTAssertFalse(local.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: first))
        XCTAssertFalse(self.snapshot("fragment", id: 0, pending: true).applyLocalSnapshot(to: &attributes, metadata: nil, replacing: nil))
        XCTAssertEqual(attributes.first as? Result, server)
        XCTAssertTrue(local.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: server))
    }

    func testIdenticalLocalRemakeRejectsEarlierRequestAndPreservesJobHistory() throws {
        let first = self.snapshot("local", id: 0)
        var attributes: [MessageAttribute] = [first]
        let server = self.snapshot("server", id: 51)
        XCTAssertTrue(server.applyServerSnapshot(to: &attributes))
        let committed = try XCTUnwrap(attributes.first as? Result)
        XCTAssertFalse(first.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: server))
        XCTAssertTrue(first.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: committed))
        let current = try XCTUnwrap(attributes.first as? Result)
        XCTAssertEqual(first, current)
        attributes = [first.merge(withPrevious: current)]
        XCTAssertFalse(server.applyServerReply(to: &attributes, replacing: first))
        XCTAssertFalse(server.applyServerSnapshot(to: &attributes))
        XCTAssertTrue(server.applyServerReply(to: &attributes, replacing: current))
    }

    func testDeviceRemakeCanFinishItsFragmentsButCannotRewindAnotherLocalFinal() throws {
        let start = self.snapshot("first", id: 0)
        var attributes: [MessageAttribute] = [start]
        let fragment = self.snapshot("next", id: 0, pending: true)
        XCTAssertTrue(fragment.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: start))
        let progress = try XCTUnwrap(attributes.first as? Result)
        XCTAssertTrue(start.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: progress))
        let finished = try XCTUnwrap(attributes.first as? Result)
        let encoded = PostboxEncoder()
        finished.encode(encoded)
        let reopened = Result(decoder: PostboxDecoder(buffer: encoded.makeReadBufferAndReset()))
        attributes = [reopened]
        let replacement = self.snapshot("replacement", id: 0)
        XCTAssertFalse(fragment.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: start))
        XCTAssertFalse(replacement.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: start))
        XCTAssertTrue(replacement.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: reopened))
        XCTAssertFalse(start.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: reopened))
        XCTAssertEqual(attributes.first as? Result, replacement)
    }

    func testLateRPCErrorCannotEraseDeviceProgressOrItsMark() {
        let mark = CodableEntry(data: Data([1]))
        let details = Metadata(mark: mark, wordTimings: nil, failure: nil)
        for text in ["", "fragment"] {
            var attributes: [MessageAttribute] = []
            let progress = self.snapshot(text, id: 0, pending: true)
            XCTAssertTrue(progress.applyLocalSnapshot(to: &attributes, metadata: details, replacing: nil))
            for error in [Result.TranscriptionError.generic, .tooLong] {
                let failed = Result(id: 0, text: "", isPending: false, didRate: false, error: error)
                XCTAssertFalse(failed.applyServerReply(to: &attributes, replacing: nil))
                XCTAssertEqual(attributes.first as? Result, progress)
                XCTAssertEqual(self.data(attributes), [Metadata.markKey: mark])
            }
        }
    }

    func testClearedBaselineRejectsLateDeviceTextAndTimingsButAllowsNewJob() {
        let late = self.snapshot("late", id: 0)
        let details = Metadata(mark: CodableEntry(data: Data([1])), wordTimings: CodableEntry(data: Data([2])), failure: nil)
        for baseline in [self.snapshot("old", id: 0), self.snapshot("old", id: 51)] {
            var attributes: [MessageAttribute] = []
            let error = Result(id: 0, text: "", isPending: false, didRate: false, error: .generic)
            XCTAssertFalse(error.applyLocalSnapshot(to: &attributes, metadata: details, replacing: baseline))
            XCTAssertFalse(self.snapshot("fragment", id: 0, pending: true).applyLocalSnapshot(to: &attributes, metadata: details, replacing: baseline))
            XCTAssertFalse(late.applyLocalSnapshot(to: &attributes, metadata: details, replacing: baseline))
            XCTAssertTrue(attributes.isEmpty)
            XCTAssertTrue(late.applyLocalSnapshot(to: &attributes, metadata: details, replacing: nil))
        }
    }

    func testDeviceOwnershipSurvivesOldCodecAndRejectsAmbiguousDeletion() throws {
        struct LocalTranscriptionMark: Codable { var onDevice: Bool }
        let mark = try XCTUnwrap(CodableEntry(LocalTranscriptionMark(onDevice: true)))
        let denied = try XCTUnwrap(CodableEntry(LocalTranscriptionMark(onDevice: false)))
        XCTAssertEqual(mark, Metadata.deviceMark)
        XCTAssertEqual(mark.get(Metadata.LocalTranscriptionMark.self)?.onDevice, true)
        let other = CodableEntry(data: Data([17]))
        let result = self.snapshot("words", id: 0)
        let owned = DerivedDataMessageAttribute(data: [Metadata.markKey: mark])
        let malformed = DerivedDataMessageAttribute(data: [Metadata.markKey: other])
        let conflict = DerivedDataMessageAttribute(data: [Metadata.markKey: denied, Metadata.wordTimingsKey: other])
        let protected: [[MessageAttribute]] = [
            [result], [owned], [self.snapshot("server"), owned], [result, conflict], [result, malformed],
            [result, result, owned], [result, owned, malformed], [result, owned, self.snapshot("server")]
        ]
        for previous in protected {
            var attributes = previous
            XCTAssertFalse(Metadata.isMadeOnDevice(attributes))
            XCTAssertFalse(Metadata.removeFromDevice(&attributes))
            XCTAssertEqual(attributes.count, previous.count)
        }
        struct TranscriptionWordTimings: Codable {
            let words: [String]
            let startMilliseconds: [Int32]
            let endMilliseconds: [Int32]
        }
        struct LocalTranscriptionFailure: Codable { let k: Int32; let l: String? }
        let times = try XCTUnwrap(CodableEntry(TranscriptionWordTimings(words: ["wor", "ds"], startMilliseconds: [0, 30], endMilliseconds: [30, 70])))
        let failure = try XCTUnwrap(CodableEntry(LocalTranscriptionFailure(k: 1, l: "ru")))
        let error = Result(id: 0, text: "", isPending: false, didRate: false, error: .generic)
        for (key, value, owner) in [(Metadata.markKey, mark, result), (Metadata.wordTimingsKey, times, result), (Metadata.failureKey, failure, error)] {
            let content = DerivedDataMessageAttribute(data: [key: value, "other": other])
            let previous: [MessageAttribute] = [owner, content]
            var attributes = previous
            XCTAssertTrue(Metadata.isMadeOnDevice(attributes))
            XCTAssertTrue(Metadata.removeFromDevice(&attributes))
            telegramPostboxSeedConfiguration.mergeMessageAttributes(previous, &attributes)
            XCTAssertNil(attributes.first { $0 is Result })
            XCTAssertEqual(self.data(attributes), ["other": other])
            for count in 0 ..< value.data.count {
                let fragment = CodableEntry(data: value.data.prefix(count))
                var incomplete: [MessageAttribute] = [owner, DerivedDataMessageAttribute(data: [key: fragment])]
                XCTAssertFalse(Metadata.removeFromDevice(&incomplete))
            }
            for index in [3, 11, value.data.count - 1] {
                // Keep the length valid, change type, first field or payload.
                var bytes = value.data
                bytes[index] ^= 0x80
                var invalid: [MessageAttribute] = [owner, DerivedDataMessageAttribute(data: [key: CodableEntry(data: bytes)])]
                XCTAssertFalse(Metadata.removeFromDevice(&invalid))
            }
            var foreign: [MessageAttribute] = [owner, DerivedDataMessageAttribute(data: [key: denied])]
            XCTAssertFalse(Metadata.removeFromDevice(&foreign))
            if key != Metadata.markKey {
                var mismatch: [MessageAttribute] = [self.snapshot("other", id: 0), content]
                XCTAssertFalse(Metadata.removeFromDevice(&mismatch))
            }
            XCTAssertFalse(Metadata.removeFromDevice(&attributes))
        }
    }

    func testPostboxHonorsOnlyExplicitLocalDeletion() {
        let field = CodableEntry(data: Data([1]))
        let previous = DerivedDataMessageAttribute(data: [Metadata.markKey: field, Metadata.wordTimingsKey: field])
        let device = self.snapshot("device", id: 0)
        let merge = telegramPostboxSeedConfiguration.mergeMessageAttributes
        var ordinary: [MessageAttribute] = []
        merge([device, previous], &ordinary)
        XCTAssertEqual(ordinary.first as? Result, device)
        XCTAssertEqual(self.data(ordinary), previous.data)
        var cleared: [MessageAttribute] = [Metadata.Removal(data: [:])]
        merge([device, previous], &cleared)
        XCTAssertTrue(cleared.isEmpty)
        let server = self.snapshot("server", rated: true)
        var kept: [MessageAttribute] = [server, Metadata.Removal(data: ["other": field])]
        merge([server, previous], &kept)
        XCTAssertEqual(kept.first as? Result, server)
        XCTAssertEqual(self.data(kept), ["other": field])
        XCTAssertFalse(kept.contains { $0 is Metadata.Removal })
    }

    func testLateRequestCannotUndoSameJobCorrectionCycleAfterReloadOrClear() throws {
        let original = self.snapshot("one", id: 51)
        var attributes: [MessageAttribute] = [original]
        XCTAssertTrue(self.snapshot("two", id: 51).applyServerSnapshot(to: &attributes))
        XCTAssertTrue(original.applyServerSnapshot(to: &attributes))
        let current = try XCTUnwrap(attributes.first as? Result)
        XCTAssertEqual(current, original)
        let encoded = PostboxEncoder()
        current.merge(withPrevious: current).encode(encoded)
        let reopened = Result(decoder: PostboxDecoder(buffer: encoded.makeReadBufferAndReset()))
        attributes = [reopened]
        let late = self.snapshot("obsolete", id: 51)
        XCTAssertFalse(late.applyServerReply(to: &attributes, replacing: original))
        XCTAssertFalse(self.snapshot("local", id: 0).applyLocalSnapshot(to: &attributes, metadata: nil, replacing: original))
        XCTAssertTrue(late.applyServerReply(to: &attributes, replacing: reopened))
        attributes = []
        XCTAssertFalse(late.applyServerReply(to: &attributes, replacing: reopened))
        XCTAssertTrue(attributes.isEmpty)
    }

    func testReturningToTheSameServerJobDoesNotRestoreTheFirstRequestAfterReload() throws {
        let server = self.snapshot("same", id: 7)
        var attributes: [MessageAttribute] = [server]
        let local = self.snapshot("local", id: 0)
        XCTAssertTrue(local.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: server))
        let device = try XCTUnwrap(attributes.first as? Result)
        XCTAssertTrue(server.applyServerReply(to: &attributes, replacing: device))
        let encoded = PostboxEncoder()
        try XCTUnwrap(attributes.first as? Result).encode(encoded)
        let current = Result(decoder: PostboxDecoder(buffer: encoded.makeReadBufferAndReset()))
        XCTAssertEqual(current, server)
        attributes = [current]
        let obsolete = self.snapshot("obsolete", id: 7)
        XCTAssertFalse(obsolete.applyServerReply(to: &attributes, replacing: server))
        XCTAssertFalse(local.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: server))
        XCTAssertTrue(self.snapshot("correction", id: 7).applyServerReply(to: &attributes, replacing: current))
    }

    func testConcurrentFirstResultCannotTakeOverAnotherLocalWriterOrItsProgress() throws {
        var attributes: [MessageAttribute] = []
        let details = Metadata(mark: CodableEntry(data: Data([1])), wordTimings: nil, failure: nil)
        let progress = self.snapshot("a", id: 0, pending: true)
        let first = self.snapshot("ab", id: 0)
        let late = self.snapshot("other", id: 0)
        XCTAssertTrue(progress.applyLocalSnapshot(to: &attributes, metadata: details, replacing: nil))
        let current = try XCTUnwrap(attributes.first(where: { $0 is Result }) as? Result)
        XCTAssertFalse(late.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: nil))
        XCTAssertFalse(self.snapshot("server").applyServerReply(to: &attributes, replacing: nil))
        XCTAssertEqual(self.data(attributes)[Metadata.markKey], CodableEntry(data: Data([1])))
        XCTAssertTrue(first.applyLocalSnapshot(to: &attributes, metadata: details, replacing: current))
        XCTAssertFalse(late.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: current))
        XCTAssertFalse(late.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: nil))
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [first])
    }

    func testTimingsChangeInvalidatesOldRequestsAcrossPostboxMergeAndReload() throws {
        let mark = CodableEntry(data: Data([1]))
        let times = CodableEntry(data: Data([2]))
        let original = self.snapshot("local", id: 0)
        let previous: [MessageAttribute] = [DerivedDataMessageAttribute(data: [Metadata.markKey: mark]), original]
        var attributes = previous
        let merge = telegramPostboxSeedConfiguration.mergeMessageAttributes
        let details = Metadata(mark: mark, wordTimings: times, failure: nil)
        XCTAssertTrue(original.applyLocalSnapshot(to: &attributes, metadata: details, replacing: original))
        merge(previous, &attributes)
        let encoder = PostboxEncoder()
        try XCTUnwrap(attributes.last as? Result).encode(encoder)
        let current = Result(decoder: PostboxDecoder(buffer: encoder.makeReadBufferAndReset()))
        attributes[1] = current
        XCTAssertFalse(self.snapshot("late").applyServerReply(to: &attributes, replacing: original))
        XCTAssertFalse(original.applyLocalSnapshot(to: &attributes, metadata: nil, replacing: original))
        XCTAssertEqual(self.data(attributes), [Metadata.markKey: mark, Metadata.wordTimingsKey: times])
        let before = attributes
        XCTAssertTrue(self.snapshot("different", id: 0).applyLocalSnapshot(to: &attributes, metadata: nil, replacing: current))
        merge(before, &attributes)
        XCTAssertTrue(self.data(attributes).isEmpty)
        XCTAssertEqual(attributes.compactMap { $0 as? Result }, [self.snapshot("different", id: 0)])
    }
}
