import XCTest
@testable import StorageUsageScreen

final class StorageUsagePresentationTests: XCTestCase {
    func testMessageSelectionSnapshotsKeepTheirOwnBitsAndRejectUnknownRows() {
        for count in [0, 1, 63, 64, 65, 1_000, 4_000] {
            var selected = StorageMessageSelection(0 ..< count)
            let empty = selected
            var expected = Set<Int>()
            for id in 0 ..< count where id % 3 != 1 {
                selected.set(id, selected: true)
                selected.set(id, selected: true)
                expected.insert(id)
            }
            let snapshot = selected
            selected.set(count, selected: true)
            XCTAssertEqual(selected, snapshot)
            selected.clear()
            XCTAssertEqual(selected, empty)
            XCTAssertTrue(selected.isEmpty)
            XCTAssertEqual(Set((0 ... count).filter(snapshot.contains)), expected)
        }
    }

    func testRowCheckmarkNeverWidensAConfirmedRequest() {
        var state = StorageCategorySelection(totals: [1: 30], rows: [1: [1: 10, 2: 20]], complete: [1])
        var selected = StorageMessageSelection([1, 2])
        for id in 1 ... 2 { selected.set(id, selected: true) }
        state.toggle([1], selected: &selected)
        for id in [1, 2] {
            selected.set(id, selected: true)
            state.changed(id, selected: selected)
        }
        XCTAssertEqual(state.checked, [1])
        XCTAssertEqual(state.bytes.total, 30)
        XCTAssertTrue(state.authorized.isEmpty)
        let request = state.exceptions(selected: selected)
        XCTAssertEqual(request.include, [1, 2])
        XCTAssertTrue(request.exclude.isEmpty)
        let nowCached: Set<Int> = [1, 2, 3]
        XCTAssertEqual(nowCached.subtracting(request.include), [3])
        state.toggle([1], selected: &selected)
        state.toggle([1], selected: &selected)
        XCTAssertEqual(state.authorized, [1])
        selected.set(2, selected: false)
        state.changed(2, selected: selected)
        XCTAssertEqual(state.exceptions(selected: selected).exclude, [2])
        selected.set(1, selected: false)
        state.changed(1, selected: selected)
        XCTAssertTrue(state.authorized.isEmpty)
        XCTAssertEqual(state.bytes.total, 0)
    }

    func testCategoryDeltasMatchFullRecountWithHiddenAndSharedRows() {
        let rows: [Int: [Int: Int64]] = [1: [1: 10, 2: 20], 2: [2: 10, 3: 15]]
        let totals: [Int: Int64] = [1: 30, 2: 100]
        var state = StorageCategorySelection(totals: totals, rows: rows, complete: [1])
        var selected = StorageMessageSelection([1, 2, 3])
        for id in 1 ... 3 { selected.set(id, selected: true) }
        for step in 1 ... 257 {
            if step % 7 == 0 {
                state.toggle([step % 2 + 1], selected: &selected)
            } else {
                let id = step % 3 + 1
                selected.set(id, selected: !selected.contains(id))
                state.changed(id, selected: selected)
            }
            var bytes: Int64 = 0
            for (key, sizes) in rows {
                let sweeping = state.authorized.contains(key)
                var amount = sweeping ? totals[key]! : 0
                for (id, size) in sizes where selected.contains(id) != sweeping {
                    amount += sweeping ? -size : size
                }
                XCTAssertEqual(state.bytes[key], amount)
                bytes += amount
            }
            XCTAssertEqual(state.bytes.total, bytes)
            XCTAssertEqual(state.checked.contains(2), state.authorized.contains(2))
        }
    }

    func testAllNetworksPreservesIncomingAndOutgoing() {
        var wifi = StorageTrafficBytes(incoming: 50, outgoing: 2)
        wifi.add(StorageTrafficBytes(incoming: 9, outgoing: 14))
        XCTAssertEqual(wifi, StorageTrafficBytes(incoming: 59, outgoing: 16))
        XCTAssertEqual(wifi.total, 75)
        var totals = StorageTrafficBytes()
        totals.add(wifi)
        totals.add(StorageTrafficBytes(outgoing: 8))
        XCTAssertEqual(totals, StorageTrafficBytes(incoming: 59, outgoing: 24))
    }

    func testNegativeAndOverflowingCountersDoNotTrapOrWrap() {
        var traffic = StorageTrafficBytes(incoming: .max, outgoing: .min)
        traffic.add(StorageTrafficBytes(incoming: 1, outgoing: 2))
        XCTAssertEqual(traffic.incoming, .max)
        XCTAssertEqual(traffic.outgoing, 2)
        XCTAssertEqual(traffic.total, .max)

        var selection = StorageSelectionBytes<String>()
        selection.include("photos", bytes: .max)
        selection.include("photos", bytes: 1)
        selection.include("files", bytes: 1)
        selection.include("files", bytes: .min)
        selection.exclude("photos", bytes: .min)
        XCTAssertEqual(selection["photos"], .max)
        XCTAssertEqual(selection.total, .max)
        selection.exclude("photos", bytes: .max)
        XCTAssertEqual(selection.total, 1)

        var group = StorageCategoryGroup()
        group.add(bytes: .min, selectedBytes: .min)
        XCTAssertEqual(group.available, 0)
        XCTAssertEqual(group.selected, 0)
        group.add(bytes: .max, selected: true)
        group.add(bytes: 1, selected: true)
        XCTAssertEqual(group.available, .max)
        XCTAssertEqual(group.selected, .max)
        XCTAssertEqual(group.display(overview: false, chartBytes: .max).fraction, 1)
    }

    func testSelectingEveryRenderedMessageCannotIncludeHiddenResources() {
        let visible = Set(0 ..< 1000)
        var sizes = Dictionary(uniqueKeysWithValues: visible.map { ($0, Int64(1)) })
        let selected = visible.union([1002])
        XCTAssertTrue(StorageUsagePresentation.coversCategory(visible: visible, selected: selected, sizes: sizes, total: 1000))
        XCTAssertFalse(StorageUsagePresentation.coversCategory(visible: visible, selected: selected.subtracting([17]), sizes: sizes, total: 1000))
        XCTAssertFalse(StorageUsagePresentation.coversCategory(visible: visible, selected: selected, sizes: sizes, total: 1001))
        sizes[1000] = 1
        XCTAssertFalse(StorageUsagePresentation.coversCategory(visible: visible, selected: selected, sizes: sizes, total: 1001))
        sizes[999] = nil
        XCTAssertFalse(StorageUsagePresentation.coversCategory(visible: visible, selected: selected, sizes: sizes, total: 1000))
        XCTAssertFalse(StorageUsagePresentation.coversCategory(visible: [0, 1], selected: [0, 1], sizes: [0: .max, 1: 1], total: .max))
    }

    func testChartIdlesAfterSelectionTransitionAndWhileHidden() {
        for hasParticles in [false, true] {
            for transitioning in [false, true] {
                for allowed in [false, true] {
                    XCTAssertEqual(StorageUsagePresentation.chartActivity(visible: false, allowsAnimation: allowed, hasParticles: hasParticles, transitioning: transitioning), .idle)
                }
                XCTAssertEqual(StorageUsagePresentation.chartActivity(visible: true, allowsAnimation: false, hasParticles: hasParticles, transitioning: transitioning), hasParticles ? .paused : .idle)
                XCTAssertEqual(StorageUsagePresentation.chartActivity(visible: true, allowsAnimation: true, hasParticles: hasParticles, transitioning: transitioning), hasParticles || transitioning ? .animating : .idle)
            }
        }
    }

    func testPeerSelectionMirrorsIndividualExceptionsInsideOther() {
        var selection = StorageSelectionBytes<String>()
        selection.include("photos", bytes: 100)
        selection.exclude("photos", bytes: 70)
        selection.include("files", bytes: 10)
        XCTAssertEqual(selection.total, 40)
        var group = StorageCategoryGroup()
        group.add(bytes: 80, selectedBytes: selection["files"])
        group.add(bytes: 20, selectedBytes: selection["music"])
        let display = group.display(overview: false, chartBytes: selection.total)
        XCTAssertEqual(display.bytes, 10)
        XCTAssertEqual(display.fraction, 0.25)
        selection.exclude("photos", bytes: 80)
        XCTAssertEqual(selection.total, 10)
        XCTAssertEqual(selection["photos"], 0)
    }

    func testOnlyEngineCompletionCanReachOneHundred() {
        let operation = StorageClearProgress()
        XCTAssertTrue(operation.advance(to: StorageClearProgress.visiblePercent(0.55)))
        XCTAssertFalse(operation.advance(to: StorageClearProgress.visiblePercent(0.551)))
        XCTAssertFalse(operation.advance(to: 100))
        XCTAssertTrue(operation.advance(to: StorageClearProgress.visiblePercent(1)))
        XCTAssertEqual(operation.percent, 99)
        XCTAssertTrue(operation.finishEngineWork())
        XCTAssertFalse(operation.advance(to: 50))
    }

    func testOtherUsesVisibleBytesInsteadOfSummingFractions() {
        var group = StorageCategoryGroup()
        group.add(bytes: 1, selected: true)
        group.add(bytes: 7, selected: true)
        group.add(bytes: 9, selected: false)
        let partial = group.display(overview: false, chartBytes: 10)
        XCTAssertEqual(partial.bytes, 8)
        XCTAssertEqual(StorageUsagePresentation.percentage(partial.fraction, decimalSeparator: ","), "80%")
        let overview = group.display(overview: true, chartBytes: 20)
        XCTAssertEqual(overview.bytes, 17)
        XCTAssertEqual(overview.fraction, 0.85)
    }

    func testUncheckedGroupRetainsAvailableSizeWithoutContributingToSelection() {
        var group = StorageCategoryGroup()
        XCTAssertEqual(group.display(overview: true, chartBytes: 0).fraction, 0)
        group.add(bytes: 42, selected: false)
        let unchecked = group.display(overview: false, chartBytes: 2)
        XCTAssertEqual(unchecked.bytes, 42)
        XCTAssertEqual(unchecked.fraction, 0)
        XCTAssertEqual(group.display(overview: true, chartBytes: 42).fraction, 1)
    }

    func testLegendWrapsWithoutTruncatingPercentageToFitTheSize() {
        XCTAssertEqual(StorageUsagePresentation.legendLayout(width: 224, fraction: 50, size: 70), .inline)
        XCTAssertEqual(StorageUsagePresentation.legendLayout(width: 223, fraction: 50, size: 70), .detailsBelow)
        XCTAssertEqual(StorageUsagePresentation.legendLayout(width: 124, fraction: 50, size: 70), .detailsBelow)
        XCTAssertEqual(StorageUsagePresentation.legendLayout(width: 123, fraction: 50, size: 70), .separateLines)
        XCTAssertEqual(StorageUsagePresentation.legendLayout(width: 70, fraction: 0, size: 70), .detailsBelow)
    }

    func testFractionBoundariesAndSeparators() {
        for separator in [".", ",", "٫"] {
            XCTAssertEqual(StorageUsagePresentation.percentageNumber(0.125, decimalSeparator: separator), "12\(separator)5")
            XCTAssertEqual(StorageUsagePresentation.percentage(0, decimalSeparator: separator), "")
            XCTAssertEqual(StorageUsagePresentation.percentage(0.0009, decimalSeparator: separator), "<0\(separator)1%")
            XCTAssertEqual(StorageUsagePresentation.percentage(0.001, decimalSeparator: separator), "0\(separator)1%")
            XCTAssertEqual(StorageUsagePresentation.percentage(0.1259, decimalSeparator: separator), "12\(separator)5%")
            XCTAssertEqual(StorageUsagePresentation.percentage(0.25, decimalSeparator: separator), "25%")
            XCTAssertEqual(StorageUsagePresentation.percentage(1, decimalSeparator: separator), "100%")
        }
    }

    func testUnexpectedInputsCannotOverflowOrReportCompletion() {
        for share in [Double.nan, .infinity, -.infinity, -1.0] {
            XCTAssertEqual(StorageUsagePresentation.percentage(share, decimalSeparator: ","), "")
        }
        for progress in [Float.nan, .infinity, -.infinity, -1.0] {
            XCTAssertEqual(StorageUsagePresentation.progress(progress), 0.0)
        }
        XCTAssertEqual(StorageUsagePresentation.progress(0.125), 0.125)
        XCTAssertEqual(StorageUsagePresentation.progress(1.05), 1.0)
    }
}

extension StorageUsagePresentationTests {
    func testProgressUntilReadbackAndIndependentRetry() {
        let operation = StorageClearProgress()
        XCTAssertEqual(operation.percent, 0)
        XCTAssertTrue(operation.receive(0.5))
        for value in [Float.nan, .infinity, -1, 0, 0.1, 0.5, 0.509] {
            XCTAssertFalse(operation.receive(value))
        }
        XCTAssertEqual(operation.percent, 50)
        XCTAssertTrue(operation.receive(1))
        XCTAssertEqual(operation.percent, 99)
        XCTAssertTrue(operation.finishEngineWork())
        XCTAssertFalse(operation.finishEngineWork())
        let retry = StorageClearProgress()
        XCTAssertTrue(retry.receive(0.25))
        XCTAssertTrue(retry.finishEngineWork())
        XCTAssertFalse(retry.receive(0.99))
        XCTAssertEqual(retry.percent, 100)
    }

    func testEngineCompletionDoesNotRequireByteEvidence() {
        let operation = StorageClearProgress()
        XCTAssertTrue(operation.finishEngineWork())
        XCTAssertEqual(operation.percent, 100)
        XCTAssertFalse(operation.receive(0.7))
        XCTAssertFalse(operation.finishEngineWork())
        for russian in [true, false] {
            let refreshed = StorageClearProgress.notice(russian: russian, statsUpdated: true)
            let unavailable = StorageClearProgress.notice(russian: russian, statsUpdated: false)
            XCTAssertNotEqual(refreshed, unavailable)
            XCTAssertFalse(refreshed.contains(where: { $0.isNumber }))
        }
    }
}
