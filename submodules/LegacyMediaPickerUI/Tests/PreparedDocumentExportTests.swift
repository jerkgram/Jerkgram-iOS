import Foundation
import XCTest
@testable import LegacyMediaPickerUI

final class PreparedDocumentExportTests: XCTestCase {
    private let manager = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let bytes = Data([1, 2, 3, 4])
    private var released = 0

    private func directory() throws -> URL {
        let url = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    override func tearDownWithError() throws {
        if manager.fileExists(atPath: root.path) {
            try manager.removeItem(at: root)
        }
    }

    private func prepare(_ source: URL, in staging: URL, name: String? = "Artist – Title", ext: String = "m4a") -> PreparedDocumentExport? {
        return PreparedDocumentExport(directory: staging, fileExtension: ext, expectedSize: Int64(bytes.count), releaseDirectory: {
            self.released += 1
            do {
                try self.manager.removeItem(at: staging)
            } catch {
                XCTFail("Could not release staging directory: \(error)")
            }
        }, write: { staged in
            return (try? self.manager.copyItem(at: source, to: staged)) != nil
        }, suggestedName: { staged in
            XCTAssertEqual(try? Data(contentsOf: staged), self.bytes)
            return name
        })
    }

    func testCopyOutSurvivesSourceRemovalAndCleanupWaitsForFinalOwner() throws {
        let source = try directory().appendingPathComponent("original")
        try bytes.write(to: source)
        let staging = try directory()
        var host = prepare(source, in: staging)
        var picker = host
        host = nil
        try manager.removeItem(at: source)
        let url = try XCTUnwrap(picker?.url)
        XCTAssertEqual(url.lastPathComponent, "Artist – Title.m4a")
        let destination = root.appendingPathComponent("destination")
        try manager.copyItem(at: url, to: destination)
        withExtendedLifetime(picker) { XCTAssertEqual(released, 0) }
        picker = nil
        XCTAssertEqual(released, 1)
        XCTAssertFalse(manager.fileExists(atPath: staging.path))
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testIndependentCancellationAndSameNameDoNotDamageCache() throws {
        let cache = try directory()
        let source = cache.appendingPathComponent("original")
        let sibling = cache.appendingPathComponent("Artist – Title.m4a")
        try bytes.write(to: source)
        try Data([42]).write(to: sibling)
        var first = prepare(source, in: try directory())
        let second = try XCTUnwrap(prepare(source, in: try directory()))
        let firstURL = try XCTUnwrap(first?.url)
        XCTAssertNotEqual(firstURL, second.url)
        first = nil
        XCTAssertEqual(released, 1)
        XCTAssertFalse(manager.fileExists(atPath: firstURL.path))
        XCTAssertEqual(try Data(contentsOf: second.url), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: sibling), Data([42]))
    }

    func testInvalidSourcesAndStagingFailureReleaseExactlyOnce() throws {
        let cache = try directory()
        let source = cache.appendingPathComponent("original")
        try bytes.write(to: source)
        let empty = cache.appendingPathComponent("empty")
        try Data().write(to: empty)
        let link = cache.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: source)
        let truncated = cache.appendingPathComponent("truncated")
        try Data([1]).write(to: truncated)
        let invalid = [cache, empty, link, truncated, cache.appendingPathComponent("missing")]
        for url in invalid {
            let staging = try directory()
            XCTAssertNil(prepare(url, in: staging))
            XCTAssertFalse(manager.fileExists(atPath: staging.path))
        }
        let collision = try directory()
        try Data([7]).write(to: collision.appendingPathComponent("audio.m4a"))
        XCTAssertNil(prepare(source, in: collision))
        XCTAssertEqual(released, invalid.count + 1)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testUnsafeMetadataFallsBackToAContainedFile() throws {
        let source = try directory().appendingPathComponent("original")
        try bytes.write(to: source)
        for name in ["", "../escape", "..", "/", "a\\b", ".hidden", "a\0b", "a\nb", "a\\\u{301}b", ".\u{301}hidden", String(repeating: "я", count: 128)] {
            let staging = try directory()
            let export = try XCTUnwrap(prepare(source, in: staging, name: name, ext: "../bad"))
            XCTAssertEqual(export.url.path, staging.appendingPathComponent("audio.mp3").path)
            XCTAssertEqual(try Data(contentsOf: export.url), bytes)
        }
    }

    func testRejectsSharedInodesAndCombiningMarkInExtension() throws {
        let source = try directory().appendingPathComponent("source")
        try bytes.write(to: source)
        let directory = try self.directory()
        XCTAssertNil(PreparedDocumentExport(directory: directory, fileExtension: "m4a", expectedSize: Int64(bytes.count), releaseDirectory: {
            self.released += 1
        }, write: { url in
            return (try? self.manager.linkItem(at: source, to: url)) != nil
        }, suggestedName: { _ in
            XCTFail("A shared file cannot reach metadata extraction")
            return nil
        }))
        XCTAssertEqual(self.released, 1)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        let export = try XCTUnwrap(prepare(source, in: try self.directory(), name: nil, ext: "a/\u{301}b"))
        XCTAssertEqual(export.url.lastPathComponent, "audio.mp3")
    }

    func testCancellationSkipsNextStageAndReleasesOnlyOnce() throws {
        for stop in 0...2 {
            var step = 0
            let staging = try directory()
            let export = PreparedDocumentExport(directory: staging, fileExtension: "m4a", expectedSize: Int64(bytes.count), releaseDirectory: {
                self.released += 1
                try? self.manager.removeItem(at: staging)
            }, isCancelled: {
                step == stop
            }, write: { url in
                step += 1
                return (try? self.bytes.write(to: url)) != nil
            }, suggestedName: { _ in
                step += 1
                return "Song"
            })
            XCTAssertNil(export)
            XCTAssertEqual(step, stop)
            XCTAssertEqual(released, stop + 1)
            XCTAssertFalse(manager.fileExists(atPath: staging.path))
        }
    }

    func testPickerRejectsOriginalFileMovedIntoReplacementDirectory() throws {
        let source = try directory().appendingPathComponent("source")
        try bytes.write(to: source)
        let staging = try directory()
        let export = try XCTUnwrap(prepare(source, in: staging))
        let moved = root.appendingPathComponent("old")
        try manager.moveItem(at: staging, to: moved)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        try manager.moveItem(at: moved.appendingPathComponent(export.url.lastPathComponent), to: export.url)
        XCTAssertFalse(export.isReadyForExport)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testInPlaceEditCannotReuseLeaseByRestoringTheModificationDate() throws {
        let source = try directory().appendingPathComponent("source")
        try bytes.write(to: source)
        let export = try XCTUnwrap(prepare(source, in: try directory()))
        let attributes = try manager.attributesOfItem(atPath: export.url.path)
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let handle = try FileHandle(forWritingTo: export.url)
        try handle.write(contentsOf: Data(bytes.reversed()))
        try handle.close()
        try manager.setAttributes([.modificationDate: modified], ofItemAtPath: export.url.path)
        XCTAssertFalse(export.isReadyForExport)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testRejectsSameLengthReplacementWithOriginalTimestamp() throws {
        let source = try directory().appendingPathComponent("original")
        try bytes.write(to: source)
        let export = try XCTUnwrap(prepare(source, in: try directory()))
        let attributes = try manager.attributesOfItem(atPath: export.url.path)
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        // Keep the first inode alive while replacing its directory entry.
        try manager.moveItem(at: export.url, to: root.appendingPathComponent("previous"))
        try Data(bytes.reversed()).write(to: export.url)
        try manager.setAttributes([.modificationDate: modified], ofItemAtPath: export.url.path)
        XCTAssertFalse(export.isReadyForExport)
    }

    func testRevalidatesAfterMetadataAndBeforePickerHandoff() throws {
        let staging = try directory()
        XCTAssertNil(PreparedDocumentExport(directory: staging, fileExtension: "m4a", expectedSize: Int64(bytes.count), releaseDirectory: {
            self.released += 1
        }, write: { url in
            return (try? self.bytes.write(to: url)) != nil
        }, suggestedName: { url in
            try? Data().write(to: url)
            return "Song"
        }))
        XCTAssertEqual(released, 1)
        let source = try directory().appendingPathComponent("original")
        try bytes.write(to: source)
        let export = try XCTUnwrap(prepare(source, in: try directory()))
        XCTAssertTrue(export.isReadyForExport)
        try Data([1]).write(to: export.url)
        XCTAssertFalse(export.isReadyForExport)
        try manager.removeItem(at: export.url)
        try manager.createSymbolicLink(at: export.url, withDestinationURL: source)
        XCTAssertFalse(export.isReadyForExport)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
}
