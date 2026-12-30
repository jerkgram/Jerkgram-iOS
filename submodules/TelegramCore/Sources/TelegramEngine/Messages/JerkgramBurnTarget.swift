import Foundation
import Postbox
internal import TelegramApi
import SwiftSignalKit

/// A short-lived confirmation refers to one incoming message revision.
/// Keep no attachment, preview or account alive while the menu is open.
public struct JerkgramBurnTarget: Equatable {
    let accountPeerId: PeerId
    let messageId: MessageId
    private let stableId: UInt32
    private var stableVersion: UInt32
    private let globallyUniqueId: Int64?
    private let mediaId: MediaId?
    private let authorId: PeerId?
    private let editDate: Int32?
    private let timestamp: Int32
    private let timeout: Int32
    private let removalMarkerIsRound: Bool?
    fileprivate var recordingRemovalMarker: Bool { self.removalMarkerIsRound != nil }

    public var isViewOnce: Bool { self.timeout == viewOnceTimeout }

    // Secret messages use an absolute removal deadline.
    var expiresOnConsumption: Bool {
        return self.isViewOnce && self.messageId.peerId.namespace == Namespaces.Peer.SecretChat
    }

    static func isSinglePlayRecording(_ message: Message, includeRemovalMarker: Bool = false) -> Bool {
        guard message.id.peerId.namespace != Namespaces.Peer.SecretChat, message.media.count == 1,
              let file = message.media.first as? TelegramMediaFile, file.isVoice || file.isInstantVideo else { return false }
        return message.attributes.contains {
            ($0 as? AutoclearTimeoutMessageAttribute)?.timeout == viewOnceTimeout ||
                (includeRemovalMarker && ($0 as? AutoremoveTimeoutMessageAttribute)?.timeout == viewOnceTimeout)
        }
    }

    public init?(message: Message, accountPeerId: PeerId) {
        self.init(message: message, accountPeerId: accountPeerId, afterReceipt: false)
    }

    private init?(message: Message, accountPeerId: PeerId, afterReceipt: Bool) {
        let id = message.id
        guard message.flags.contains(.Incoming), id.peerId != accountPeerId,
              message.author?.id != accountPeerId, message.media.count == 1,
              message.media[0] is TelegramMediaImage || message.media[0] is TelegramMediaFile else {
            return nil
        }

        let secret = id.peerId.namespace == Namespaces.Peer.SecretChat
        if secret {
            guard id.namespace == Namespaces.Message.SecretIncoming, message.globallyUniqueId != nil,
                  (message.peers[id.peerId] as? TelegramSecretChat)?.embeddedState == .active else { return nil }
        } else {
            guard id.namespace == Namespaces.Message.Cloud, id.id > 0,
                  id.peerId.namespace == Namespaces.Peer.CloudUser || id.peerId.namespace == Namespaces.Peer.CloudGroup || id.peerId.namespace == Namespaces.Peer.CloudChannel else { return nil }
        }

        var mediaTimeout: Int32?
        var recordingRemovalMarker = false
        var playback: ConsumableContentMessageAttribute?
        for attribute in message.attributes {
            if let content = attribute as? ConsumableContentMessageAttribute {
                guard playback == nil else { return nil }
                playback = content
            } else if let clear = attribute as? AutoclearTimeoutMessageAttribute {
                guard !secret, mediaTimeout == nil, clear.timeout > 0,
                      afterReceipt || (clear.countdownBeginTime ?? 0) == 0 else { return nil }
                mediaTimeout = clear.timeout
            } else if secret, let remove = attribute as? AutoremoveTimeoutMessageAttribute {
                guard mediaTimeout == nil, remove.timeout > 0, (remove.countdownBeginTime ?? 0) == 0,
                      message.containsSecretMedia else { return nil }
                mediaTimeout = remove.timeout
            } else if let remove = attribute as? AutoremoveTimeoutMessageAttribute, remove.timeout == viewOnceTimeout {
                // The voice player recognises either timer representation. Only an
                // unstarted single-play recording can use the removal marker in a
                // cloud chat. Never start, replace or consume a chat deletion timer.
                guard mediaTimeout == nil, (remove.countdownBeginTime ?? 0) == 0,
                      Self.isSinglePlayRecording(message, includeRemovalMarker: true) else { return nil }
                recordingRemovalMarker = true
                mediaTimeout = remove.timeout
            }
        }
        // A cloud chat's auto-delete period is independent of its media
        // timer. In secret chats photos can lack a consumable attribute.
        guard let mediaTimeout else { return nil }
        if secret {
            guard playback?.consumed != true else { return nil }
        } else if afterReceipt {
            guard playback?.consumed == true,
                  !Self.isSinglePlayRecording(message) || playback?.playbackAcknowledged == true else { return nil }
        } else if playback?.consumed != false {
            // Voice and round-video imports use the ordinary playback bit even
            // when a live single-play timer is present. A real receipt wins.
            guard Self.isSinglePlayRecording(message, includeRemovalMarker: true), playback?.playbackAcknowledged != true else { return nil }
        }
        self.accountPeerId = accountPeerId
        self.messageId = id
        self.stableId = message.stableId
        self.stableVersion = message.stableVersion
        self.globallyUniqueId = message.globallyUniqueId
        self.mediaId = message.media[0].id
        self.authorId = message.author?.id
        self.editDate = (message.attributes.first { $0 is EditedMessageAttribute } as? EditedMessageAttribute)?.date
        self.timestamp = message.timestamp
        self.timeout = mediaTimeout
        self.removalMarkerIsRound = recordingRemovalMarker ? (message.media[0] as? TelegramMediaFile)?.isInstantVideo : nil
    }

    func matchesAfterReceipt(_ message: Message, accountPeerId: PeerId) -> Bool {
        if message.stableVersion == self.stableVersion {
            return JerkgramBurnTarget(message: message, accountPeerId: accountPeerId) == self
        }
        // A read update can arrive just before the response to the same action.
        // Accept one playback transition only for the original, unedited attachment.
        guard self.mediaId != nil, message.stableVersion == self.stableVersion &+ 1,
              var updated = JerkgramBurnTarget(message: message, accountPeerId: accountPeerId, afterReceipt: true) else { return false }
        updated.stableVersion = self.stableVersion
        return updated == self
    }

    func alreadyExpired(_ message: Message, accountPeerId: PeerId) -> Bool {
        // A receipt can expire one-shot media before the RPC returns.
        let revision = message.stableVersion &- self.stableVersion
        guard accountPeerId == self.accountPeerId, message.id == self.messageId,
              message.stableId == self.stableId, message.globallyUniqueId == self.globallyUniqueId,
              message.author?.id == self.authorId, message.flags.contains(.Incoming), message.timestamp == self.timestamp,
              message.media.count == 1, let expired = message.media[0] as? TelegramMediaExpiredContent,
              (message.attributes.first { $0 is EditedMessageAttribute } as? EditedMessageAttribute)?.date == self.editDate else { return false }
        if let round = self.removalMarkerIsRound {
            // Only the original recording's first consumption transition may
            // need conversion from a removal marker to the cloud media timer.
            let markers = message.attributes.compactMap { $0 as? AutoremoveTimeoutMessageAttribute }.filter { $0.timeout == viewOnceTimeout }
            let playback = message.attributes.compactMap { $0 as? ConsumableContentMessageAttribute }
            return revision == 1 && message.autoclearAttribute == nil && markers.count == 1
                && (markers[0].countdownBeginTime ?? 0) > 0 && expired.data == (round ? .videoMessage : .voiceMessage)
                && playback.count <= 1 && playback.first?.consumed != false
        }
        // The timer worker can remove the spent attribute before the response.
        return (revision == 1 || (revision == 2 && message.autoclearAttribute == nil))
            && message.attributes.contains { ($0 as? ConsumableContentMessageAttribute)?.consumed == true }
    }
}

public enum JerkgramBurnResult: Equatable {
    case sent
    case queued
    case inProgress
    case stale
    case unconfirmed
}

public extension TelegramEngine.Messages {
    func burnTimedMedia(_ target: JerkgramBurnTarget) -> Signal<JerkgramBurnResult, NoError> {
        let account = self.account
        guard target.accountPeerId == account.peerId else { return .single(.stale) }
        let pending = self.pendingBurns
        let id = target.messageId
        return deferred {
            var inserted = false
            _ = pending.modify { ids in
                var ids = ids
                inserted = ids.insert(id).inserted
                return ids
            }
            guard inserted else { return .single(.inProgress) }
            // A retry can start inside the failure callback. Release this
            // request before publishing its result and exactly once, so late
            // disposal cannot clear the retry's pending entry.
            let release = ActionDisposable {
                _ = pending.modify { $0.subtracting([id]) }
            }

            return account.postbox.transaction { transaction -> Signal<JerkgramBurnResult, NoError> in
                guard let message = transaction.getMessage(id),
                      JerkgramBurnTarget(message: message, accountPeerId: account.peerId) == target else {
                    return .single(.stale)
                }
                if id.peerId.namespace == Namespaces.Peer.SecretChat {
                    guard let state = transaction.getPeerChatState(id.peerId) as? SecretChatState else {
                        return .single(.stale)
                    }
                    switch state.embeddedState {
                    case .handshake, .terminated:
                        return .single(.stale)
                    case .basicLayer, .sequenceBasedLayer:
                        consumeMessageContent(transaction: transaction, accountPeerId: account.peerId, message: message, target: target, jerkgramOptions: account.jerkgramOptions)
                        return .single(.queued)
                    }
                }

                // Only this explicitly confirmed receipt leaves the device. Ordinary reads
                // retain the account's suppression rules and never enter this path.
                let receipt: Signal<Bool, NoError>
                if id.peerId.namespace == Namespaces.Peer.CloudChannel {
                    guard let peer = transaction.getPeer(id.peerId), let channel = apiInputChannel(peer) else {
                        return .single(.unconfirmed)
                    }
                    receipt = account.network.request(Api.functions.channels.readMessageContents(channel: channel, id: [id.id]), automaticFloodWait: false, failOnServerErrors: true)
                    |> map { result -> Bool in
                        if case .boolTrue = result { return true }
                        return false
                    }
                    |> `catch` { _ in .single(false) }
                } else {
                    receipt = account.network.request(Api.functions.messages.readMessageContents(id: [id.id]), automaticFloodWait: false, failOnServerErrors: true)
                    |> map { result -> Bool in
                        switch result {
                        case let .affectedMessages(data):
                            account.stateManager.addUpdateGroups([.updatePts(pts: data.pts, ptsCount: data.ptsCount)])
                            return true
                        }
                    }
                    |> `catch` { _ in .single(false) }
                }
                return receipt
                |> timeout(15.0, queue: .concurrentDefaultQueue(), alternate: .single(false))
                |> then(.single(false))
                |> take(1)
                |> mapToSignal { confirmed -> Signal<JerkgramBurnResult, NoError> in
                    guard confirmed else { return .single(.unconfirmed) }
                    return account.postbox.transaction { transaction -> JerkgramBurnResult in
                        guard let message = transaction.getMessage(id) else { return .stale }
                        if target.alreadyExpired(message, accountPeerId: account.peerId) {
                            if !target.recordingRemovalMarker { return .sent }
                        } else if !target.matchesAfterReceipt(message, accountPeerId: account.peerId) {
                            return .stale
                        }
                        markMessageContentAsConsumedRemotely(transaction: transaction, messageId: id, consumeDate: nil, confirmedBurn: true, jerkgramOptions: account.jerkgramOptions)
                        return .sent
                    }
                }
            }
            |> switchToLatest
            |> beforeNext { _ in release.dispose() }
            |> afterDisposed { release.dispose() }
        }
    }
}
