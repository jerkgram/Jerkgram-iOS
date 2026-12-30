import XCTest
@testable import SettingsUI

final class JerkgramDonationTests: XCTestCase {
    // Independent fixtures from 1.3.1 Stable, Build 203.
    private let recipient = "UQArdzNSTkjUDwvAVR9xBqRRZeFL_jsWH866XDBSFCgU2zVo"
    private let jetton = "EQCxE6mUtQJKFnGfaROTKOt1lZbDiiX1kCixRv7Nw2Id_sDs"

    func testAddressAndAmountFreeQRPayloads() {
        XCTAssertEqual(JerkgramDonationCurrency.recipient, self.recipient)
        XCTAssertEqual(JerkgramDonationCurrency.gram.transferURL.absoluteString, "ton://transfer/\(self.recipient)")
        XCTAssertEqual(JerkgramDonationCurrency.usdt.transferURL.absoluteString, "ton://transfer/\(self.recipient)?jetton=\(self.jetton)")
    }

    func testWalletFallbacksPreserveCurrencyAndExcludeBrowserAndGenericScheme() {
        for currency in [JerkgramDonationCurrency.gram, .usdt] {
            let suffix = self.recipient + (currency == .usdt ? "?jetton=\(self.jetton)" : "")
            let targets = currency.externalWalletURLs
            XCTAssertEqual(targets.map { $0.url.absoluteString }, [
                "tonkeeper://transfer/" + suffix,
                "keeper://transfer/" + suffix,
                "https://app.tonkeeper.com/transfer/" + suffix,
                "https://app.keeperwallet.com/transfer/" + suffix
            ])
            XCTAssertEqual(targets.map { $0.universalOnly }, [false, false, true, true])
        }
    }
}
