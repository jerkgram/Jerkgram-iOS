import AccountContext

typealias ProfileBackgroundOption = JerkgramGlassPreference.Option

extension JerkgramGlassPreference.Option {
    var stableId: Int32 {
        switch self {
        case .avatar: return 23
        case .animated: return 24
        case .tint: return 25
        case .reduced: return 26
        case .settings: return 27
        }
    }

    func title(language: String) -> String {
        let ru = JerkgramSettingsStrings(language: language).russian
        switch self {
        case .avatar: return ru ? "Предпочитать аватар как фон" : "Prefer Avatar as Background"
        case .animated: return ru ? "Анимированный фон" : "Animated Background"
        case .tint: return ru ? "Цветовой оттенок" : "Color Tint"
        case .reduced: return ru ? "Облегчённое размытие" : "Reduced Blur"
        case .settings: return ru ? "Фон настроек и разделов Jerkgram" : "Settings and Jerkgram Sections Background"
        }
    }
}
