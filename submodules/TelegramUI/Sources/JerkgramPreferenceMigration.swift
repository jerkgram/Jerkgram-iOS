import Foundation

enum JerkgramPreferenceMigration {
    static func activate(accountId: Int64, defaults: UserDefaults = .standard) {
        precondition(Thread.isMainThread)
        guard accountId > 0 else { return }
        // V176 identifies the last Build 203 projection, not the writer of
        // a subsequent FR07 app-wide RAM change. Keep both values intact.
        guard defaults.object(forKey: "jerkgram.Settings.ActiveProjectionAccount.V176") == nil else { return }
        let ramMigration = "jerkgram.Settings.RAMMigration.V1"
        let migration = "jerkgram.Settings.VisualTextMigration.V2"
        let needsRAM = defaults.object(forKey: ramMigration) == nil
        let needsVisualText = defaults.object(forKey: migration) == nil
        let phoneMigration = "jerkgram.Settings.OwnPhoneMigration.V1"
        let needsPhone = defaults.object(forKey: phoneMigration) == nil
        let groupMigration = "jerkgram.Settings.GroupVisibilityMigration.V1"
        let needsGroups = defaults.object(forKey: groupMigration) == nil
        guard needsRAM || needsVisualText || needsPhone || needsGroups else { return }

        // FR07 could already have migrated text and glass while RAM was
        // still app-wide. Settings.Translucency was always scoped-only.
        var boolKeys: [String] = []
        if needsGroups {
            boolKeys += ["jerkgram.Messages.HideBlockedMessages", "jerkgram.Messages.HideBlockedReactions"]
        }
        if needsPhone { boolKeys.append("jerkgram.Appearance.HideOwnPhone") }
        if needsRAM {
            boolKeys.append("jerkgram.Appearance.ShowRamUnderClock")
        }
        if needsVisualText {
            boolKeys += [
                "jerkgram.Glass.Enabled", "jerkgram.ProfileBlur.Avatar",
                "jerkgram.ProfileBlur.Tint", "jerkgram.ProfileBlur.Reduced",
                "jerkgram.ProfileBlur.Animated", "jerkgram.Appearance.MessageSeconds"
            ]
        }
        let style = "jerkgram.Messages.SendTextStyle"
        let prefix = "jerkgram.account.\(accountId).setting."
        // Bind the entire legacy import before copying its first value. If
        // activation is interrupted, only this account may finish the copy.
        let claim = "jerkgram.Settings.LegacyVisualTextOwner.V1"
        if let owner = defaults.object(forKey: claim) {
            guard (owner as? NSNumber)?.int64Value == accountId else { return }
        } else if boolKeys.contains(where: { defaults.object(forKey: $0) != nil }) ||
                    (needsVisualText && defaults.object(forKey: style) != nil) {
            defaults.set(NSNumber(value: accountId), forKey: claim)
            guard (defaults.object(forKey: claim) as? NSNumber)?.int64Value == accountId else { return }
        }

        for key in boolKeys where defaults.object(forKey: prefix + key) == nil {
            if let value = defaults.object(forKey: key) as? Bool {
                defaults.set(value, forKey: prefix + key)
                // Finish markers must never hide a failed copy. A subsequent
                // activation retries missing keys without overwriting edits.
                guard defaults.object(forKey: prefix + key) as? Bool == value else { return }
            }
        }
        if needsVisualText {
            if defaults.object(forKey: prefix + style) == nil, let raw = defaults.object(forKey: style) as? String {
                defaults.set(raw, forKey: prefix + style)
                guard defaults.object(forKey: prefix + style) as? String == raw else { return }
            }
            defaults.set(true, forKey: migration)
        }
        if needsGroups { defaults.set(true, forKey: groupMigration) }
        if needsPhone { defaults.set(true, forKey: phoneMigration) }
        if needsRAM {
            defaults.set(true, forKey: ramMigration)
        }
    }
}
