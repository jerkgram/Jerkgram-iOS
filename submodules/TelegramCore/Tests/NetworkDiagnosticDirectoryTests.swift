import Foundation
import XCTest
@testable import TelegramCore

final class AppGroupStorageDirectoryTests: XCTestCase {
    func testFreshAndRepeatedSetupNeverCleansTheSharedParent() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let sibling = base.appendingPathComponent("another-owner")
        try fs.createDirectory(at: sibling, withIntermediateDirectories: true)
        let bytes = Data("preserve".utf8)
        let marker = sibling.appendingPathComponent("payload")
        try bytes.write(to: marker)
        let root = base.appendingPathComponent("telegram-data")
        var opened: [String] = []
        func attempt(create: Bool, policy: (String) throws -> Bool) -> AppGroupStorageFailure? {
            let result = prepareAppGroupRoot(base.path, createIfMissing: create, excludeFromBackup: policy)
            switch result {
            case let .success(path): opened.append(path); return nil
            case let .failure(reason): return reason
            }
        }
        XCTAssertEqual(attempt(create: false) { _ in true }, .unavailable)
        XCTAssertFalse(fs.fileExists(atPath: root.path))
        XCTAssertEqual(attempt(create: true) { _ in false }, .backupExclusion)
        XCTAssertEqual(attempt(create: false) { _ in throw CocoaError(.fileReadNoPermission) }, .backupExclusion)
        XCTAssertTrue(opened.isEmpty)
        for _ in 0 ..< 2 {
            XCTAssertNil(attempt(create: false) { _ in true })
            #if os(iOS) && !targetEnvironment(simulator)
            XCTAssertEqual(try preparedAppGroupRoot(base.path).get(), root.path)
            XCTAssertTrue(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            #endif
        }
        XCTAssertEqual(attempt(create: false) { _ in
            try fs.moveItem(at: root, to: base.appendingPathComponent("previous"))
            try fs.createDirectory(at: root, withIntermediateDirectories: false)
            return true
        }, .identity)
        try fs.removeItem(at: root)
        try fs.createSymbolicLink(at: root, withDestinationURL: sibling)
        XCTAssertEqual(attempt(create: true) { _ in XCTFail("alias reached policy"); return true }, .identity)
        XCTAssertEqual(opened, [root.path, root.path])
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
    }
}

final class NetworkDiagnosticDirectoryTests: XCTestCase {
    private func failureLine(sequence: Int64 = 1) throws -> Data {
        let record = NetworkFailureRecord(
            schema: NetworkTelemetry.schema, sequence: sequence, hour: 0, uptime: 1,
            engine: "offline", variant: nil, role: .main, datacenter: 0, method: "fixture",
            failure: .client, code: 400, error: "FIXTURE", duration: 1, spannedSuspension: false,
            retries: 0, floodWait: 0, serverErrors: 0, requestBytes: 16, expectedBytes: 16,
            cellular: nil, viaProxy: false, userOnline: nil, connection: [], drops: nil, sinceOnline: nil,
            inFlight: nil, latencyP50: nil, latencyP90: nil, latencySamples: 0, mainLatencyP50: nil,
            mainLatencyP90: nil, uplinkRate: nil, downlinkRate: nil, layer: 1, app: "fixture", system: "test")
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(record)
        line.append(10)
        return line
    }

    func testConcurrentInactiveChecksKeepUnknownBytesAndRecheckReplacement() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let root = base.appendingPathComponent("network-telemetry")
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("failures.jsonl")
        let bytes = try self.failureLine()
        let unknown = Data(repeating: 0x78, count: bytes.count)
        try unknown.write(to: file)
        DispatchQueue.concurrentPerform(iterations: 24) { _ in
            NetworkTelemetry.removeInactiveStorage(directory: root.path)
        }
        XCTAssertEqual(try Data(contentsOf: file), unknown)
        try bytes.write(to: file, options: .atomic)
        NetworkTelemetry.removeInactiveStorage(directory: root.path)
        XCTAssertFalse(fs.fileExists(atPath: file.path))
    }

    func testCleanupConfirmsBothTheSchemaAndAnInactiveOwner() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let root = base.appendingPathComponent("network-telemetry")
        NetworkTelemetry.removeInactiveStorage(directory: root.path)
        XCTAssertFalse(fs.fileExists(atPath: root.path))
        let state = root.appendingPathComponent("state.json")
        let failures = root.appendingPathComponent("failures.jsonl")
        let unknown = root.appendingPathComponent("other.json")
        let bytes = try self.failureLine()
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        try bytes.write(to: unknown)
        try bytes.write(to: failures)
        do {
            let current = NetworkTelemetry.shared(directory: root.path, layer: 1, app: "fixture", system: "test", variant: nil)
            current.sessionReset()
            current.writeSummary()
            current.waitForStore()
            NetworkTelemetry.removeInactiveStorage(directory: root.path)
            XCTAssertTrue(fs.fileExists(atPath: state.path))
            XCTAssertEqual(try Data(contentsOf: failures), bytes)
            XCTAssertEqual(current.pendingFailures.map(\.sequence), [1])
        }
        NetworkTelemetry.removeInactiveStorage(directory: root.path)
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path), ["other.json"])
        XCTAssertEqual(try Data(contentsOf: unknown), bytes)
    }

    func testCleanupPreservesIncompleteOrUnknownContentEvenUnderKnownNames() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let root = base.appendingPathComponent("network-telemetry")
        let owner = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
        let unknown = Data(#"{"schema":1,"other":"unrelated"}"#.utf8)
        try owner.replace(unknown, in: .state)
        let line = try self.failureLine()
        let withExtraField = Data(#"{"other":"unrelated","#.utf8) + line.dropFirst()
        for bytes in [line.dropLast(), line + unknown, withExtraField] {
            try owner.replace(bytes, in: .failures)
            NetworkTelemetry.removeInactiveStorage(directory: root.path)
            XCTAssertEqual(owner.contents(.failures), bytes)
            XCTAssertEqual(owner.contents(.state), unknown)
        }
    }

    func testUnknownQueuesNeverResumeOrReplayAfterCommit() throws {
        let fs = FileManager.default
        let line = try self.failureLine()
        for bytes in [line + Data("unfinished".utf8), line + (try failureLine(sequence: .max)),
                      line.dropLast() + Data(" \n".utf8), Data(#"{"future":1,"#.utf8) + line.dropFirst()] {
            let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? fs.removeItem(at: base) }
            let owner = try XCTUnwrap(NetworkDiagnosticDirectory(base.path))
            try owner.replace(bytes, in: .failures)
            let unknown = Data("invalid".utf8)
            try owner.replace(unknown, in: .state)
            for _ in 0 ..< 2 {
                let current = NetworkTelemetry(directory: base.path, layer: 1, app: "fixture", system: "test", variant: nil)
                XCTAssertTrue(current.pendingFailures.isEmpty)
                current.sessionReset()
                current.commit(report: current.takeReport(maxFailures: 1))
                current.waitForStore()
                XCTAssertEqual(owner.contents(.failures), bytes)
                XCTAssertEqual(owner.contents(.state), unknown)
            }
        }
    }

    func testNoncanonicalStateIsNotAdoptedAndCanonicalQueueIsConsumed() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let owner = try XCTUnwrap(NetworkDiagnosticDirectory(base.path))
        func openRecorder() -> NetworkTelemetry {
            return NetworkTelemetry(directory: base.path, layer: 1, app: "fixture", system: "test", variant: nil)
        }
        let first = openRecorder()
        first.sessionReset()
        first.writeSummary()
        first.waitForStore()
        let altered = try XCTUnwrap(owner.contents(.state)) + Data([32])
        try owner.replace(altered, in: .state)
        try owner.replace(try failureLine(), in: .failures)
        let second = openRecorder()
        second.sessionReset()
        XCTAssertEqual(second.makeReport(maxFailures: 0).summaries.last?.connection.sessionResets, 1)
        XCTAssertEqual(second.pendingFailures.map(\.sequence), [1])
        second.commit(report: second.takeReport(maxFailures: 1))
        second.waitForStore()
        XCTAssertTrue(openRecorder().pendingFailures.isEmpty)
        XCTAssertEqual(owner.contents(.state), altered)
    }

    func testInvalidStoredCountersDoNotEnterTheLiveRecorder() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = try XCTUnwrap(NetworkDiagnosticDirectory(base.path))
        do {
            let first = NetworkTelemetry.shared(directory: base.path, layer: 1, app: "fixture", system: "test", variant: nil)
            first.sessionReset()
            first.writeSummary()
            first.waitForStore()
        }
        let original = try XCTUnwrap(owner.contents(.state))
        let damaged = String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: #""session_resets":1"#, with: #""session_resets":2147483647"#)
        let corrupt = Data(damaged.utf8)
        XCTAssertNotEqual(corrupt, original)
        try owner.replace(corrupt, in: .state)
        let reopened = NetworkTelemetry.shared(directory: base.path, layer: 1, app: "fixture", system: "test", variant: nil)
        reopened.sessionReset()
        reopened.writeSummary()
        reopened.waitForStore()
        XCTAssertEqual(reopened.makeReport(maxFailures: 0).summaries.last?.connection.sessionResets, 1)
        XCTAssertEqual(owner.contents(.state), corrupt)
    }

    func testSequenceOrderGatesResumeMutationAndCleanup() throws {
        for sequence: [Int64] in [[2, 1], [1, 1], [1, 3, 2], [1, 3, 3], [0, 1], [1, 2], [1, 3], [9, 12, 72]] {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: base) }
            let root = base.appendingPathComponent("network-telemetry")
            let owner = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
            let bytes = try sequence.map { try self.failureLine(sequence: $0) }.reduce(Data(), +)
            try owner.replace(bytes, in: .failures)
            func open() -> NetworkTelemetry {
                NetworkTelemetry(directory: root.path, layer: 1, app: "fixture", system: "test", variant: nil)
            }
            let valid = sequence.first! > 0 && zip(sequence, sequence.dropFirst()).allSatisfy { $0 < $1 }
            do {
                let current = open()
                XCTAssertEqual(current.pendingFailures.map(\.sequence), valid ? sequence : [])
                let report = current.takeReport(maxFailures: 1)
                XCTAssertEqual(report.failures.map(\.sequence), valid ? [sequence[0]] : [])
                current.commit(report: report)
                current.commit(report: report)
                current.writeSummary()
                current.waitForStore()
            }
            let remaining = valid ? Array(sequence.dropFirst()) : []
            XCTAssertEqual(open().pendingFailures.map(\.sequence), remaining)
            if !valid {
                XCTAssertEqual(owner.contents(.failures), bytes)
                NetworkTelemetry.removeInactiveStorage(directory: root.path)
                XCTAssertEqual(owner.contents(.failures), bytes)
            }
        }
    }

    func testAcknowledgementIsLocalAndCannotDropAnotherRecordersEntries() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let owner = try XCTUnwrap(NetworkDiagnosticDirectory(base.path))
        let bytes = try self.failureLine(sequence: 4) + self.failureLine(sequence: 11)
        try owner.replace(bytes, in: .failures)
        func open() -> NetworkTelemetry {
            NetworkTelemetry(directory: base.path, layer: 1, app: "fixture", system: "test", variant: nil)
        }
        let stale = open().makeReport(maxFailures: 2)
        let current = open()
        current.commit(report: stale)
        current.waitForStore()
        XCTAssertEqual(current.pendingFailures.map(\.sequence), [4, 11])
        XCTAssertEqual(owner.contents(.failures), bytes)
        let first = current.makeReport(maxFailures: 1)
        let both = current.takeReport(maxFailures: 2)
        current.commit(report: both)
        current.commit(report: first)
        current.waitForStore()
        XCTAssertTrue(open().pendingFailures.isEmpty)
    }

    func testConcurrentOpeningPublishesOneRecorderPerDirectory() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let lock = NSLock()
        var references: [NetworkTelemetry] = []
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            let root = base.appendingPathComponent(String(index % 3))
            let current = NetworkTelemetry.shared(directory: root.path, layer: 1, app: "fixture", system: "test", variant: nil)
            lock.lock()
            references.append(current)
            lock.unlock()
        }
        XCTAssertEqual(Set(references.map(ObjectIdentifier.init)).count, 3)
    }

    func testQueuedSnapshotCompletesBeforeAnotherRecorderReopens() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        func openRecorder() -> NetworkTelemetry {
            return NetworkTelemetry.shared(directory: base.path, layer: 1, app: "fixture", system: "test", variant: nil)
        }
        for _ in 0 ..< 20 {
            let current = openRecorder()
            current.sessionReset()
            current.writeSummary()
        }
        let reopened = openRecorder()
        XCTAssertEqual(reopened.makeReport(maxFailures: 0).summaries.last?.connection.sessionResets, 20)
        reopened.waitForStore()
    }

    func testAnUnrelatedFileInstalledAfterAWriteIsPreserved() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let current = NetworkTelemetry.shared(directory: base.path, layer: 1, app: "fixture", system: "test", variant: nil)
        let state = base.appendingPathComponent("state.json")
        current.sessionReset()
        current.writeSummary()
        current.waitForStore()
        let unrelated = Data(repeating: 5, count: try Data(contentsOf: state).count)
        try unrelated.write(to: state, options: .atomic)
        current.sessionReset()
        current.writeSummary()
        current.waitForStore()
        XCTAssertEqual(try Data(contentsOf: state), unrelated)
    }

    func testAuthorizationIsCheckedOnThePinnedFileBeforeMutation() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = try XCTUnwrap(NetworkDiagnosticDirectory(base.path))
        let original = try self.failureLine()
        try directory.replace(original, in: .failures)
        XCTAssertNil(directory.appendDescriptor(authorized: { false }))
        XCTAssertThrowsError(try directory.replace(Data(), in: .failures, authorized: { false }))
        XCTAssertEqual(directory.contents(.failures), original)
    }

    func testOversizedSparseFilesStopReadsAndAppends() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let owner = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
        let file = root.appendingPathComponent("failures.jsonl")
        let fd = try XCTUnwrap(owner.appendDescriptor())
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let size = NetworkDiagnosticDirectory.maximumFileBytes + 1
        try writer.truncate(atOffset: UInt64(size))
        try writer.close()
        XCTAssertNil(owner.contents(.failures))
        XCTAssertNil(owner.appendDescriptor())
        XCTAssertThrowsError(try owner.replace(Data(), in: .failures))
        XCTAssertEqual(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
    }

    func testFreshAppendAtomicReplaceAndReopen() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let directory = try XCTUnwrap(NetworkDiagnosticDirectory(path.path))
        let first = Data("first\n".utf8)
        let second = Data("second\n".utf8)
        try directory.replace(first, in: .failures)
        let append = FileHandle(fileDescriptor: try XCTUnwrap(directory.appendDescriptor()), closeOnDealloc: true)
        try append.write(contentsOf: second)
        try append.close()
        XCTAssertEqual(directory.contents(.failures), first + second)
        try directory.replace(second, in: .failures)
        try directory.replace(first, in: .state)
        let reopened = try XCTUnwrap(NetworkDiagnosticDirectory(path.path))
        XCTAssertEqual(reopened.contents(.failures), second)
        XCTAssertEqual(reopened.contents(.state), first)
        #if os(iOS)
        for file in [path, path.appendingPathComponent("failures.jsonl"), path.appendingPathComponent("state.json")] {
            XCTAssertTrue(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
        #endif
    }

    func testNoReadsWritesOrCleanupThroughAliasesOrReplacedDirectory() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let root = base.appendingPathComponent("network-telemetry")
        let owner = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
        let outside = base.appendingPathComponent("unrelated")
        let alias = root.appendingPathComponent("failures.jsonl")
        let bytes = Data([4, 2])
        try bytes.write(to: outside)
        try fs.createSymbolicLink(at: alias, withDestinationURL: outside)
        XCTAssertNil(owner.appendDescriptor())
        XCTAssertNil(owner.contents(.failures))
        XCTAssertNil(NetworkDiagnosticDirectory(root.path))
        XCTAssertThrowsError(try owner.replace(Data(), in: .failures))
        try fs.removeItem(at: alias)
        try fs.linkItem(at: outside, to: alias)
        XCTAssertNil(owner.appendDescriptor())
        try fs.moveItem(at: root, to: base.appendingPathComponent("old"))
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        XCTAssertNil(owner.appendDescriptor())
        XCTAssertThrowsError(try owner.replace(Data(), in: .state))
        XCTAssertEqual(try Data(contentsOf: outside), bytes)
    }

    func testReplacedRootCannotReceivePreviouslyScheduledWrites() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let root = base.appendingPathComponent("current")
        let old = base.appendingPathComponent("previous")
        let first = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
        try first.replace(Data([1]), in: .state)
        try fs.moveItem(at: root, to: old)
        let second = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
        try second.replace(Data([2]), in: .state)
        XCTAssertThrowsError(try first.replace(Data([3]), in: .state))
        XCTAssertNil(first.contents(.state))
        XCTAssertEqual(second.contents(.state), Data([2]))
        XCTAssertEqual(try Data(contentsOf: old.appendingPathComponent("state.json")), Data([1]))
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path), ["state.json"])
    }

    #if os(iOS) && !targetEnvironment(simulator)
    func testReplacingProtectedFilePreservesItsProtectionClass() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        for protection in [FileProtectionType.complete, .completeUnlessOpen] {
            let directory = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
            let url = root.appendingPathComponent("state.json")
            try directory.replace(Data([1]), in: .state)
            try fs.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
            let reopened = try XCTUnwrap(NetworkDiagnosticDirectory(root.path))
            try reopened.replace(Data([2]), in: .state)
            XCTAssertEqual(try fs.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType, protection)
        }
    }
    #endif
}
