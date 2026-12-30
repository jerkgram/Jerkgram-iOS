import Foundation
import Postbox

func jerkgramRetainsExcluded(_ transaction: Transaction, peerId: PeerId) -> Bool {
    guard let instance = transaction.jerkgramHistoryOwnerInstance,
          let account = transaction.getState() as? AuthorizedAccountState, !account.isTestingEnvironment else { return false }
    return JerkgramLegacyProfileHistoryLifecycle.shared.retainsExcluded(instance: instance,
        account: account.peerId.toInt64(), chat: peerId.toInt64())
}

public func jerkgramIsRetainedExcludedChat(_ peer: Peer?) -> Bool {
    if let peer = peer as? TelegramChannel {
        return peer.participationStatus == .kicked && peer.flags.contains(.jerkgramRetainedExcluded)
    }
    if let peer = peer as? TelegramGroup {
        return peer.membership == .Removed && peer.flags.contains(.jerkgramRetainedExcluded)
    }
    return false
}

func jerkgramRetainExcludedPeer(previous: Peer?, updated: Peer, enabled: Bool) -> Peer {
    guard previous?.id == updated.id else { return jerkgramClearingRetainedFlag(updated) }
    if let previous = previous as? TelegramChannel, let updated = updated as? TelegramChannel,
       !updated.flags.contains(.isMonoforum), updated.restrictionInfo == nil, previous.restrictionInfo == nil,
       updated.hasBannedPermission(.banReadMessages) == nil,
       JerkgramRetainedChatPolicy.keep(excluded: updated.participationStatus == .kicked, wasMember: previous.participationStatus == .member, wasRetained: jerkgramIsRetainedExcludedChat(previous), enabled: enabled) {
        var flags = updated.flags
        if previous.flags.contains(.copyProtectionEnabled) { flags.insert(.copyProtectionEnabled) }
        flags.insert(.jerkgramRetainedExcluded)
        flags.remove(.isCreator)
        flags.remove(.hasVoiceChat)
        flags.remove(.hasActiveVoiceChat)
        return TelegramChannel(id: previous.id, accessHash: updated.accessHash, title: updated.title.isEmpty ? previous.title : updated.title, username: previous.username, photo: previous.photo, creationDate: previous.creationDate, version: updated.version, participationStatus: updated.participationStatus, info: previous.info, flags: flags, restrictionInfo: updated.restrictionInfo ?? previous.restrictionInfo, adminRights: nil, bannedRights: updated.bannedRights, defaultBannedRights: updated.defaultBannedRights ?? previous.defaultBannedRights, usernames: previous.usernames, storiesHidden: previous.storiesHidden, nameColor: previous.nameColor, backgroundEmojiId: previous.backgroundEmojiId, profileColor: previous.profileColor, profileBackgroundEmojiId: previous.profileBackgroundEmojiId, emojiStatus: previous.emojiStatus, approximateBoostLevel: previous.approximateBoostLevel, subscriptionUntilDate: previous.subscriptionUntilDate, verificationIconFileId: previous.verificationIconFileId, sendPaidMessageStars: previous.sendPaidMessageStars, linkedMonoforumId: previous.linkedMonoforumId, linkedCommunityId: previous.linkedCommunityId)
    }
    if let previous = previous as? TelegramGroup, let updated = updated as? TelegramGroup,
       !updated.hasBannedPermission(.banReadMessages),
       JerkgramRetainedChatPolicy.keep(excluded: updated.membership == .Removed && !updated.flags.contains(.deactivated), wasMember: previous.membership == .Member, wasRetained: jerkgramIsRetainedExcludedChat(previous), enabled: enabled) {
        var flags = updated.flags
        if previous.flags.contains(.copyProtectionEnabled) { flags.insert(.copyProtectionEnabled) }
        flags.insert(.jerkgramRetainedExcluded)
        flags.remove(.hasVoiceChat)
        flags.remove(.hasActiveVoiceChat)
        return TelegramGroup(id: updated.id, title: updated.title.isEmpty ? previous.title : updated.title, photo: previous.photo, participantCount: previous.participantCount, role: .member, membership: updated.membership, flags: flags, defaultBannedRights: updated.defaultBannedRights, migrationReference: previous.migrationReference, creationDate: previous.creationDate, version: updated.version)
    }
    return jerkgramClearingRetainedFlag(updated)
}

func jerkgramClearingRetainedFlag(_ peer: Peer) -> Peer {
    if let channel = peer as? TelegramChannel {
        return channel.withUpdatedFlags(channel.flags.subtracting(.jerkgramRetainedExcluded))
    } else if let group = peer as? TelegramGroup {
        return group.updateFlags(flags: group.flags.subtracting(.jerkgramRetainedExcluded), version: group.version)
    }
    return peer
}

func jerkgramClearRetainedExcludedChat(transaction: Transaction, peer: Peer) {
    let cleared = jerkgramClearingRetainedFlag(peer)
    jerkgramForgetKnownMembers(transaction: transaction, peerId: peer.id)
    updatePeersCustom(transaction: transaction, peers: [cleared], update: { _, _ in cleared })
}

private struct JerkgramRetainedMembersSnapshot: Codable {
    let version: Int32
    let owner: Int64
    let peer: Int64
    let data: Data
    let digest: Data
}

private func jerkgramRetainedMembersKey(peerId: PeerId) -> ItemCacheEntryId {
    let key = ValueBoxKey(length: 8)
    key.setInt64(0, value: peerId.toInt64())
    return ItemCacheEntryId(collectionId: applicationSpecificItemCacheCollectionId(58), key: key)
}

/// A missing record can be created. A foreign record or an unsupported
/// encoding must not be overwritten when an ordinary member page arrives.
private func jerkgramSavedMembers(transaction: Transaction, peerId: PeerId, allowMissing: Bool = false) -> [ChannelParticipant]? {
    guard let owner = transaction.getState() as? AuthorizedAccountState, !owner.isTestingEnvironment else { return nil }
    let raw: CodableEntry
    switch transaction.checkedItemCacheEntry(id: jerkgramRetainedMembersKey(peerId: peerId)) {
    case .failed:
        return nil
    case .missing:
        return allowMissing ? [] : nil
    case let .entry(value):
        raw = value
    }
    guard let entry = raw.get(JerkgramRetainedMembersSnapshot.self), CodableEntry(entry) == raw,
          entry.version == 1, entry.owner == owner.peerId.toInt64(), entry.peer == peerId.toInt64(),
          !entry.data.isEmpty, sha256Digest(entry.data) == entry.digest else { return nil }
    let members = CachedChannelParticipants(decoder: PostboxDecoder(buffer: MemoryBuffer(data: entry.data)))
    let encoded = PostboxEncoder()
    members.encode(encoded)
    guard encoded.makeData() == entry.data else { return nil }
    return members.participants
}

func jerkgramForgetKnownMembers(transaction: Transaction, peerId: PeerId) {
    if jerkgramSavedMembers(transaction: transaction, peerId: peerId) != nil {
        transaction.removeItemCacheEntry(id: jerkgramRetainedMembersKey(peerId: peerId))
    }
}

func jerkgramSaveKnownChannelMembers(transaction: Transaction, accountPeerId: PeerId, peerId: PeerId, participants: [ChannelParticipant]) {
    guard (transaction.getState() as? AuthorizedAccountState)?.peerId == accountPeerId,
          jerkgramRetainsExcluded(transaction, peerId: peerId),
          let channel = transaction.getPeer(peerId) as? TelegramChannel, channel.participationStatus == .member else { return }
    guard !participants.isEmpty, var known = jerkgramSavedMembers(transaction: transaction, peerId: peerId, allowMissing: true) else { return }
    let incomingIds = Set(participants.map { $0.peerId })
    known.removeAll { incomingIds.contains($0.peerId) }
    known.append(contentsOf: participants)
    // Keep a bounded snapshot of members actually loaded, not a fabricated full roster.
    let encoder = PostboxEncoder()
    CachedChannelParticipants(participants: Array(known.suffix(4096))).encode(encoder)
    let data = encoder.makeData()
    if let entry = CodableEntry(JerkgramRetainedMembersSnapshot(version: 1, owner: accountPeerId.toInt64(),
        peer: peerId.toInt64(), data: data, digest: sha256Digest(data))) {
        transaction.putItemCacheEntry(id: jerkgramRetainedMembersKey(peerId: peerId), entry: entry)
    }
}

func jerkgramRetainedChannelMembers(transaction: Transaction, peerId: PeerId, offset: Int32, limit: Int32) -> [RenderedChannelParticipant] {
    guard let participants = jerkgramSavedMembers(transaction: transaction, peerId: peerId) else { return [] }
    let page = participants.dropFirst(max(0, Int(offset))).prefix(max(0, Int(limit)))
    return page.compactMap { participant in
        guard let peer = transaction.getPeer(participant.peerId) else { return nil }
        return RenderedChannelParticipant(participant: participant, peer: EnginePeer(peer), peers: [peer.id: EnginePeer(peer)], presences: [:])
    }
}
