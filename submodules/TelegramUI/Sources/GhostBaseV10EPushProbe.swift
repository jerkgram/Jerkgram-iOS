import Foundation
import TelegramCore

enum GhostBaseV10EPushProbe {
    static func record(_ name: String, amount: Int = 1) { JerkgramPushProbe.record(name, amount: amount) }
    static func set(_ key: String, _ value: String) { JerkgramPushProbe.set(key, value) }
    static func preview(_ value: String, limit: Int = 160) -> String { "error" }
}
