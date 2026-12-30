import XCTest
import UIKit
@testable import LegacyMediaPickerUI

final class DocumentPickerPresentationTests: XCTestCase {
    private var time: Double = 100.0

    // Each test that holds a picker keeps it alive to its end (`withExtendedLifetime`): an optimized build may
    // release a local after its last use, and a released picker counts as lost at once.
    private func makePresentation() -> DocumentPickerPresentation {
        return DocumentPickerPresentation(now: { [unowned self] in self.time })
    }

    // Before the picker is asked for, the host is still animating in and is legitimately alone on screen.
    func testNotLostBeforePresentationIsRequested() {
        let presentation = self.makePresentation()
        self.time += 10.0
        XCTAssertFalse(presentation.isLost)
    }

    // UIKit holds a document picker's presentation back for up to 3 s, until its remote view is ready: the picker
    // is then neither presented nor in a window, yet it will appear. Cancelling it then would drop the user's pick.
    func testNotLostWhileUIKitMayStillPresentIt() {
        let picker = UIViewController()
        let presentation = self.makePresentation()
        presentation.presentationRequested(picker: picker)
        XCTAssertFalse(presentation.isLost)
        self.time += 3.0
        XCTAssertFalse(presentation.isLost)
        withExtendedLifetime(picker) {}
    }

    // Past that limit, a picker still neither presented nor in a window is not going to appear (#40), and the
    // invisible host would block the app.
    func testLostWhenNotOnScreenPastThePresentationLimit() {
        let picker = UIViewController()
        let presentation = self.makePresentation()
        presentation.presentationRequested(picker: picker)
        self.time += DocumentPickerPresentation.presentationDelayLimit
        XCTAssertTrue(presentation.isLost)
        withExtendedLifetime(picker) {}
    }

    // A cancelled presentation releases the picker (UIKit holds one it will still present), so it is lost at once:
    // this is the app lock dismissing what the root presents while the picker is held back.
    func testLostAtOnceWhenRequestedPickerWasReleased() {
        let presentation = self.makePresentation()
        autoreleasepool {
            let picker = UIViewController()
            presentation.presentationRequested(picker: picker)
        }
        XCTAssertTrue(presentation.isLost)
    }

    // No test puts the picker in a window: a `UIWindow` in this hostless test process traps at exit, when
    // UIKit invalidates its screen-based scene.

    // A picker closing normally leaves the window before its delegate reports the pick; the host leaves through
    // the picker's `viewDidDisappear` then, and must not turn the pick into a cancellation.
    func testNotLostOnceDisappeared() {
        let picker = UIViewController()
        let presentation = self.makePresentation()
        presentation.presentationRequested(picker: picker)
        presentation.pickerDidDisappear()
        self.time += 10.0
        XCTAssertFalse(presentation.isLost)
        XCTAssertTrue(presentation.finish())
        withExtendedLifetime(picker) {}
    }

    func testNotLostOnceFinished() {
        let picker = UIViewController()
        let presentation = self.makePresentation()
        presentation.presentationRequested(picker: picker)
        XCTAssertTrue(presentation.finish())
        self.time += 10.0
        XCTAssertFalse(presentation.isLost)
        withExtendedLifetime(picker) {}
    }

    // Delivering the outcome a second time (a late delegate call after the host gave up) must be refused.
    func testFinishesOnlyOnce() {
        let presentation = self.makePresentation()
        XCTAssertTrue(presentation.finish())
        XCTAssertFalse(presentation.finish())
    }

    @MainActor
    func testNativeCopyOutOwnsLeaseAndRejectsDetachedOrigin() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        var released = 0
        try autoreleasepool {
            var source = PreparedDocumentExport(directory: directory, fileExtension: "m4a", expectedSize: 1, releaseDirectory: {
                released += 1
            }, write: { url in
                return (try? Data([1]).write(to: url)) != nil
            }, suggestedName: { _ in nil })
            XCTAssertFalse(try XCTUnwrap(source).requestPresentation(from: UIViewController(), dark: false))
            var received: [[URL]] = []
            let picker = try XCTUnwrap(PreparedExportPicker.make(source: try XCTUnwrap(source), dark: true, completion: { urls in
                received.append(urls)
            }))
            XCTAssertNil(PreparedExportPicker.make(source: try XCTUnwrap(source), dark: false))
            source = nil
            XCTAssertEqual(picker.overrideUserInterfaceStyle, .dark)
            XCTAssertTrue(picker.delegate === picker)
            picker.documentPickerWasCancelled(picker)
            picker.documentPicker(picker, didPickDocumentsAt: [directory])
            XCTAssertEqual(received, [[]])
            withExtendedLifetime(picker) { XCTAssertEqual(released, 0) }
        }
        XCTAssertEqual(released, 1)
    }

    @MainActor
    func testDisappearanceDoesNotReleaseSourceBeforeLateResult() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        var released = 0
        var results: [[URL]] = []
        let destination = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try autoreleasepool {
            var source = PreparedDocumentExport(directory: directory, fileExtension: "m4a", expectedSize: 3, releaseDirectory: {
                released += 1
                try? manager.removeItem(at: directory)
            }, write: { url in
                return (try? Data([1, 2, 3]).write(to: url)) != nil
            }, suggestedName: { _ in nil })
            let url = try XCTUnwrap(source?.url)
            let picker = try XCTUnwrap(PreparedExportPicker.make(source: try XCTUnwrap(source), dark: false) {
                results.append($0)
            })
            source = nil
            picker.viewDidDisappear(false)
            XCTAssertTrue(results.isEmpty)
            XCTAssertEqual(released, 0)
            XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
            picker.documentPicker(picker, didPickDocumentsAt: [destination])
            picker.documentPickerWasCancelled(picker)
            XCTAssertEqual(results, [[destination]])
            try withExtendedLifetime(picker) {
                XCTAssertEqual(released, 0)
                let bytes = try Data(contentsOf: url)
                XCTAssertEqual(bytes, Data([1, 2, 3]))
            }
        }
        XCTAssertEqual(released, 1)
        XCTAssertFalse(manager.fileExists(atPath: directory.path))
    }

    @MainActor
    func testOutstandingExportWithdrawnAfterPermissionChange() throws {
        // A live restriction may arrive while Files is still presented.
        // Neither a late success nor a late cancel can supersede withdrawal.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var pendingSource = PreparedDocumentExport(directory: scratch, fileExtension: "zip", expectedSize: 1,
            releaseDirectory: { try? FileManager.default.removeItem(at: scratch) },
            write: { (try? Data([1]).write(to: $0)) != nil }, suggestedName: { _ in nil })
        let pending = PreparedExportPresentation()
        let revoked = try XCTUnwrap(PreparedExportPicker.make(source: try XCTUnwrap(pendingSource), dark: false, presentation: pending) { _ in
            XCTFail("Delivered after permission was withdrawn")
        })
        pendingSource = nil
        pending.revoke()
        pending.revoke()
        XCTAssertTrue(revoked.revoked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        revoked.documentPicker(revoked, didPickDocumentsAt: [scratch])
        revoked.documentPickerWasCancelled(revoked)
    }

    @MainActor
    func testNativeResultCanReenterWithoutDoubleDelivery() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let source = try XCTUnwrap(PreparedDocumentExport(directory: directory, fileExtension: "m4a", expectedSize: 1, releaseDirectory: {}, write: {
            (try? Data([1]).write(to: $0)) != nil
        }, suggestedName: { _ in nil }))
        var received: [[URL]] = []
        weak var activePicker: PreparedExportPicker?
        let picker = try XCTUnwrap(PreparedExportPicker.make(source: source, dark: false, completion: { urls in
            received.append(urls)
            if let activePicker { activePicker.documentPickerWasCancelled(activePicker) }
        }))
        activePicker = picker
        let destination = directory.appendingPathComponent("copy.m4a")
        picker.documentPicker(picker, didPickDocumentsAt: [destination])
        picker.documentPickerWasCancelled(picker)
        XCTAssertEqual(received, [[destination]])
        XCTAssertTrue(manager.fileExists(atPath: source.url.path))
    }
}
