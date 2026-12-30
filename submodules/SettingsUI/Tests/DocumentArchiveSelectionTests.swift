import Foundation
import SwiftSignalKit
import XCTest
@testable import SettingsUI

final class DocumentArchiveSelectionTests: XCTestCase {
    private let document = URL(fileURLWithPath: "/synthetic/selection.zip")

    @MainActor
    func testDelegateCancellationLateReplyAndLostPresentation() throws {
        let selection = DocumentArchiveSelection(inspect: { _ in
            XCTFail("No copy was admitted")
            return .complete()
        })
        var outcomes: [DocumentArchiveSelection.Result] = []
        let first = try XCTUnwrap(selection.begin { outcomes.append($0) })
        XCTAssertNil(selection.begin { _ in XCTFail() })
        first([])
        // A presentation abandoned by its host has no result.
        XCTAssertNotNil(selection.begin { _ in XCTFail() })
        let second = try XCTUnwrap(selection.begin { outcomes.append($0) })
        first([self.document])
        XCTAssertNil(selection.begin { _ in XCTFail() })
        second([self.document, self.document])
        let third = try XCTUnwrap(selection.begin { outcomes.append($0) })
        third([try XCTUnwrap(URL(string: "https://example.invalid/a.zip"))])
        XCTAssertEqual(outcomes, [.cancelled, .inspected(.failed), .inspected(.failed)])
    }

    @MainActor
    func testCancellationDisposesOnlyCurrentReadAndIgnoresLateEvents() throws {
        var callbacks: [(DocumentArchiveInspection) -> Void] = []
        var disposed = 0
        let selection = DocumentArchiveSelection(inspect: { _ in
            return Signal { subscriber in
                callbacks.append { subscriber.putNext($0) }
                return ActionDisposable { disposed += 1 }
            }
        })
        var outcomes: [DocumentArchiveSelection.Result] = []
        let first = try XCTUnwrap(selection.begin { outcomes.append($0) })
        first([self.document])
        first([])
        XCTAssertNil(selection.begin { _ in XCTFail() })
        selection.cancel()
        XCTAssertEqual(disposed, 1)
        let second = try XCTUnwrap(selection.begin { outcomes.append($0) })
        second([self.document])
        callbacks[0](.unsupportedVersion)
        callbacks[1](.failed)
        callbacks[1](.unsupportedVersion)
        XCTAssertEqual(outcomes, [.inspected(.failed)])
        XCTAssertEqual(disposed, 2)
    }

    @MainActor
    func testSynchronousCompletionCannotCancelReentrantSelection() throws {
        let selection = DocumentArchiveSelection(inspect: { _ in .complete() })
        var next: (([URL]) -> Void)?
        let receive = try XCTUnwrap(selection.begin { result in
            XCTAssertEqual(result, .inspected(.failed))
            next = selection.begin { _ in XCTFail() }
        })
        receive([self.document])
        XCTAssertNotNil(next)
        XCTAssertNil(selection.begin { _ in XCTFail() })
        selection.cancel()
        next?([])
    }
}
