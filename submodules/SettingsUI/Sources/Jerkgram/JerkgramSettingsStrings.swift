import Foundation

/// Ordinary settings copy follows the current Telegram interface language.
struct JerkgramSettingsStrings {
    let russian: Bool

    init(language: String) {
        self.russian = language.prefix { $0 != "-" && $0 != "_" }.lowercased() == "ru"
    }

    // Keep file sizes exact in the confirmation and receipt. Follow the UI
    // language even when the device region or the active account differs.
    func byteCount(_ bytes: Int64) -> String {
        let digits = String(bytes)
        var result = ""
        for (index, digit) in digits.enumerated() {
            if index > 0 && (digits.count - index) % 3 == 0 {
                result += self.russian ? "\u{00a0}" : ","
            }
            result.append(digit)
        }
        return result + (self.russian ? " Б" : " B")
    }

    func linkCount(_ count: Int) -> String {
        guard self.russian else { return count == 1 ? "1 link" : "\(count) links" }
        if !(11 ... 14).contains(count % 100) {
            switch count % 10 {
            case 1: return "\(count) связь"
            case 2 ... 4: return "\(count) связи"
            default: break
            }
        }
        return "\(count) связей"
    }

    func tagMerge(adding tags: Int, links: Int, preserved: Int, skipped: Int) -> String {
        if self.russian {
            return "Новых меток — \(tags), новых связей — \(links). Сохранится местных названий — \(preserved). Недоступных связей будет пропущено — \(skipped)."
        }
        let additions = tags == 1 ? "1 tag" : "\(tags) tags"
        let names = preserved == 1 ? "1 local name" : "\(preserved) local names"
        let unavailable = skipped == 1 ? "1 unavailable link" : "\(skipped) unavailable links"
        return "Add \(additions) and \(self.linkCount(links)). Keep \(names). Skip \(unavailable)."
    }

    var about: String { self.russian ? "О Jerkgram" : "About" }
    var support: String { self.russian ? "Поддержать проект" : "Support the Project" }
    var privacy: String { self.russian ? "КОНФИДЕНЦИАЛЬНОСТЬ" : "PRIVACY" }
    var usage: String { self.russian ? "Статистика использования" : "Usage Statistics" }
    var usageNote: String {
        return self.russian
            ? "При первой установке статистика включена. При обновлении сохраняется ваш выбор для всех аккаунтов на устройстве. Сервис статистики Jerkgram получает время установки, запусков и событий сеанса, версию и номер сборки Jerkgram и версию iOS. До отключения случайный идентификатор связывает события. Сервис видит ваш IP-адрес. В событиях нет данных аккаунта Telegram, сообщений и контактов. Выключение останавливает сбор и отправку, отменяет запросы и очищает очередь на устройстве. Переключатель не удаляет уже отправленные данные."
            : "Statistics are on for a new installation. Updates keep your choice for all accounts on this device. The Jerkgram statistics service receives installation, launch and session event times, the Jerkgram version and build, and the iOS version. A random ID links events until you turn statistics off. The service sees your IP address. Events exclude Telegram account data, messages and contacts. Turning this off stops collection and delivery, cancels requests and clears the local queue. It cannot erase data already sent."
    }
    var channel: String { self.russian ? "Канал Jerkgram" : "Jerkgram Channel" }
    var community: String { self.russian ? "Сообщество" : "Community" }
    var version: String { self.russian ? "Версия Jerkgram" : "Jerkgram Version" }
    var build: String { self.russian ? "Сборка" : "Build" }
    var base: String { self.russian ? "База Telegram" : "Telegram Base" }
    var textSending: String { self.russian ? "Отправка текста" : "Text Sending" }
    var sendStyleHint: String {
        self.russian ? "Стиль применяется после нажатия кнопки отправки." : "The style is applied after tapping the send button."
    }
    var hideMyPhone: String { self.russian ? "Скрывать мой номер" : "Hide My Phone Number" }
    var hidePhoneHint: String {
        self.russian
            ? "Номер скрывается только на этом устройстве. Видимость номера для других пользователей Telegram настраивается в разделе «Конфиденциальность». Изменение профиля и номера остаётся доступно."
            : "Hides your number on this device only. To change who can see your number, use Telegram’s Privacy and Security settings. You can still edit your profile and change your number."
    }
    var messageSeconds: String { self.russian ? "Секунды в сообщениях" : "Message Seconds" }
    var glass: String { self.russian ? "Эффект фона профиля" : "Profile Background Effect" }
    #if DEBUG || JERKGRAM_PERF_AUDIT
    var diagnostics: String { self.russian ? "Локальная диагностика" : "Local Diagnostics" }
    #endif
    var memory: String { self.russian ? "Показывать RAM под часами" : "Show RAM Under Clock" }

    // Versions and build IDs are opaque strings, never locale-formatted numbers.
    func releaseDetails(_ identity: JerkgramReleaseIdentity) -> String {
        var lines: [String] = []
        if let value = identity.displayVersion {
            lines.append("\(self.version): \(value)")
        }
        if let value = identity.build {
            lines.append("\(self.build): \(value)")
        }
        if let value = identity.telegramBase {
            lines.append("\(self.base): \(value)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Only read public metadata of this process. A raw Telegram build has no Jerkgram version.
struct JerkgramReleaseIdentity: Equatable {
    static let current = JerkgramReleaseIdentity(info: Bundle.main.infoDictionary ?? [:])

    let displayVersion: String?
    let technicalVersion: String?
    let build: String?
    let telegramBase: String?

    init(info: [String: Any]) {
        func field(_ key: String) -> String? {
            guard let raw = info[key] as? String else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.contains("$("), !value.contains("${") else { return nil }
            return value
        }
        // Some packages already include the channel in their public version.
        self.displayVersion = field("JerkgramProductDisplayVersion")?.replacingOccurrences(
            of: #"(?i)\s+(?:beta|бета)(?:\s*\d+)?$"#, with: "", options: .regularExpression)
        self.technicalVersion = field("JerkgramProductTechnicalVersion")
        self.build = field("CFBundleVersion")
        self.telegramBase = field("CFBundleShortVersionString")
    }
}
