import Foundation

/// Device preference. Changing the presenter never touches the MediaManager
/// playlist, playback state, queue order, or per-account lyrics consent.
public enum JerkgramMusicPlayer {
    private static let key = "jerkgram.musicPlayer.enabled"
    public static let changed = Notification.Name("jerkgram.musicPlayer.enabled.changed")

    /// Old builds had an implicit ON even when no key was ever written.
    /// Keep that interpretation on upgrades. Seed OFF before the first host.
    @discardableResult
    public static func initializeNewInstallation(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: key) == nil else { return true }
        defaults.set(false, forKey: key)
        return defaults.object(forKey: key) as? Bool == false
    }

    public static var isEnabled: Bool {
        get { (UserDefaults.standard.object(forKey: key) as? Bool) ?? true }
        set {
            dispatchPrecondition(condition: .onQueue(.main))
            guard isEnabled != newValue else { return }
            UserDefaults.standard.set(newValue, forKey: key)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    public static func heading(russian: Bool) -> String {
        russian ? "Музыкальный плеер Jerkgram" : "Jerkgram Music Player"
    }
}

// Separate account consent. The settings host presents disclosure before
// enabling. Never inherit this permission from lyrics or the player switch.
public extension JerkgramMusicPlayer {
    static let automaticCoversChanged = Notification.Name("jerkgram.musicPlayer.automaticCoversChanged")
    private static func coverKey(_ accountId: Int64) -> String {
        "jerkgram.musicPlayer.automaticCovers.v1.\(accountId)"
    }

    static func automaticCovers(accountId: Int64) -> Bool {
        (UserDefaults.standard.object(forKey: coverKey(accountId)) as? Bool) == true
    }

    static func setAutomaticCovers(_ enabled: Bool, accountId: Int64) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard automaticCovers(accountId: accountId) != enabled else { return }
        UserDefaults.standard.set(enabled, forKey: coverKey(accountId))
        NotificationCenter.default.post(name: automaticCoversChanged, object: nil, userInfo: ["accountId": accountId])
    }
}
