import Foundation
import XCTest
@testable import Postbox

final class TempBoxDirectoryLeaseTests: XCTestCase {
    private let manager = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if self.manager.fileExists(atPath: self.root.path) {
            try self.manager.removeItem(at: self.root)
        }
    }

    func testCleanupIsIsolatedAndCannotAcquireAReusedPath() throws {
        let first = try XCTUnwrap(TempBoxDirectoryLease(basePath: self.root.path))
        let second = try XCTUnwrap(TempBoxDirectoryLease(basePath: self.root.path))
        let nested = URL(fileURLWithPath: first.path).appendingPathComponent("nested")
        try self.manager.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data([1]).write(to: nested.appendingPathComponent("file"))
        first.remove()
        XCTAssertFalse(self.manager.fileExists(atPath: first.path))
        XCTAssertTrue(self.manager.fileExists(atPath: second.path))
        try self.manager.createDirectory(atPath: first.path, withIntermediateDirectories: false)
        let replacement = URL(fileURLWithPath: first.path).appendingPathComponent("replacement")
        try Data([2]).write(to: replacement)
        first.remove()
        XCTAssertEqual(try Data(contentsOf: replacement), Data([2]))
        second.remove()
        XCTAssertEqual(try self.manager.contentsOfDirectory(atPath: self.root.path).count, 1)
    }

    func testCleanupPreservesBothTheMovedDirectoryAndAReplacementOrAlias() throws {
        for alias in [false, true] {
            let lease = try XCTUnwrap(TempBoxDirectoryLease(basePath: self.root.path))
            let original = URL(fileURLWithPath: lease.path, isDirectory: true)
            let prior = self.root.appendingPathComponent(UUID().uuidString)
            try Data([1]).write(to: original.appendingPathComponent("own"))
            try self.manager.moveItem(at: original, to: prior)
            if alias {
                try self.manager.createSymbolicLink(at: original, withDestinationURL: prior)
            } else {
                try self.manager.createDirectory(at: original, withIntermediateDirectories: false)
                try Data([2]).write(to: original.appendingPathComponent("foreign"))
            }
            lease.remove()
            XCTAssertEqual(try Data(contentsOf: prior.appendingPathComponent("own")), Data([1]))
            if alias {
                XCTAssertEqual(try self.manager.destinationOfSymbolicLink(atPath: original.path), prior.path)
            } else {
                XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("foreign")), Data([2]))
            }
        }
    }

    func testFailedAllocationDoesNotRegisterAFileAsScratch() throws {
        try Data([1]).write(to: self.root)
        XCTAssertNil(TempBoxDirectoryLease(basePath: self.root.path))
        XCTAssertEqual(try Data(contentsOf: self.root), Data([1]))
    }
}
