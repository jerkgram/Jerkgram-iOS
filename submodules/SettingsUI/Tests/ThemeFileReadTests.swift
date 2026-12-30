import Foundation
import XCTest
import TelegramPresentationData
@testable import SettingsUI

final class ThemeFileReadTests: XCTestCase {
    private let manager = FileManager.default
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var file: URL { directory.appendingPathComponent("Theme.tgios-theme") }

    override func setUpWithError() throws {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try manager.removeItem(at: directory)
    }

    func testNativeThemeRoundTripsWithinBudget() throws {
        for theme in [defaultPresentationTheme, defaultDarkPresentationTheme, defaultDarkTintedPresentationTheme, defaultDarkColorPresentationTheme] {
            let bytes = Data(try XCTUnwrap(encodePresentationTheme(theme)).utf8)
            XCTAssertLessThanOrEqual(bytes.count, maximumImportedThemeBytes)
            try bytes.write(to: file)
            let data = try readLocalThemeCopy(file, isCancelled: { false })
            XCTAssertNotNil(makePresentationTheme(data: data))
            try (Data(String(repeating: "#\n", count: 131073).utf8) + bytes).write(to: file)
            let compact = try readLocalThemeCopy(file, isCancelled: { false })
            XCTAssertNotNil(makePresentationTheme(data: compact))
        }
    }

    func testLargeCommentPrefixKeepsDefinition() throws {
        let name = Data("name: Пример\n  color: #123456".utf8)
        let comments = Data((String(repeating: "#\n", count: 131073) + " \t// skip: me\r\n# skip\u{2028}").utf8)
        try (comments + name).write(to: file)
        XCTAssertEqual(try readLocalThemeCopy(file, isCancelled: { false }), name)
        XCTAssertEqual(try Data(contentsOf: file), comments + name)
    }

    func testImportBoundaryBeforeDecoding() throws {
        let bytes = Data("a:".utf8) + Data(repeating: 32, count: maximumImportedThemeBytes - 2)
        try bytes.write(to: file)
        XCTAssertEqual(try? readLocalThemeCopy(file, isCancelled: { false }), bytes)
        try (bytes + Data([32])).write(to: file)
        let done = expectation(description: "size rejection")
        let token = readImportedThemeFile(file, decode: { _ -> String? in
            XCTFail("oversized input reached the decoder")
            return nil
        }).start(next: { value in
            XCTAssertEqual(value, .failure(.tooLarge))
            done.fulfill()
        })
        defer { token.dispose() }
        wait(for: [done], timeout: 3)
    }

    func testIndependentRawAndDefinitionBudgetsAndInvalidComment() throws {
        let term = Data("\nname: ok".utf8)
        for delta in [-1, 0, 1] {
            let bytes = Data(repeating: 35, count: maximumImportedDocumentBytes + delta - term.count) + term
            try bytes.write(to: file)
            if delta <= 0 {
                XCTAssertEqual(try readLocalThemeCopy(file, isCancelled: { false }), term.dropFirst())
            } else {
                XCTAssertThrowsError(try readLocalThemeCopy(file, isCancelled: { false })) {
                    XCTAssertEqual($0 as? ThemeImportError, .tooLarge)
                }
            }
            let body = Data("x:".utf8) + Data(repeating: 65, count: maximumImportedThemeBytes + delta - 2)
            try (Data("# note: x\n".utf8) + body).write(to: file)
            XCTAssertTrue((try? readLocalThemeCopy(file, isCancelled: { false })) == (delta <= 0 ? body : nil))
        }
        try (Data(repeating: 35, count: maximumImportedThemeBytes) + Data([255]) + term).write(to: file)
        XCTAssertThrowsError(try readLocalThemeCopy(file, isCancelled: { false })) {
            XCTAssertEqual($0 as? ThemeImportError, .unreadable)
        }
    }

    func testReplacedImportCannotPublishAfterDecodingStarts() throws {
        try Data("name: first".utf8).write(to: file)
        let started = expectation(description: "first worker")
        let release = DispatchSemaphore(value: 0)
        let old = expectation(description: "stale publication")
        old.isInverted = true
        let token = readImportedThemeFile(file, decode: { bytes -> Data? in
            started.fulfill()
            _ = release.wait(timeout: .now() + 2)
            return bytes
        }).start(next: { _ in old.fulfill() })
        wait(for: [started], timeout: 2)
        token.dispose()
        let second = Data("name: second".utf8)
        try second.write(to: file)
        let received = expectation(description: "replacement published")
        let fresh = readImportedThemeFile(file, decode: { $0 }).start(next: { value in
            XCTAssertEqual(value, .success(second))
            received.fulfill()
        })
        defer { fresh.dispose() }
        release.signal()
        wait(for: [received, old], timeout: 0.5)
    }

    func testReadsAllChunksWithoutEditingSelectedCopy() throws {
        let bytes = Data(String(repeating: "name: Пример\n", count: 10000).utf8)
        try bytes.write(to: file)
        XCTAssertEqual(try? readLocalThemeCopy(file, isCancelled: { false }), bytes)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testRejectsMissingEmptyNonRegularOrRemoteInput() throws {
        XCTAssertNil(try? readLocalThemeCopy(file, isCancelled: { false }))
        try Data().write(to: file)
        XCTAssertNil(try? readLocalThemeCopy(file, isCancelled: { false }))
        XCTAssertNil(try? readLocalThemeCopy(directory, isCancelled: { false }))
        XCTAssertNil(try? readLocalThemeCopy(try XCTUnwrap(URL(string: "https://example.invalid/never")), isCancelled: { false }))
        try Data([1]).write(to: file)
        var remote = try XCTUnwrap(URLComponents(url: file, resolvingAgainstBaseURL: false))
        remote.host = "example.invalid"
        XCTAssertNil(try? readLocalThemeCopy(try XCTUnwrap(remote.url), isCancelled: { false }))
        let link = directory.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(try? readLocalThemeCopy(link, isCancelled: { false }))
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
    }

    func testStopsBetweenChunksAndRejectsChangedCopy() throws {
        let original = Data(repeating: 1, count: 256 * 1024)
        try original.write(to: file)
        var calls = 0
        XCTAssertNil(try? readLocalThemeCopy(file, isCancelled: {
            calls += 1
            return calls == 3
        }))
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(try Data(contentsOf: file), original)
        for replacement in [Data([2]), Data(repeating: 3, count: original.count), original + Data([4])] {
            try original.write(to: file)
            calls = 0
            XCTAssertNil(try? readLocalThemeCopy(file, isCancelled: {
                calls += 1
                if calls == 3 {
                    do {
                        try replacement.write(to: self.file, options: .atomic)
                    } catch {
                        XCTFail("Could not replace fixture")
                    }
                }
                return false
            }))
            XCTAssertEqual(try Data(contentsOf: file), replacement)
        }
    }

    func testRejectsInPlaceChangeWithRestoredModificationDate() throws {
        let bytes = Data(repeating: 1, count: 128 * 1024)
        try bytes.write(to: file)
        let attributes = try manager.attributesOfItem(atPath: file.path)
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        var calls = 0
        let result = try? readLocalThemeCopy(file, isCancelled: {
            calls += 1
            if calls == 3 {
                do {
                    try writer.seek(toOffset: 65536)
                    try writer.write(contentsOf: Data([2]))
                    try self.manager.setAttributes([.modificationDate: modified], ofItemAtPath: self.file.path)
                } catch {
                    XCTFail("Could not change fixture in place")
                }
            }
            return false
        })
        XCTAssertGreaterThanOrEqual(calls, 3)
        XCTAssertNil(result)
    }

    func testDecodesOnWorkerAndPublishesOnMain() throws {
        let bytes = Data("name: Пример".utf8)
        try bytes.write(to: file)
        let received = expectation(description: "decoded result")
        let disposable = readImportedThemeFile(file, decode: { data -> String? in
            XCTAssertFalse(Thread.isMainThread)
            return String(data: data, encoding: .utf8)
        }).start(next: { name in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(name, .success("name: Пример"))
            received.fulfill()
        })
        defer { disposable.dispose() }
        wait(for: [received], timeout: 3.0)
    }
}
