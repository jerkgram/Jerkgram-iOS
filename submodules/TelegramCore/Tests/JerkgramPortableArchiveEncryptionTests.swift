#if os(iOS)
import Foundation
import XCTest
import CryptoKit
import ZipArchive

final class JerkgramPortableArchiveEncryptionTests: XCTestCase {
    func testProtectedEnvelopeRoundTripAndFailurePreservesDestination() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appendingPathComponent("synthetic-payload")
        let archive = root.appendingPathComponent("encrypted")
        let restored = root.appendingPathComponent("restored")
        let failure = root.appendingPathComponent("failure")
        let data = Data("synthetic private archive fixture".utf8)
        try data.write(to: payload, options: .completeFileProtectionUntilFirstUserAuthentication)
        let recovery = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let incorrect = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let bound: UInt64 = 1024 * 1024
        func create(_ output: URL, _ code: String) -> Int32 {
            return payload.path.withCString { input in output.path.withCString { target in code.withCString { JerkgramCreateProtectedArchive(input, target, $0, bound) } } }
        }
        func restore(_ output: URL, _ code: String) -> Int32 {
            return archive.path.withCString { input in output.path.withCString { target in code.withCString { JerkgramOpenProtectedArchive(input, target, $0, bound) } } }
        }
        XCTAssertEqual(create(archive, recovery), 0)
        XCTAssertEqual(archive.path.withCString { JerkgramInspectProtectedArchive($0, bound) }, 1)
        XCTAssertNotEqual(restore(failure, incorrect), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failure.path))
        XCTAssertEqual(restore(restored, recovery), 0)
        XCTAssertEqual(try Data(contentsOf: restored), data)
        XCTAssertNotEqual(restore(restored, recovery), 0)
        XCTAssertEqual(try Data(contentsOf: restored), data)
    }
}
#endif
