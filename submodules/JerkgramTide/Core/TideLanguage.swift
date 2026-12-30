import Foundation

/// Scoped to the client language of the presenting account. No system
/// language or process-wide mutable state is used by the player.
struct TideLanguage: Equatable {
    let russian: Bool

    init(_ baseLanguageCode: String) {
        let base = baseLanguageCode.prefix { $0 != "-" && $0 != "_" }
        russian = base.lowercased() == "ru"
    }

    func callAsFunction(_ ru: String, _ en: String) -> String { russian ? ru : en }
    var cancel: String { self("Отмена", "Cancel") }
    var lyrics: String { self("Текст", "Lyrics") }
    var queue: String { self("Очередь", "Queue") }
    var artwork: String { self("Обложка", "Cover Art") }
    var title: String { self("Название", "Title") }
    var artist: String { self("Исполнитель", "Artist") }
    var sourceHint: String { self("Показать сведения об источнике", "Show source information") }
    var searchByCode: String { self("По коду записи", "By ISRC") }
    var stopSearch: String { self("Остановить поиск", "Stop Search") }
    var findLyrics: String { self("Найти текст", "Find Lyrics") }

    func number(_ format: String, _ value: Double) -> String {
        String(format: format, locale: Locale(identifier: russian ? "ru_RU" : "en_US"), value)
    }
}

/// Keep user-visible statuses separate from decisions about a saved refusal.
/// A language change only affects their display, never playback or a request.
enum TideLyricNotice: Equatable {
    case none, unsavedDenial, permissionUnavailable, durationChanged, storageUnavailable
    case consentFailed, verifySelection, missingTitle, invalidTrack, invalidISRC, invalidTitle
    case searching, staleSelection, saveFailed, removed, removalFailed
    case lookup(LookupFailure)

    var isEmpty: Bool { self == .none }

    func text(_ labels: TideLanguage) -> String {
        switch self {
        case .none:
            return ""
        case .unsavedDenial:
            return labels("Автопоиск отключён до выхода из приложения. Не удалось сохранить отказ. После перезапуска поиск может включиться снова.",
                          "Automatic search is off until you quit the app. Your choice could not be saved, so search may turn back on when you restart.")
        case .permissionUnavailable:
            return labels("Не удалось прочитать разрешение. Автопоиск приостановлен.", "Couldn’t read your permission settings. Automatic search is paused.")
        case .durationChanged:
            return labels("Длительность изменилась. Уточните сохранённый выбор вручную.", "The track length changed. Check your saved selection.")
        case .storageUnavailable:
            return labels("Не удалось прочитать сохранённые данные. Автопоиск приостановлен.", "Couldn’t read the saved data. Automatic search is paused.")
        case .consentFailed:
            return labels("Выбор не сохранён. Проверьте доступ к памяти и повторите.", "Your choice wasn’t saved. Check device storage and try again.")
        case .verifySelection:
            return labels("Уточните сохранённый выбор вручную.", "Check your saved selection.")
        case .missingTitle:
            return labels("Уточните название и исполнителя для поиска.", "Check the title and artist before searching.")
        case .invalidTrack:
            return labels("Проверьте название, исполнителя и длительность записи.", "Check the title, artist and track length.")
        case .invalidISRC:
            return labels("Проверьте код ISRC. Пример формата — US-DHM-15-11744.", "Check the ISRC. For example, US-DHM-15-11744.")
        case .invalidTitle:
            return labels("Уточните название или оставьте поле пустым.", "Check the title or leave it blank.")
        case .searching:
            return labels("Поиск текста…", "Searching for lyrics…")
        case .staleSelection:
            return labels("Сохранённый выбор изменился. Проверьте текст.", "The saved selection changed. Check the lyrics.")
        case .saveFailed:
            return labels("Текст доступен до смены трека. Не удалось сохранить на устройстве.", "Couldn’t save lyrics on this device. They’re available until you change tracks.")
        case .removed:
            return labels("Сохранённый текст удалён.", "Saved lyrics removed.")
        case .removalFailed:
            return labels("Не удалось удалить сохранённый текст.", "Couldn’t remove the saved lyrics.")
        case let .lookup(failure):
            return failure.text(labels)
        }
    }
}
