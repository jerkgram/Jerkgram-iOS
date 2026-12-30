import Postbox

public enum JerkgramProtectedContentPolicy {
    public enum Action: String {
        case chatCopy = "ChatCopy"
        case chatForward = "ChatForward"
        case chatSave = "ChatSave"
        case galleryCopy = "GalleryCopy"
        case gallerySave = "GallerySave"
        case galleryShare = "GalleryShare"
        case screenshots = "AllowScreenshots"
        case screenRecording = "AllowScreenRecording"
        case oneTimeScreenshots = "OneTimeScreenshots"
        case oneTimeScreenRecording = "OneTimeScreenRecording"
        case oneTimeSave = "OneTimeSave"
    }

    public static func isEnabled(_ action: Action, options: JerkgramOptions? = nil) -> Bool {
        if let options {
            let option: JerkgramOption
            switch action {
            case .chatCopy: option = .chatCopy
            case .chatForward: option = .chatForward
            case .chatSave: option = .chatSave
            case .galleryCopy: option = .protectedGalleryCopy
            case .gallerySave: option = .protectedGallerySave
            case .galleryShare: option = .protectedGalleryShare
            case .screenshots: option = .allowScreenshots
            case .screenRecording: option = .allowScreenRecording
            case .oneTimeScreenshots: option = .oneTimeScreenshots
            case .oneTimeScreenRecording: option = .oneTimeScreenRecording
            case .oneTimeSave: option = .oneTimeSave
            }
            return options.protectedContent(option)
        }
        let enabled = (JerkgramHotSettings.object(forKey: "jerkgram.ProtectedContent.Enabled") as? Bool) ?? true
        return enabled && ((JerkgramHotSettings.object(forKey: "jerkgram.ProtectedContent." + action.rawValue) as? Bool) ?? true)
    }

    public static func allowsCapture(options: JerkgramOptions? = nil) -> Bool {
        return self.isEnabled(.screenshots, options: options) && self.isEnabled(.screenRecording, options: options)
    }

    public static func keepsConsumedTimedMedia(_ message: Message, options: JerkgramOptions? = nil) -> Bool {
        guard options?.keepsConsumedTimedMedia == true,
              message.autoclearAttribute?.confirmedBurn != true,
              !message.media.contains(where: { $0 is TelegramMediaExpiredContent }),
              message.id.peerId.namespace != Namespaces.Peer.SecretChat,
              message.hasMediaViewTimer else {
            return false
        }
        return true
    }

    public static func isOrdinaryMessage(_ message: Message) -> Bool {
        guard message.id.namespace == Namespaces.Message.Cloud, message.id.peerId.namespace != Namespaces.Peer.SecretChat,
              !message.containsSecretMedia, message.minAutoremoveOrClearTimeout != viewOnceTimeout,
              message.adAttribute == nil else {
            return false
        }
        return !message.media.contains { media in
            media is TelegramMediaPaidContent || media is TelegramMediaExpiredContent || media is TelegramMediaAction
                || (media as? TelegramMediaInvoice)?.extendedMedia != nil
        }
    }

    public static func allows(_ action: Action, for message: Message, options: JerkgramOptions? = nil) -> Bool {
        return self.isEnabled(action, options: options) && self.isOrdinaryMessage(message)
    }
}
