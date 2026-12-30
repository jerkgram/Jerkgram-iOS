#if DEBUG || JERKGRAM_PERF_AUDIT
import XCTest
import SwiftSignalKit
@testable import SettingsUI

final class JerkgramDiagnosticSessionTests: XCTestCase {
    @MainActor
    func testAppSessionSurvivesNavigationButNeverRestartsOnForeground() {
        let session = DiagnosticActions()
        let visible = ValuePromise(true)
        var latest = DiagnosticReport()
        let token = session.report.get().start(next: { latest = $0 })
        defer { token.dispose() }
        XCTAssertEqual(latest.status, .idle)
        session.start(page: nil, foreground: visible.get())
        session.leave(UUID())
        session.clear()
        session.start(page: UUID(), foreground: visible.get())
        XCTAssertEqual(latest.status, .active)
        XCTAssertTrue(latest.clientSession)
        visible.set(false)
        visible.set(true)
        XCTAssertEqual(latest.status, .background)
        session.clear()
        XCTAssertEqual(latest, DiagnosticReport())
    }

    @MainActor
    func testPendingForegroundIsCancellableAndCannotReviveAnOldSession() {
        let session = DiagnosticActions()
        let visible = ValuePromise<Bool>()
        let page = UUID()
        var latest = DiagnosticReport()
        let token = session.report.get().start(next: { latest = $0 })
        defer { token.dispose() }
        session.start(page: page, foreground: visible.get())
        XCTAssertEqual(latest.status, .waiting)
        XCTAssertEqual(latest.statistics, JerkgramPerformanceStatistics())
        session.leave(page)
        visible.set(true)
        XCTAssertEqual(latest.status, .stopped)
        let next = ValuePromise<Bool>()
        session.start(page: nil, foreground: next.get())
        XCTAssertEqual(latest.status, .waiting)
        next.set(true)
        visible.set(false)
        XCTAssertEqual(latest.status, .active)
        next.set(false)
        XCTAssertEqual(latest.status, .background)
    }

    @MainActor
    func testScreenScopeAndSynchronousBackground() {
        let session = DiagnosticActions()
        let page = UUID()
        var status = DiagnosticReport.Status.idle
        var starts = 0
        let token = session.report.get().start(next: {
            status = $0.status
            if status == .active { starts += 1 }
        })
        defer { token.dispose() }
        session.start(page: page, foreground: .single(true))
        session.leave(UUID())
        XCTAssertEqual(status, .active)
        session.leave(page)
        XCTAssertEqual(status, .stopped)
        session.start(page: nil, foreground: .single(false))
        XCTAssertEqual(status, .background)
        XCTAssertEqual(starts, 1)
        session.start(page: nil, foreground: .single(true))
        session.stop(.stopped)
        XCTAssertEqual(status, .stopped)
    }
}
#endif
