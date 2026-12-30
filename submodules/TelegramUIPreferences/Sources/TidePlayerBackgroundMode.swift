import Foundation

/// Device-wide display preference, independent of Telegram playback settings.
/// Write on the main queue. Both UIs receive the same synchronous notification.
public enum TidePlayerBackgroundMode: String, CaseIterable {
    case dynamic
    case blurredCover

    private static let key = "jerkgram.tide.playerBackgroundMode"
    public static let changed = Notification.Name("jerkgram.tide.playerBackgroundMode.changed")

    public static var current: Self {
        get { Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .dynamic }
        set {
            dispatchPrecondition(condition: .onQueue(.main))
            guard current != newValue else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    public static func heading(russian: Bool) -> String {
        russian ? "Фон плеера" : "Player Background"
    }

    public func title(russian: Bool) -> String {
        switch self {
        case .dynamic: return russian ? "Динамический" : "Dynamic"
        case .blurredCover: return russian ? "Размытие обложки" : "Blurred Cover"
        }
    }
}
