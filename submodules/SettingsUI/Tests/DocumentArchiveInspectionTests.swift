import Foundation
import XCTest
import CryptoKit
@testable import SettingsUI

final class DocumentArchiveInspectionTests: XCTestCase {
    private let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    private func reader(version: Int = 2, copies: Int = 1, bytes: Int = 3, digest: String? = nil, cancelled: @escaping () -> Bool = { false }) throws -> DocumentArchiveReader {
        let entry: [String: Any] = ["relativePath": "one/file", "recordCount": 1, "uncompressedBytes": bytes, "sha256": digest ?? self.sha]
        let document: [String: Any] = ["schemaVersion": version, "accounts": [["payloads": Array(repeating: entry, count: copies)]]]
        let manifest = try JSONSerialization.data(withJSONObject: document)
        let reader = DocumentArchiveReader(cancelled: cancelled)
        XCTAssertTrue(reader.begin("manifest.json"))
        XCTAssertTrue(manifest.withUnsafeBytes { reader.append($0) })
        XCTAssertTrue(reader.end())
        return reader
    }

    private func consume(_ reader: DocumentArchiveReader, name: String = "one/file") {
        XCTAssertTrue(reader.begin(name))
        for part in ["a", "bc"] {
            XCTAssertTrue(Data(part.utf8).withUnsafeBytes { reader.append($0) })
        }
        XCTAssertTrue(reader.end())
    }

    func testSplitKnownVectorAndManifestLast() throws {
        let reader = try self.reader(digest: self.sha.uppercased())
        self.consume(reader)
        guard case let .inventoryMatched(2, 1, 3, hash) = reader.result() else { return XCTFail() }
        XCTAssertEqual(hash.count, 64)
        XCTAssertFalse(reader.begin("one/file"))
        let last = DocumentArchiveReader(cancelled: { false })
        self.consume(last)
        XCTAssertTrue(last.begin("manifest.json"))
        let empty = Data(#"{"schemaVersion":2,"accounts":[]}"#.utf8)
        XCTAssertTrue(empty.withUnsafeBytes { last.append($0) })
        XCTAssertTrue(last.end())
        XCTAssertEqual(last.result(), .failed)
    }

    func testExactMembershipCountSizeAndHash() throws {
        XCTAssertEqual(try self.reader().result(), .failed)
        let invalid = try [self.reader(copies: 2), self.reader(copies: 0), self.reader(bytes: 2), self.reader(digest: String(repeating: "a", count: 64))]
        for reader in invalid {
            self.consume(reader)
            XCTAssertEqual(reader.result(), .failed)
        }
        let extra = try self.reader()
        self.consume(extra)
        self.consume(extra, name: "extra")
        XCTAssertEqual(extra.result(), .failed)
    }

    func testDigestAcceptsMixedCaseAndRejectsTruncationOrTrailingData() throws {
        for invalid in [String(self.sha.dropLast()), self.sha + "0", "G" + String(self.sha.dropFirst()), "ß" + String(self.sha.dropFirst(2))] {
            let input = try self.reader(digest: invalid)
            self.consume(input)
            XCTAssertEqual(input.result(), .failed)
        }
        let input = try self.reader(digest: "BA78" + String(self.sha.dropFirst(4)))
        self.consume(input)
        guard case .inventoryMatched = input.result() else { return XCTFail() }
    }

    func testVersionCancellationAndLimits() throws {
        XCTAssertEqual(try self.reader(version: 4).result(), .unsupportedVersion)
        let cancelled = try self.reader(cancelled: { true })
        self.consume(cancelled)
        XCTAssertEqual(cancelled.result(), .failed)
        let reader = DocumentArchiveReader(cancelled: { false })
        XCTAssertTrue(reader.begin("manifest.json"))
        XCTAssertFalse(Data(count: 4 * 1024 * 1024 + 1).withUnsafeBytes { reader.append($0) })
        XCTAssertEqual(reader.result(), .failed)
        let many = try self.reader()
        for i in 0 ..< 257 {
            XCTAssertTrue(many.begin("part-\(i)"))
            XCTAssertTrue(many.end())
        }
        XCTAssertEqual(many.result(), .failed)
    }

    func testExpandedFileListAndBasicDescriptorsAreBothChecked() throws {
        for variant in ["ordinary", "duplicated", "omitted", "wrongHash"] {
            let reader = DocumentArchiveReader(cancelled: { false })
            self.consume(reader)
            self.consume(reader, name: "extra")
            let basic: [String: Any] = ["relativePath": "one/file", "uncompressedBytes": 3, "recordCount": 1,
                                         "sha256": variant == "wrongHash" ? "bad" : self.sha]
            var files: [[String: Any]] = [["relativePath": "one/file", "byteCount": 3, "sha256": self.sha]]
            if variant != "omitted" {
                files.append(["relativePath": variant == "duplicated" ? "one/file" : "extra", "byteCount": 3, "sha256": self.sha])
            }
            let document: [String: Any] = ["schemaVersion": 3, "account": ["payloads": [basic]], "files": files]
            let data = try JSONSerialization.data(withJSONObject: document)
            XCTAssertTrue(reader.begin("manifest.json"))
            XCTAssertTrue(data.withUnsafeBytes { reader.append($0) })
            XCTAssertTrue(reader.end())
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(reader.result(), variant == "ordinary" ? .inventoryMatched(version: 3, files: 2, bytes: 6, manifestSHA256: digest) : .failed)
        }
    }
}

extension DocumentArchiveInspectionTests {
    private func withJournal(_ body: (DocumentImportJournal, DocumentArchiveInspection) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = try self.reader()
        self.consume(reader)
        try body(DocumentImportJournal(directory: directory, owner: .init(recordId: -1, peerId: 7, isTesting: true)), reader.result())
    }

    func testInterruptedMarkerSurvivesReopenAndRejectsLateCompletion() throws {
        try self.withJournal { journal, inspection in
            XCTAssertNil(try journal.pending())
            XCTAssertThrowsError(try journal.beginConfirmed(.failed, replacing: nil))
            XCTAssertThrowsError(try journal.beginConfirmed(.unsupportedVersion, replacing: nil))
            let started = try journal.beginConfirmed(inspection, replacing: nil)
            let reopened = DocumentImportJournal(directory: journal.directory, owner: journal.owner)
            XCTAssertEqual(try reopened.pending(), started)
            XCTAssertThrowsError(try reopened.finish(started))
            XCTAssertThrowsError(try reopened.advance(started, to: .foldersApplied))
            XCTAssertThrowsError(try reopened.beginConfirmed(inspection, replacing: nil))
            let replacement = try reopened.beginConfirmed(inspection, replacing: started)
            XCTAssertNotEqual(started.operationId, replacement.operationId)
            XCTAssertThrowsError(try journal.advance(started, to: .storesApplied))
            let stored = try reopened.advance(replacement, to: .storesApplied)
            XCTAssertThrowsError(try journal.finish(stored))
            let finished = try journal.advance(stored, to: .foldersApplied)
            XCTAssertEqual(try reopened.pending(), finished)
            try reopened.finish(finished)
            XCTAssertThrowsError(try journal.finish(finished))
            XCTAssertNil(try journal.pending())
        }
    }

    func testMarkerOwnerCollisionDoesNotReplaceAnotherAccount() throws {
        try self.withJournal { journal, inspection in
            let first = try journal.beginConfirmed(inspection, replacing: nil)
            let collision = DocumentImportJournal(directory: journal.directory, owner: .init(recordId: -1, peerId: 8, isTesting: true))
            XCTAssertThrowsError(try collision.pending())
            XCTAssertThrowsError(try collision.beginConfirmed(inspection, replacing: first))
            let other = DocumentImportJournal(directory: journal.directory, owner: .init(recordId: -1, peerId: 7, isTesting: false))
            XCTAssertNil(try other.pending())
            _ = try other.beginConfirmed(inspection, replacing: nil)
            XCTAssertEqual(try journal.pending(), first)
        }
    }

    func testUnreadableMetadataNeverLooksLikeAnEmptySlot() throws {
        try self.withJournal { journal, inspection in
            let fs = FileManager.default
            _ = try journal.beginConfirmed(inspection, replacing: nil)
            let url = journal.directory.appendingPathComponent("test-ffffffffffffffff.json")
            for bytes in [Data(), Data("{}".utf8), Data(count: 4097)] {
                try bytes.write(to: url)
                XCTAssertThrowsError(try journal.pending())
                XCTAssertThrowsError(try journal.beginConfirmed(inspection, replacing: nil))
                XCTAssertEqual(try Data(contentsOf: url), bytes)
            }
            try fs.removeItem(at: url)
            try fs.createSymbolicLink(at: url, withDestinationURL: journal.directory.appendingPathComponent("missing"))
            XCTAssertThrowsError(try journal.pending())
            XCTAssertThrowsError(try journal.beginConfirmed(inspection, replacing: nil))
        }
    }
}
