import Foundation
import UIKit
import Display
import AccountContext
import TelegramCore
import TelegramPresentationData

public struct JerkgramSettingsRootEntry {
    public let id: Int
    public let page: String
    public let title: String
    public let icon: UIImage?
}

public func jerkgramSettingsIsBotAccount(context: AccountContext, peer: EnginePeer?) -> Bool {
    if case let .user(user) = peer, user.botInfo != nil {
        return true
    }
    return UserDefaults.standard.bool(forKey: "jerkgram.BotAccount.\(context.account.peerId.toInt64())")
}

public func jerkgramSettingsRootEntries(strings: PresentationStrings, isBotAccount: Bool) -> [JerkgramSettingsRootEntry] {
    let strings = strings.jerkgram
    func entry(_ id: Int, _ page: String, _ title: String, _ asset: String, _ color: UInt32) -> JerkgramSettingsRootEntry {
        return JerkgramSettingsRootEntry(id: id, page: page, title: title, icon: renderSettingsIcon(name: asset, backgroundColors: [UIColor(rgb: color)]))
    }
    var result = [entry(0, "home", strings.settingsTitle, "Jerkgram/Settings/Airplane", 0x53606A)]
    if !isBotAccount {
        result.append(entry(1, "ghostMode", strings.ghostMode, "Chat/Context Menu/Eye", 0x4B5064))
    }
    result.append(entry(2, "messages", strings.messages, "Chat/Context Menu/MessageBubble", 0x4B6F83))
    result.append(entry(3, "protectedContent", strings.protectedContent, "Premium/CopyProtection/NoForward", 0x87452F))
    result.append(entry(4, "mediaStories", strings.mediaAndStories, "Item List/Icons/Stories", 0x6A5C78))
    result.append(entry(5, "appearance", strings.appearance, "Chat/Context Menu/ApplyTheme", 0x676C43))
    if jerkgramResearchSettingsVisible {
        result.append(entry(6, "debugResearch", strings.debugResearch, "Chat/Context Menu/FormatCode", 0x8A6138))
    }
    result.append(entry(7, "about", strings.about, "Chat/Context Menu/Info", 0x4B4F54))
    return result
}
