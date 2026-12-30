import Foundation

/// Account settings can be unavailable with the account container itself.
/// Only the extension's system language is needed for this terminal state.
enum StorageUnavailableText {
    static func message(language: String) -> String {
        if language.prefix(while: { $0 != "-" && $0 != "_" }).lowercased() == "ru" {
            return "Хранилище аккаунта недоступно. Данные не сброшены."
        }
        return "Account storage is unavailable. Existing data was not reset."
    }
}
