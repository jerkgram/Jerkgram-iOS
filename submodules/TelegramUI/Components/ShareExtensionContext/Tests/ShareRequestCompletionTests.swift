import XCTest
@testable import ShareExtensionContext

final class ShareRequestCompletionTests: XCTestCase {
    @MainActor
    func testReentrantResolverCannotCompleteTheHostTwice() {
        var calls = 0
        var resolved = 0
        var request: ShareRequestCompletion?
        request = ShareRequestCompletion(resolve: {
            resolved += 1
            if resolved == 1 { request?.finish() }
            return { calls += 1 }
        })
        request?.finish()
        request?.finish()
        XCTAssertEqual(resolved, 1)
        XCTAssertEqual(calls, 1)
        request = nil
    }

    @MainActor
    func testMissingContextDoesNotConsumeRequestAndDismissCanReenter() {
        var available = false
        var results = 0
        var request: ShareRequestCompletion?
        request = ShareRequestCompletion(resolve: {
            guard available else { return nil }
            return {
                results += 1
                request?.finish()
            }
        })
        request?.finish()
        XCTAssertEqual(results, 0)
        available = true
        request?.finish()
        request?.finish()
        XCTAssertEqual(results, 1)
        request = nil
    }
}
