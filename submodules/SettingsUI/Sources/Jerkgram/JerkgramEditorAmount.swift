import Foundation
import AccountContext

// The two editors use the same decimal grammar. Keep the fractional digits
// as text so a preset never passes through a binary floating-point value.
enum JerkgramEditorAmount {
    private static func parts(_ text: String, gram: Bool) -> (whole: Int64, suffix: String)? {
        let value = JerkgramLocalGramBalance.sanitize(text)
        guard text.count <= 20, value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count <= 2, let whole = Int64(fields[0].isEmpty ? "0" : String(fields[0])) else { return nil }
        let fraction = fields.count == 2 ? String(fields[1]) : ""
        guard fraction.count <= 9 else { return nil }
        let suffix = fraction.isEmpty ? "" : "." + fraction
        if gram && JerkgramLocalGramBalance.nanotokens(String(whole) + suffix) == nil { return nil }
        return (whole, suffix)
    }

    static func accepts(_ text: String, gram: Bool) -> Bool {
        return parts(text, gram: gram) != nil
    }

    static func saved(_ text: String, gram: Bool) -> String? {
        let value = JerkgramLocalGramBalance.sanitize(text)
        guard !value.isEmpty, !value.hasSuffix("."), let amount = parts(text, gram: gram) else { return nil }
        return String(amount.whole) + amount.suffix
    }

    static func adding(_ delta: Int64, to text: String, gram: Bool) -> String {
        guard let amount = parts(text, gram: gram) else { return text }
        let (next, overflow) = amount.whole.addingReportingOverflow(delta)
        guard !overflow, next >= 0 else { return text }
        let result = String(next) + amount.suffix
        return saved(result, gram: gram) ?? text
    }
}
