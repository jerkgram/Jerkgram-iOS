import Foundation
import Dispatch
import AccountContext

// The two editors use the same decimal grammar. Keep the fractional digits
// as text so a preset never passes through a binary floating-point value.
enum JerkgramEditorAmount {
    private static func parts(_ text: String, gram: Bool) -> (whole: Int64, suffix: String)? {
        guard text.utf8.count <= 64, text.count <= 20 else { return nil }
        let value = JerkgramLocalGramBalance.sanitize(text)
        guard value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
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
        guard text.utf8.count <= 64 else { return nil }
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

// Both editors debounce text edits. Keep the last confirmed pair distinct
// from the draft until storage acknowledges both fields in the same profile.
final class JerkgramBalanceAutosave {
    typealias Selection = JerkgramLocalBalanceSelection
    private var saved: Selection
    private var latest: Selection
    private var cancelPending: (() -> Void)?
    private var generation: UInt64 = 0
    private var writing = false
    private let normalize: (String) -> String?
    private let commit: (Selection, Selection) -> Bool
    private let schedule: (@escaping () -> Void) -> (() -> Void)
    var didFail: (() -> Void)?

    init(initial: Selection, normalize: @escaping (String) -> String?, commit: @escaping (Selection, Selection) -> Bool,
         schedule: @escaping (@escaping () -> Void) -> (() -> Void) = { action in
             let item = DispatchWorkItem(block: action)
             DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
             return { item.cancel() }
         }) {
        self.saved = initial
        self.latest = initial
        self.normalize = normalize
        self.commit = commit
        self.schedule = schedule
    }

    func update(_ draft: Selection) {
        var next = draft
        next.amount = self.normalize(draft.amount) ?? self.latest.amount
        guard next != self.latest || self.cancelPending == nil else { return }
        self.latest = next
        if !self.writing { self.scheduleIfNeeded() }
    }

    private func cancel() {
        self.generation &+= 1
        self.cancelPending?()
        self.cancelPending = nil
    }

    private func scheduleIfNeeded() {
        self.cancel()
        guard self.latest != self.saved else { return }
        let generation = self.generation
        self.cancelPending = self.schedule { [weak self] in
            guard let self, self.generation == generation else { return }
            self.flush()
        }
    }

    @discardableResult
    func flush() -> Bool {
        guard !self.writing else { return false }
        self.cancel()
        guard self.latest != self.saved else { return true }
        let draft = self.latest
        self.writing = true
        let success = self.commit(self.saved, draft)
        self.writing = false
        if success { self.saved = draft }
        // A synchronous observer may have edited the form during commit.
        if self.latest != draft { self.scheduleIfNeeded() }
        if !success { self.didFail?() }
        return success
    }

    deinit {
        self.didFail = nil
        if self.cancelPending != nil { self.flush() }
    }
}
