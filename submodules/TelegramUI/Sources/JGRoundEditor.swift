import UIKit
import Foundation
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import TelegramCore
import AccountContext
import ChatPresentationInterfaceState
import ChatInterfaceState
import LegacyMediaPickerUI
import SwiftSignalKit

extension ChatControllerImpl {
    var canConvertRound: Bool {
        let state = self.presentationInterfaceState
        guard canSendMessagesToChat(state), state.voiceMessagesAvailable, state.subject == nil,
              state.interfaceState.editMessage == nil, let peer = state.renderedPeer?.peer else { return false }
        if let group = peer as? TelegramGroup { return !group.hasBannedPermission(.banSendInstantVideos) }
        if let channel = peer as? TelegramChannel { return channel.hasBannedPermission(.banSendInstantVideos) == nil }
        return peer is TelegramUser
    }
}
