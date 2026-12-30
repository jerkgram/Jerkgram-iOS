#if DEBUG || JERKGRAM_PERF_AUDIT
import XCTest
@testable import SettingsUI

final class JerkgramPerformanceStatisticsTests: XCTestCase {
    func testProcessDeltaAndPeakMemory() {
        var stats = JerkgramPerformanceStatistics()
        XCTAssertNil(stats.maxCPUPercent)
        XCTAssertNil(stats.peakRSSBytes)
        stats.recordSample(time: 1.0, cpuSeconds: 100.0, peakRSS: 4096, delivered: 1.125)
        XCTAssertNil(stats.maxCPUPercent)
        stats.recordSample(time: 2.0, cpuSeconds: nil, peakRSS: nil, delivered: 2.5)
        stats.recordSample(time: 3.0, cpuSeconds: 103.0, peakRSS: 2048, delivered: 3.0)
        XCTAssertEqual(stats.maxCPUPercent, 150.0)
        XCTAssertEqual(stats.peakRSSBytes, 4096)
        XCTAssertEqual(stats.maxWait, 0.5)
    }

    func testSessionMeanWeightsElapsedTimeAndIdentifiesMixedPowerModes() throws {
        var stats = JerkgramPerformanceStatistics()
        stats.recordSample(time: 1, cpuSeconds: 100, peakRSS: nil, delivered: 1, lowPower: false)
        XCTAssertNil(stats.averageCPUPercent)
        stats.recordSample(time: 2, cpuSeconds: 102, peakRSS: nil, delivered: 2, lowPower: true)
        stats.recordSample(time: 5, cpuSeconds: 103, peakRSS: nil, delivered: 5, lowPower: true)
        stats.recordSample(time: 3, cpuSeconds: 400, peakRSS: nil, delivered: 5, lowPower: false)
        stats.recordSample(time: 6, cpuSeconds: 900, peakRSS: nil, delivered: .infinity, lowPower: false)
        XCTAssertEqual(try XCTUnwrap(stats.averageCPUPercent), 75, accuracy: 0.001)
        XCTAssertEqual(stats.maxCPUPercent, 200)
        XCTAssertEqual(stats.powerSamples, 3)
        XCTAssertEqual(stats.lowPowerSamples, 2)
    }

    func testRefreshIntervalsAreNotFrameCounts() {
        var stats = JerkgramPerformanceStatistics()
        stats.recordFrame(10)
        XCTAssertNil(stats.maxFrameInterval)
        for time in [10.125, 10.125, 10.0, 10.375, Double.nan] {
            stats.recordFrame(time)
        }
        XCTAssertEqual(stats.intervals, 2)
        XCTAssertEqual(stats.maxFrameInterval, 0.25)
        XCTAssertEqual(JerkgramPerformanceStatistics.limit, 600)
    }

    func testMissingCPUStillAdvancesSampleTimeWithoutLosingTheLastCPUBaseline() {
        var stats = JerkgramPerformanceStatistics()
        stats.recordSample(time: 1, cpuSeconds: 1, peakRSS: 100, delivered: 1, lowPower: false)
        stats.recordSample(time: 3, cpuSeconds: nil, peakRSS: nil, delivered: 3.25, lowPower: true)
        stats.recordSample(time: 2, cpuSeconds: 20, peakRSS: 999, delivered: 4, lowPower: true)
        stats.recordSample(time: 3, cpuSeconds: nil, peakRSS: nil, delivered: 4, lowPower: true)
        stats.recordSample(time: 5, cpuSeconds: 3, peakRSS: 200, delivered: 5, lowPower: false)
        XCTAssertEqual(stats.averageCPUPercent, 50)
        XCTAssertEqual(stats.maxCPUPercent, 50)
        XCTAssertEqual(stats.maxWait, 0.25)
        XCTAssertEqual(stats.peakRSSBytes, 200)
        XCTAssertEqual(stats.lowPowerSamples, 1)
        XCTAssertEqual(stats.powerSamples, 3)
    }
}
#endif
