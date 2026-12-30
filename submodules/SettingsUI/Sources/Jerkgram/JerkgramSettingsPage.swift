import TelegramPresentationData

/// Stable product routes shared by PeerInfo and the Settings v2 card.
/// Research UI is not part of either menu in Build203.
public enum JerkgramSettingsPage: Int, CaseIterable {
    case home = 0
    case ghostMode = 1
    case messages = 2
    case protectedContent = 3
    case mediaStories = 4
    case appearance = 5
    case about = 7

    private static let botPages = allCases.filter { $0 != .ghostMode }

    public static func visible(isBotAccount: Bool) -> [Self] {
        return isBotAccount ? self.botPages : self.allCases
    }

    var descriptor: (key: JerkgramStringKey, asset: String, color: UInt32) {
        switch self {
        case .home: return (.settingsTitle, "Jerkgram/Settings/Airplane", 0x53606A)
        case .ghostMode: return (.ghostMode, "Chat/Context Menu/Eye", 0x4B5064)
        case .messages: return (.messages, "Chat/Context Menu/MessageBubble", 0x4B6F83)
        case .protectedContent: return (.protectedContent, "Premium/CopyProtection/NoForward", 0x87452F)
        case .mediaStories: return (.mediaAndStories, "Item List/Icons/Stories", 0x6A5C78)
        case .appearance: return (.interface, "Chat/Context Menu/ApplyTheme", 0x676C43)
        case .about: return (.about, "Chat/Context Menu/Info", 0x4B4F54)
        }
    }

    public var name: String { String(describing: self) }

    public func title(language: String) -> String {
        return JerkgramStrings(baseLanguageCode: language).text(self.descriptor.key)
    }

    func navigationTitle(_ strings: JerkgramStrings) -> String {
        switch self {
        case .home: return strings.basicFunctions
        case .appearance: return strings.interface
        default: return strings.text(self.descriptor.key)
        }
    }
}
