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
    }

    public static func isEnabled(_ action: Action) -> Bool {
        let enabled = (JerkgramHotSettings.object(forKey: "jerkgram.ProtectedContent.Enabled") as? Bool) ?? true
        return enabled && ((JerkgramHotSettings.object(forKey: "jerkgram.ProtectedContent." + action.rawValue) as? Bool) ?? true)
    }

    public static var allowsCapture: Bool {
        return self.isEnabled(.screenshots) && self.isEnabled(.screenRecording)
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

    public static func allows(_ action: Action, for message: Message) -> Bool {
        return self.isEnabled(action) && self.isOrdinaryMessage(message)
    }
}
