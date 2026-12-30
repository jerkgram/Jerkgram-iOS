import Foundation
import Display
import ChatControllerInteraction
import AccountContext
import TelegramCore
import UrlHandling

extension ChatControllerImpl {
    func openLinkLongTap(_ action: ChatControllerInteractionLongTapAction, params: ChatControllerInteraction.LongTapParams?) {
        if self.presentationInterfaceState.interfaceState.selectionState != nil {
            return
        }
        
        self.dismissAllTooltips()
        
        (self.view.window as? WindowHost)?.cancelInteractiveKeyboardGestures()
        self.chatDisplayNode.cancelInteractiveKeyboardGestures()
        self.chatDisplayNode.messageTransitionNode.dismissMessageReactionContexts()
        
        guard let params else {
            return
        }
        // Only a mention token or an explicit Telegram ID link may start
        // a peer lookup. Leave bare numbers, telephone links and commands alone.
        let token: String?
        switch action {
        case let .mention(value): token = value
        case let .url(value):
            if let url = URLComponents(string: value),
               ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
               ["t.me", "telegram.me", "telegram.dog"].contains(url.host?.lowercased() ?? ""),
               url.user == nil, url.password == nil, url.port == nil,
               url.path.hasPrefix("/@id") {
                token = String(url.path.dropFirst())
            } else if let url = URLComponents(string: value), url.scheme == "tg", url.host == "user",
                      let items = url.queryItems, items.count == 1, items.first?.name == "id",
                      let id = items.first?.value, id.allSatisfy({ $0.isNumber }) {
                token = "@id" + id
            } else {
                token = nil
            }
        default: token = nil
        }
        if let token, let raw = JerkgramContactReference.mentionId(token),
           case let .peerId(id)? = parseInternalUrl(sharedContext: self.context.sharedContext, context: self.context, query: "@id\(raw)") {
            let copyValue: String
            if case let .url(value) = action { copyValue = value } else { copyValue = token }
            self.openMentionContextMenu(username: copyValue, peerId: id, params: params)
            return
        }
        switch action {
        case let .tonAddress(address):
            self.openTonAddressContextMenu(address: address, params: params)
        case let .url(url):
            self.openLinkContextMenu(url: url, params: params)
        case let .mention(mention):
            self.openMentionContextMenu(username: mention, peerId: nil, params: params)
        case let .peerMention(peerId, mention):
            self.openMentionContextMenu(username: mention, peerId: peerId, params: params)
        case let .command(command):
            self.openCommandContextMenu(command: command, params: params)
        case let .hashtag(hashtag):
            self.openHashtagContextMenu(hashtag: hashtag, params: params)
        case let .timecode(value, timecode):
            self.openTimecodeContextMenu(timecode: timecode, value: value, params: params)
        case let .bankCard(number):
            self.openBankCardContextMenu(number: number, params: params)
        case let .phone(number):
            self.openPhoneContextMenu(number: number, params: params)
        case let .date(date):
            self.openDateContextMenu(date: date, params: params)
        }
    }
}
