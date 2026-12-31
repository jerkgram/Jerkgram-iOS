import Foundation
import SwiftSignalKit

/// The live snapshot always belongs to an account. The optional profile
/// changes its preference source, never its identity or captured data.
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

    public var usesSharedSettings: Bool { self != .roundVideoPlaceholder }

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
    public var offersForwardWithoutAuthor: Bool {
        let key = "jerkgram.Messages.ForwardWithoutAuthor"
        return (self.defaults.object(forKey: self.prefix + key) as? Bool)
            ?? (self.accountId > 0 ? self.defaults.object(forKey: key) as? Bool : nil)
            ?? true
    }
    private let defaults: UserDefaults
    private var prefix: String { JerkgramSettingsProfile.prefix(accountId: self.accountId, defaults: self.defaults) }
    private var optionsObservation: JerkgramSettingsProfile.Observation?
    private var retentionObservation: JerkgramSettingsProfile.Observation?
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

    // Account construction can run in parallel, including for inactive
    // accounts. Only the foreground context owns the compatibility mirror.
    private static weak var hotOwner: JerkgramOptions?

    public static func activateHotSettings(_ options: JerkgramOptions?) {
        precondition(Thread.isMainThread)
        self.hotOwner = options
        guard let options else { return }
        options.refresh()
        options.publishHotSettings(options.current)
    }

    private func publishHotSettings(_ enabled: Set<JerkgramOption>, previous: Set<JerkgramOption>? = nil) {
        guard self === Self.hotOwner, self.defaults === UserDefaults.standard else { return }
        var changed = false
        for option in JerkgramOption.allCases where Self.publishesToHotSettings(option) {
            let value = enabled.contains(option)
            guard previous?.contains(option) != value else { continue }
            self.defaults.set(value, forKey: option.rawValue)
            changed = true
        }
        if changed { JerkgramHotSettings.invalidate() }
    }

    init(accountId: Int64, defaults: UserDefaults = .standard, invalidateTranslations: @escaping (UUID) -> Void = { _ in }) {
        self.invalidateTranslations = invalidateTranslations
        let prefix = JerkgramSettingsProfile.prefix(accountId: accountId, defaults: defaults)
        self.accountId = accountId
        self.defaults = defaults
        self.retention = JerkgramRetentionPreferences(accountId: accountId, defaults: defaults)
        self.boost = Atomic(value: JerkgramDownloadBoostMode(rawValue: defaults.string(forKey: prefix + "jerkgram.DownloadBoost.Mode") ?? "") ?? .off)
        let enabled = Self.readEnabled(defaults, prefix: prefix, accountId: accountId)
        self.snapshot = Atomic(value: Snapshot(options: enabled, translationGeneration: UUID(), tagsGeneration: 0, mediaGeneration: 0))
        self.values = ValuePromise(enabled, ignoreRepeated: true)
        if accountId > 0 {
            self.optionsObservation = JerkgramSettingsProfile.observe(.options, defaults: defaults) { [weak self] in
                self?.refresh()
            }
            self.retentionObservation = JerkgramSettingsProfile.observe(.retention, defaults: defaults) { [weak self] in
                self?.retention.refresh()
            }
            // Account construction can race a main-thread edit between the
            // first read and registration, even within the same generation.
            if !Thread.isMainThread || self.prefix != prefix {
                DispatchQueue.main.async { [weak self] in
                    self?.refresh()
                    self?.retention.refresh()
                }
            }
        }
    }

    private static func readEnabled(_ defaults: UserDefaults, prefix: String, accountId: Int64) -> Set<JerkgramOption> {
        return Set(JerkgramOption.allCases.filter { option in
            let source = option.usesSharedSettings ? prefix : "jerkgram.account.\(accountId).setting."
            guard let stored = defaults.object(forKey: source + option.rawValue) else {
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
        let prefix = self.prefix
        let enabled = Self.readEnabled(self.defaults, prefix: prefix, accountId: self.accountId)
        let raw = self.defaults.string(forKey: prefix + "jerkgram.DownloadBoost.Mode")
        _ = self.boost.swap(raw.flatMap(JerkgramDownloadBoostMode.init(rawValue:)) ?? .off)
        if enabled != self.current { self.publish(enabled) }
    }

    public func localFeature(_ option: JerkgramOption) -> Bool {
        let selection = self.current
        return selection.contains(.localPremium) && selection.contains(option)
    }

    public var downloadMode: JerkgramDownloadBoostMode { self.boost.with { $0 } }

    public func setDownloadMode(_ mode: JerkgramDownloadBoostMode) {
        precondition(Thread.isMainThread)
        guard self.current.contains(.localPremium), mode != self.downloadMode else { return }
        let prefix = self.prefix
        let key = prefix + "jerkgram.DownloadBoost.Mode"
        if let stored = self.defaults.object(forKey: key) {
            guard let raw = stored as? String, JerkgramDownloadBoostMode(rawValue: raw) == self.downloadMode else { return }
        }
        self.defaults.set(mode.rawValue, forKey: key)
        if self.prefix == prefix, self.defaults.string(forKey: key) == mode.rawValue {
            _ = self.boost.swap(mode)
            JerkgramSettingsProfile.didChange(defaults: self.defaults, group: .options)
        }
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
        self.publishHotSettings(enabled, previous: previous.options)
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
        let prefix = self.prefix
        let key = (option.usesSharedSettings ? prefix : "jerkgram.account.\(self.accountId).setting.") + option.rawValue
        if let stored = self.defaults.object(forKey: key) {
            guard let number = stored as? NSNumber,
                  String(cString: number.objCType) == String(cString: NSNumber(value: true).objCType),
                  number.boolValue == newValue.contains(option) else { return }
        }
        self.defaults.set(enabled, forKey: key)
        guard self.prefix == prefix, let actual = self.defaults.object(forKey: key) as? NSNumber,
              String(cString: actual.objCType) == String(cString: NSNumber(value: true).objCType),
              actual.boolValue == enabled else { return }
        if enabled {
            newValue.insert(option)
        } else {
            newValue.remove(option)
        }
        self.publish(newValue)
        if option.usesSharedSettings {
            JerkgramSettingsProfile.didChange(defaults: self.defaults, group: .options)
        }
    }
}
