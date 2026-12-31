import Foundation
import AccountContext
import TelegramCore
import SwiftSignalKit

/// The raw string is retained separately so opening settings cannot rewrite
/// an unknown value from another client version.
public enum JerkgramSendStyle: String, CaseIterable {
    case normal, bold, italic, monospace, strikethrough, underline, spoiler

    private static func isWordCharacter(_ character: Character) -> Bool {
        // Keep the original Letter/Number rule, but apply it to whole
        // graphemes. A digit with a combining keycap is an emoji.
        if let ascii = character.asciiValue {
            return (48 ... 57).contains(ascii) || (65 ... 90).contains(ascii) || (97 ... 122).contains(ascii)
        }
        if character.unicodeScalars.contains("\u{20e3}") { return false }
        return character.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .lowercaseLetter, .uppercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }
    }

    private var entity: MessageTextEntityType? {
        switch self {
        case .normal: return nil
        case .bold: return .Bold
        case .italic: return .Italic
        case .monospace: return .Code
        case .strikethrough: return .Strikethrough
        case .underline: return .Underline
        case .spoiler: return .Spoiler
        }
    }

    public static func current(context: AccountContext) -> Self {
        if let provider = context as? JerkgramSendStyleProviding {
            return provider.jerkgramSendStyle.current
        }
        return Self(rawValue: JerkgramSendStylePreference.read(accountPeerId: context.account.jerkgramPreferenceId, defaults: .standard)) ?? .normal
    }

    /// Called only on an ordinary authored piece, after native markdown,
    /// trimming and splitting. Preserve the native entities and their order.
    public func applying(to text: String, entities: [MessageTextEntity]) -> [MessageTextEntity] {
        guard let entity = self.entity, !text.isEmpty else { return entities }
        let length = text.utf16.count
        if self != .spoiler {
            let addition = MessageTextEntity(range: 0 ..< length, type: entity)
            return entities.contains(addition) ? entities : entities + [addition]
        }

        // Match letters and numbers in the original UTF-16 coordinate space.
        // Do not turn punctuation, whitespace or standalone emoji into words.
        // Walk authored ranges once in text order. Preserve the user's spans
        // and their original order, including multiword and nested spoilers.
        var existing: [Range<Int>] = []
        for value in entities where value.type == .Spoiler && !value.range.isEmpty {
            if value.range == 0 ..< length { return entities }
            existing.append(value.range)
        }
        existing.sort { $0.lowerBound < $1.lowerBound }
        var cursor = 0
        var coveredUntil = 0
        var result = entities
        func cover(_ range: Range<Int>) {
            // A manual selection can start or end inside this word and
            // continue across the next. Emit only the uncovered intervals.
            coveredUntil = max(coveredUntil, range.lowerBound)
            while cursor < existing.count, existing[cursor].lowerBound < range.upperBound {
                let manual = existing[cursor]
                if coveredUntil < manual.lowerBound {
                    result.append(MessageTextEntity(range: coveredUntil ..< manual.lowerBound, type: entity))
                }
                coveredUntil = max(coveredUntil, manual.upperBound)
                cursor += 1
            }
            if range.upperBound > coveredUntil {
                result.append(MessageTextEntity(range: coveredUntil ..< range.upperBound, type: entity))
            }
        }
        var offset = 0
        var start: Int?
        for character in text {
            if Self.isWordCharacter(character) {
                if start == nil { start = offset }
            } else if let lower = start {
                cover(lower ..< offset)
                start = nil
            }
            offset += character.utf16.count
        }
        if let start { cover(start ..< offset) }
        return result
    }

    /// The Build 203 sample styles just its body as a single span. The page
    /// explicitly explains the per-word behavior of outgoing spoilers.
    func sample(prefix: String, body: String) -> [MessageTextEntity] {
        guard let entity = self.entity, !body.isEmpty else { return [] }
        let offset = prefix.utf16.count
        return [MessageTextEntity(range: offset ..< (offset + body.utf16.count), type: entity)]
    }
}

public protocol JerkgramSendStyleProviding: AnyObject {
    var jerkgramSendStyle: JerkgramSendStylePreference { get }
}

/// Shared by the account's open appearance pages and its ordinary composer.
/// Keep the original raw value in the signal, even for an unknown future style.
public final class JerkgramSendStylePreference {
    private(set) var current: JerkgramSendStyle
    private let defaults: UserDefaults
    private let accountPeerId: Int64
    private let selected: ValuePromise<String>

    private var observation: JerkgramSettingsProfile.Observation?

    private static func key(_ id: Int64, defaults: UserDefaults) -> String {
        return JerkgramSettingsProfile.prefix(accountId: id, defaults: defaults) + "jerkgram.Messages.SendTextStyle"
    }

    static func read(accountPeerId: Int64, defaults: UserDefaults) -> String {
        return defaults.object(forKey: self.key(accountPeerId, defaults: defaults)) as? String ?? JerkgramSendStyle.normal.rawValue
    }

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.accountPeerId = accountPeerId
        let raw = Self.read(accountPeerId: accountPeerId, defaults: defaults)
        self.current = JerkgramSendStyle(rawValue: raw) ?? .normal
        self.selected = ValuePromise(raw, ignoreRepeated: true)
        self.observation = JerkgramSettingsProfile.observe(.appearance, defaults: defaults) { [weak self] in self?.refresh() }
    }

    var changes: Signal<String, NoError> {
        return self.selected.get()
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        let raw = Self.read(accountPeerId: self.accountPeerId, defaults: self.defaults)
        self.current = JerkgramSendStyle(rawValue: raw) ?? .normal
        self.selected.set(raw)
    }

    func select(_ value: JerkgramSendStyle) {
        precondition(Thread.isMainThread)
        let key = Self.key(self.accountPeerId, defaults: self.defaults)
        if self.defaults.object(forKey: key) as? String != value.rawValue {
            self.defaults.set(value.rawValue, forKey: key)
            JerkgramSettingsProfile.didChange(defaults: self.defaults, group: .appearance)
        }
        self.refresh()
    }
}
