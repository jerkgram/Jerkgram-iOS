import Foundation
import SwiftSignalKit

/// Local choices are scoped to one account and DC environment. Consumers never
/// read a global projection of whichever account most recently opened Settings.
public enum JerkgramOption: String, CaseIterable {
    case localPremium = "jerkgram.LocalPremium.Enabled"
    case icons = "jerkgram.LocalPremium.AppIcons"
    case translation = "jerkgram.EnhancedTranslation"
    case savedTags = "jerkgram.LocalPremium.SavedTags"
    case removeSponsored = "jerkgram.SponsoredContent.Remove"
    case profileEnabled = "jerkgram.Profile.Enabled"
    case showIds = "jerkgram.Profile.ShowIds"
    case showDCs = "jerkgram.Profile.ShowDCs"
    case showRegistration = "jerkgram.Profile.ShowRegistration"
    case saveDeleted = "jerkgram.Messages.SaveDeleted"
    case showDeleted = "jerkgram.Messages.ShowDeleted"
    case saveEditHistory = "jerkgram.Messages.SaveEditHistory"
    case showEditHistory = "jerkgram.Messages.ShowEditHistory"
    case deletedPortableReplies = "jerkgram.Messages.DeletedPortableReplies"
    case preserveDeletedMedia = "jerkgram.Messages.PreserveDeletedMedia"
    case protectedEnabled = "jerkgram.ProtectedContent.Enabled"
    case protectedGalleryShare = "jerkgram.ProtectedContent.GalleryShare"
    case protectedGallerySave = "jerkgram.ProtectedContent.GallerySave"
    case protectedGalleryCopy = "jerkgram.ProtectedContent.GalleryCopy"
    case chatSave = "jerkgram.ProtectedContent.ChatSave"
    case chatCopy = "jerkgram.ProtectedContent.ChatCopy"
    case chatForward = "jerkgram.ProtectedContent.ChatForward"
    case allowScreenshots = "jerkgram.ProtectedContent.AllowScreenshots"
    case allowScreenRecording = "jerkgram.ProtectedContent.AllowScreenRecording"
    case oneTimeScreenshots = "jerkgram.ProtectedContent.OneTimeScreenshots"
    case oneTimeScreenRecording = "jerkgram.ProtectedContent.OneTimeScreenRecording"
    case oneTimeSave = "jerkgram.ProtectedContent.OneTimeSave"
    case storySave = "jerkgram.Stories.Save"
    case confirmOutgoingCall = "jerkgram.Confirm.OutgoingCall"
    case confirmStoryView = "jerkgram.Confirm.StoryView"
    case formattingToolbar = "jerkgram.Messages.FormattingToolbar"
    case disableMarkdown = "jerkgram.Messages.DisableMarkdown"
    case wideChannelPosts = "jerkgram.Messages.WideChannelPosts"
    case hideChatListStories = "jerkgram.Messages.HideChatListStories"
    case hideRecordingButton = "jerkgram.Messages.HideRecordingButton"
    case roundVideoPlaceholder = "jerkgram.Messages.RoundVideoPlaceholder"
    case doubleTapEdit = "jerkgram.Messages.DoubleTapEdit"
    case roundVideoRearCamera = "jerkgram.RoundVideo.RearCamera"
    case deviceMicCalls = "jerkgram.DeviceMic.Calls"
    case deviceMicVoiceChats = "jerkgram.DeviceMic.VoiceChats"
    case deviceMicVoiceMessages = "jerkgram.DeviceMic.VoiceMessages"
    case deviceMicVideo = "jerkgram.DeviceMic.Video"
    case deviceMicRoundVideo = "jerkgram.DeviceMic.RoundVideo"

    fileprivate var enabledByDefault: Bool {
        switch self {
        case .protectedEnabled, .protectedGalleryShare, .protectedGallerySave, .protectedGalleryCopy,
             .chatSave, .chatCopy, .chatForward, .allowScreenshots, .allowScreenRecording,
             .oneTimeScreenshots, .oneTimeScreenRecording, .oneTimeSave, .storySave:
            return true
        default:
            return false
        }
    }
}

public final class JerkgramOptions {
    let accountId: Int64
    let historyWritten = ValuePromise(false, ignoreRepeated: true)
    // Access only in this account's message history transactions.
    var historyCapture = JerkgramHistoryCaptureStatus()
    // Accessed only on jerkgramAttachmentQueue, released with this account.
    var lastAttachmentMaintenance: TimeInterval?
    private let boost: Atomic<JerkgramDownloadBoostMode>
    public let retention: JerkgramRetentionPreferences
    // Build203 has no editor for this menu action. Honour an older explicit
    // account choice before the app-wide fallback, never across DC environments.
    public let offersForwardWithoutAuthor: Bool
    private let defaults: UserDefaults
    private let prefix: String
    private struct Snapshot {
        let options: Set<JerkgramOption>
        let translationGeneration: UUID
        let tagsGeneration: UInt64
        let mediaGeneration: UInt64
        var retainsMedia: Bool { options.contains(.saveDeleted) && options.contains(.preserveDeletedMedia) }
        var tagsEnabled: Bool { options.contains(.localPremium) && options.contains(.savedTags) }
        var translates: Bool { options.contains(.localPremium) && options.contains(.translation) }
    }
    private let snapshot: Atomic<Snapshot>
    private let invalidateTranslations: (UUID) -> Void
    private let values: ValuePromise<Set<JerkgramOption>>

    private static func publishesToHotSettings(_ option: JerkgramOption) -> Bool {
        switch option {
        case .protectedEnabled, .protectedGalleryShare, .protectedGallerySave, .protectedGalleryCopy,
             .chatSave, .chatCopy, .chatForward, .allowScreenshots, .allowScreenRecording,
             .oneTimeScreenshots, .oneTimeScreenRecording, .oneTimeSave, .storySave:
            return true
        default:
            return false
        }
    }

    private static func publishHotSettings(_ enabled: Set<JerkgramOption>, defaults: UserDefaults) {
        guard defaults === UserDefaults.standard else { return }
        for option in JerkgramOption.allCases where self.publishesToHotSettings(option) {
            defaults.set(enabled.contains(option), forKey: option.rawValue)
        }
        JerkgramHotSettings.invalidate()
    }

    init(accountId: Int64, defaults: UserDefaults = .standard, invalidateTranslations: @escaping (UUID) -> Void = { _ in }) {
        self.invalidateTranslations = invalidateTranslations
        let prefix = "jerkgram.account.\(accountId).setting."
        self.accountId = accountId
        self.prefix = prefix
        let forwardKey = "jerkgram.Messages.ForwardWithoutAuthor"
        self.offersForwardWithoutAuthor = (defaults.object(forKey: prefix + forwardKey) as? Bool)
            ?? (accountId > 0 ? defaults.object(forKey: forwardKey) as? Bool : nil)
            ?? true
        self.defaults = defaults
        self.retention = JerkgramRetentionPreferences(accountId: accountId, defaults: defaults)
        self.boost = Atomic(value: JerkgramDownloadBoostMode(rawValue: defaults.string(forKey: prefix + "jerkgram.DownloadBoost.Mode") ?? "") ?? .off)
        let enabled = Self.readEnabled(defaults, prefix: prefix)
        self.snapshot = Atomic(value: Snapshot(options: enabled, translationGeneration: UUID(), tagsGeneration: 0, mediaGeneration: 0))
        self.values = ValuePromise(enabled, ignoreRepeated: true)
        Self.publishHotSettings(enabled, defaults: defaults)
    }

    private static func readEnabled(_ defaults: UserDefaults, prefix: String) -> Set<JerkgramOption> {
        return Set(JerkgramOption.allCases.filter { option in
            guard let stored = defaults.object(forKey: prefix + option.rawValue) else {
                return option.enabledByDefault
            }
            guard let value = stored as? NSNumber,
                  String(cString: value.objCType) == String(cString: NSNumber(value: true).objCType) else {
                return false
            }
            return value.boolValue
        })
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        let enabled = Self.readEnabled(self.defaults, prefix: self.prefix)
        let raw = self.defaults.string(forKey: self.prefix + "jerkgram.DownloadBoost.Mode")
        _ = self.boost.swap(raw.flatMap(JerkgramDownloadBoostMode.init(rawValue:)) ?? .off)
        self.publish(enabled)
    }

    public func localFeature(_ option: JerkgramOption) -> Bool {
        let selection = self.current
        return selection.contains(.localPremium) && selection.contains(option)
    }

    public var downloadMode: JerkgramDownloadBoostMode { self.boost.with { $0 } }

    public func setDownloadMode(_ mode: JerkgramDownloadBoostMode) {
        precondition(Thread.isMainThread)
        guard self.current.contains(.localPremium), mode != self.downloadMode else { return }
        let key = self.prefix + "jerkgram.DownloadBoost.Mode"
        if let stored = self.defaults.object(forKey: key) {
            guard let raw = stored as? String, JerkgramDownloadBoostMode(rawValue: raw) == self.downloadMode else { return }
        }
        self.defaults.set(mode.rawValue, forKey: key)
        if self.defaults.string(forKey: key) == mode.rawValue { _ = self.boost.swap(mode) }
    }

    public var hidesSponsoredMessages: Bool {
        self.localFeature(.removeSponsored)
    }

    deinit {
        self.invalidateTranslations(self.translationGeneration)
    }

    public static let savedTagsChanged = Notification.Name("JerkgramSavedTagsPolicyChanged")
    public var tagsGeneration: UInt64 { self.snapshot.with { $0.tagsGeneration } }
    public func permitsSavedTags(_ generation: UInt64) -> Bool {
        self.snapshot.with { $0.tagsGeneration == generation && $0.tagsEnabled }
    }

    public static let translationChanged = Notification.Name("JerkgramTranslationPolicyChanged")
    public var translationGeneration: UUID { self.snapshot.with { $0.translationGeneration } }
    public func permitsTranslation(generation: UUID, localOnly: Bool) -> Bool {
        self.snapshot.with { $0.translationGeneration == generation && (localOnly || $0.translates) }
    }

    var retainedMediaGeneration: UInt64? {
        self.snapshot.with { $0.retainsMedia ? $0.mediaGeneration : nil }
    }

    private func publish(_ enabled: Set<JerkgramOption>) {
        let previous = self.snapshot.with { $0 }
        let changed = previous.translates != (enabled.contains(.localPremium) && enabled.contains(.translation))
        let mediaChanged = previous.retainsMedia != (enabled.contains(.saveDeleted) && enabled.contains(.preserveDeletedMedia))
        let tagsChanged = previous.tagsEnabled != (enabled.contains(.localPremium) && enabled.contains(.savedTags))
        _ = self.snapshot.swap(Snapshot(options: enabled, translationGeneration: changed ? UUID() : previous.translationGeneration,
            tagsGeneration: tagsChanged ? previous.tagsGeneration &+ 1 : previous.tagsGeneration,
            mediaGeneration: mediaChanged ? previous.mediaGeneration &+ 1 : previous.mediaGeneration))
        if tagsChanged {
            NotificationCenter.default.post(name: Self.savedTagsChanged, object: self)
        }
        if changed {
            self.invalidateTranslations(previous.translationGeneration)
            NotificationCenter.default.post(name: Self.translationChanged, object: self)
        }
        self.values.set(enabled)
    }

    public var current: Set<JerkgramOption> { self.snapshot.with { $0.options } }
    public var parsesMarkdown: Bool { !self.current.contains(.disableMarkdown) }

    /// Protected-content consumers must use the account-owned snapshot. The legacy hot projection is only
    /// retained for older call sites that do not have an Account instance.
    public func protectedContent(_ option: JerkgramOption) -> Bool {
        return self.current.contains(.protectedEnabled) && self.current.contains(option)
    }

    public var keepsConsumedTimedMedia: Bool {
        return self.current.contains(.protectedEnabled) && self.current.contains(.oneTimeSave)
    }

    public var changes: Signal<Set<JerkgramOption>, NoError> { self.values.get() }

    public var showDeletedChanges: Signal<Bool, NoError> {
        return self.changes |> map { $0.contains(.showDeleted) } |> distinctUntilChanged
    }

    public func set(_ option: JerkgramOption, enabled: Bool) {
        precondition(Thread.isMainThread)
        var newValue = self.current
        guard newValue.contains(option) != enabled else { return }
        let key = self.prefix + option.rawValue
        if let stored = self.defaults.object(forKey: key) {
            guard let number = stored as? NSNumber,
                  String(cString: number.objCType) == String(cString: NSNumber(value: true).objCType),
                  number.boolValue == newValue.contains(option) else { return }
        }
        self.defaults.set(enabled, forKey: key)
        guard let actual = self.defaults.object(forKey: key) as? NSNumber,
              String(cString: actual.objCType) == String(cString: NSNumber(value: true).objCType),
              actual.boolValue == enabled else { return }
        if enabled {
            newValue.insert(option)
        } else {
            newValue.remove(option)
        }
        if Self.publishesToHotSettings(option), self.defaults === UserDefaults.standard {
            self.defaults.set(enabled, forKey: option.rawValue)
            JerkgramHotSettings.invalidate()
        }
        self.publish(newValue)
    }
}
