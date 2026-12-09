import Foundation
import UIKit
import TelegramPresentationData

// Read-only presentation. Draft validation and persistence remain in the original editors.
enum JerkgramLocalBalancePresentation {
    enum Currency { case stars, gram }
    static func iconName(_ currency: Currency) -> String {
        switch currency {
        case .stars: return "Premium/Stars/BalanceStar"
        case .gram: return "Ads/GramBig"
        }
    }
    static func formattedAmount(raw: String, dateTimeFormat: PresentationDateTimeFormat) -> String {
        let normalized = raw.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{00a0}", with: "").replacingOccurrences(of: ",", with: ".")
        guard !normalized.isEmpty, normalized.filter({ $0 == "." }).count <= 1, normalized.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) else { return "…" }
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard let whole = Int64(parts[0].isEmpty ? "0" : String(parts[0])), whole >= 0 else { return "…" }
        // Use Telegram's Int64 overload; its StarsAmount formatter clamps to Int32.
        let integral = presentationStringsFormattedNumber(whole, dateTimeFormat.groupingSeparator)
        var fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= 9 else { return "…" }
        while fraction.last == "0" { fraction.removeLast() }
        return fraction.isEmpty ? integral : integral + dateTimeFormat.decimalSeparator + fraction
    }

    static func status(enabled: Bool, languageCode: String) -> String {
        if languageCode.hasPrefix("ru") { return enabled ? "Локальный баланс" : "Локальный баланс отключён" }
        return enabled ? "Local balance" : "Local balance is off"
    }
    static func summary(enabled: Bool, raw: String, dateTimeFormat: PresentationDateTimeFormat, languageCode: String) -> String {
        guard enabled else { return languageCode.hasPrefix("ru") ? "Отключено" : "Off" }
        return (languageCode.hasPrefix("ru") ? "Локально: " : "Local: ") + formattedAmount(raw: raw, dateTimeFormat: dateTimeFormat)
    }
}
