import Foundation
import UIKit
import Display
import TelegramCore

public enum JerkgramBotAccountBadge {
    public static let textColor = UIColor(rgb: 0x8f5bd7)
    public static let backgroundColor = textColor.withAlphaComponent(0.18)
    public static var font: UIFont { Font.semibold(10.0) }
    public static let height: CGFloat = 18.0
    public static let horizontalPadding: CGFloat = 10.0

    public static func title(peer: EnginePeer, languageCode: String, testingEnvironment: Bool) -> String? {
        guard case let .user(user) = peer else { return nil }
        let id = user.id.toInt64()
        let marker = testingEnvironment ? ~id : id
        guard user.botInfo != nil || UserDefaults.standard.bool(forKey: "jerkgram.BotAccount.\(marker)") else {
            return nil
        }
        return languageCode.lowercased().hasPrefix("ru") ? "БОТ" : "BOT"
    }
}
