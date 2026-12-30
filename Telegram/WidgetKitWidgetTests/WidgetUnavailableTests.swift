import Foundation
import BuildConfig
import Darwin
import WidgetKit
import XCTest
import SwiftSignalKit
import TelegramCore
@testable import WidgetExtensionLib

@available(iOS 14.0, *)
final class WidgetUnavailableTests: XCTestCase {
    func testPeerSelectionLooksUpEachPairOnceAndPreservesConfiguredOrder() {
        let selection = WidgetPeerSelection(identifiers: [nil, "invalid", "2:7", "-1:7", "2:9", "2:7", "2:-1", "1:2:3", "2:9223372036854775807"])
        XCTAssertEqual(selection.peersByAccount, [2: [7, 9], -1: [7]])
        XCTAssertEqual(selection.order.map { $0.0 }, [2, -1, 2, 2])
        XCTAssertEqual(selection.order.map { $0.1 }, [7, 7, 9, 7])
        XCTAssertTrue(WidgetPeerSelection(identifiers: []).order.isEmpty)
        let boundary = WidgetPeerSelection(identifiers: ["42:\(0x7_0000_0000)", "42:\(Int64(1) << 59)", "42:\((Int64(1) << 59) - 1)"])
        XCTAssertEqual(boundary.peersByAccount, [42: [(Int64(1) << 59) - 1]])
    }

    func testExtensionDoesNotInitializeOrMigrateTheAccount() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        XCTAssertNil(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path))
        XCTAssertFalse(fs.fileExists(atPath: root.path))
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appendingPathComponent(".tempkey")
        for size in [0, 32, 47, 49] {
            let fixture = Data(repeating: 3, count: size)
            try fixture.write(to: file)
            XCTAssertNil(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path))
            XCTAssertEqual(try Data(contentsOf: file), fixture)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path), [".tempkey"])
        }
        let fixture = Data(0 ..< 48)
        try fixture.write(to: file)
        let parameters = try XCTUnwrap(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path))
        XCTAssertEqual(parameters.key, fixture.prefix(32))
        XCTAssertEqual(parameters.salt, fixture.suffix(16))
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path), [".tempkey"])
    }

    func testExtensionRejectsBusyAndAliasedStorage() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appendingPathComponent(".tempkey")
        let alias = root.appendingPathComponent("alias")
        let fixture = Data(repeating: 7, count: 48)
        try fixture.write(to: file)
        let fd = open(root.appendingPathComponent(".tempkey.lock").path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return XCTFail("Could not prepare lock fixture") }
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertNil(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertNotNil(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path))
        try fs.linkItem(at: file, to: alias)
        XCTAssertNil(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path))
        try fs.removeItem(at: file)
        try fs.createSymbolicLink(at: file, withDestinationURL: alias)
        XCTAssertNil(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path))
        XCTAssertEqual(try Data(contentsOf: alias), fixture)
    }

    func testMainInitializationRefusesAmbiguousStateAndPreservesLegacyKey() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appendingPathComponent(".tempkey")
        let first = try XCTUnwrap(BuildConfig.deviceSpecificEncryptionParameters(root.path, baseAppBundleId: "fixture"))
        let stored = try Data(contentsOf: file)
        XCTAssertEqual(stored, first.key + first.salt)
        XCTAssertEqual(BuildConfig.deviceSpecificEncryptionParameters(root.path, baseAppBundleId: "fixture")?.salt, first.salt)
        let lock = open(root.appendingPathComponent(".tempkey.lock").path, O_RDWR)
        guard lock >= 0 else { return XCTFail("Missing lock") }
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        XCTAssertNil(BuildConfig.deviceSpecificEncryptionParameters(root.path, baseAppBundleId: "fixture"))
        XCTAssertEqual(try Data(contentsOf: file), stored)
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        for size in [0, 31, 33, 47, 49] {
            let fixture = Data(repeating: 5, count: size)
            try fixture.write(to: file)
            XCTAssertNil(BuildConfig.deviceSpecificEncryptionParameters(root.path, baseAppBundleId: "fixture"))
            XCTAssertEqual(try Data(contentsOf: file), fixture)
        }
        try fs.removeItem(at: file)
        for name in ["account-9", "accounts-metadata", ".tempkey.backup", "unknown-owner"] {
            let marker = root.appendingPathComponent(name)
            try fs.createDirectory(at: marker, withIntermediateDirectories: false)
            XCTAssertNil(BuildConfig.deviceSpecificEncryptionParameters(root.path, baseAppBundleId: "fixture"))
            XCTAssertFalse(fs.fileExists(atPath: file.path))
            try fs.removeItem(at: marker)
        }
        let alias = root.appendingPathComponent("legacy")
        try first.key.write(to: alias)
        try fs.createSymbolicLink(at: file, withDestinationURL: alias)
        XCTAssertNil(BuildConfig.deviceSpecificEncryptionParameters(root.path, baseAppBundleId: "fixture"))
        try fs.removeItem(at: file)
        try fs.moveItem(at: alias, to: file)
        let migrated = try XCTUnwrap(BuildConfig.deviceSpecificEncryptionParameters(root.path, baseAppBundleId: "fixture"))
        XCTAssertEqual(migrated.key, first.key)
        XCTAssertEqual(try Data(contentsOf: file), first.key + migrated.salt)
        XCTAssertEqual(BuildConfig.existingDeviceSpecificEncryptionParameters(root.path)?.salt, migrated.salt)
    }

    func testAccountResultSettlesEmptyFailureAndRepeatedEmissionOnce() {
        let cases: [(Signal<[ParsedPeer], AccountTransactionError>, Bool)] = [
            (.complete(), false),
            (.fail(.couldNotOpen), false),
            (.single([]), true),
            (.single([]) |> then(.single([])), true)
        ]
        for (signal, available) in cases {
            var values: [Bool] = []
            var completions = 0
            let disposable = widgetAccountResult(signal).start(next: { peers in
                values.append(peers != nil)
            }, completed: {
                completions += 1
            })
            XCTAssertEqual(values, [available])
            XCTAssertEqual(completions, 1)
            disposable.dispose()
        }
    }

    func testStalledAccountCompletesOnceAndReleasesItsRead() {
        let settled = self.expectation(description: "Unavailable account")
        let disposed = self.expectation(description: "Stop waiting for the provider")
        let stalled = Signal<[ParsedPeer], AccountTransactionError> { _ in
            return ActionDisposable { disposed.fulfill() }
        }
        let result = (combineLatest([widgetAccountResult(.single([])), widgetAccountResult(stalled, wait: 0.05)])
        |> take(1)).start(next: { values in
            XCTAssertEqual(values.count, 2)
            XCTAssertEqual(values[0]?.count, 0)
            XCTAssertNil(values[1])
            settled.fulfill()
        })
        self.wait(for: [settled, disposed], timeout: 3.0)
        result.dispose()
    }

    func testStorageNoticeUsesOnlyExtensionLocale() {
        let russian = StorageUnavailableText.message(language: "ru")
        XCTAssertTrue(russian.contains("недоступно"))
        XCTAssertEqual(StorageUnavailableText.message(language: "RU_ru"), russian)
        let english = StorageUnavailableText.message(language: "en")
        XCTAssertTrue(english.contains("unavailable"))
        XCTAssertEqual(StorageUnavailableText.message(language: "rug"), english)
    }

    func testUnavailableTimelineHasOneDatedEntryForBothWidgetFamilies() throws {
        let date = Date(timeIntervalSince1970: 12345)
        let timeline = SimpleEntry.storageUnavailableTimeline(at: date)
        XCTAssertEqual(timeline.entries.count, 1)
        let entry = try XCTUnwrap(timeline.entries.first)
        XCTAssertEqual(entry.date, date)
        guard case .storageUnavailable = getWidgetData(contents: entry.contents) else {
            return XCTFail("Missing storage must not produce an editable empty widget.")
        }
    }

    func testPreviewAndEmptyEntriesRemainDistinctFromStorageFailure() {
        guard case .preview = getWidgetData(contents: .preview) else {
            return XCTFail("The gallery must retain its native preview.")
        }
        guard case .empty = getWidgetData(contents: .recent) else {
            return XCTFail("An empty selection does not imply a storage failure.")
        }
    }
}
