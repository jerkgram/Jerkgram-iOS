import Postbox
import SwiftSignalKit

private func supportsGroupFiltering(_ peer: Peer?) -> Bool {
    if peer is TelegramGroup { return true }
    if let channel = peer as? TelegramChannel, case .group = channel.info { return true }
    return false
}

public extension TelegramEngine {
    /// Observe only peers represented on this surface. Unknown status
    /// leaves an actor visible. Never request a remote block list here.
    func blockedGroupActors(_ ids: Set<PeerId>) -> Signal<Set<PeerId>, NoError> {
        guard !ids.isEmpty else { return .single([]) }
        let keys = ids.map { TelegramEngine.EngineData.Item.Peer.IsBlocked(id: $0) }
        return self.data.subscribe(EngineDataMap(keys))
        |> map { statuses -> Set<PeerId> in
            var blocked = Set<PeerId>()
            for (id, status) in statuses where status.knownValue == true { blocked.insert(id) }
            return blocked
        }
        |> distinctUntilChanged
    }

    /// The chat button has its own native count (including thread scope).
    /// Read a bounded tail only when there is something to subtract.
    func visibleGroupUnreadCount(peerId: PeerId, threadId: Int64?, count: Int, hideBlocked: Bool = true, hidden: Set<PeerId> = []) -> Signal<Int, NoError> {
        guard count > 0 else { return .single(count) }
        let own = self.account.peerId
        // A private chat's incoming sender is its peer. Global rules for
        // other users and a forwarded attribution in Saved Messages do not
        // require opening a history window. Group/channel senders can differ.
        if peerId.namespace == Namespaces.Peer.CloudUser, peerId == own || !hidden.contains(peerId) {
            return .single(count)
        }
        return self.account.postbox.transaction { transaction -> ([PeerId: Int], Bool) in
            let filterBlocked = hideBlocked && supportsGroupFiltering(transaction.getPeer(peerId))
            guard filterBlocked || !hidden.isEmpty else { return ([:], false) }
            let limit = min(480, max(32, count)) + 32
            let history = transaction.getMessagesHistoryViewState(
                input: .single(peerId: peerId, threadId: threadId),
                ignoreMessagesInTimestampRange: nil, ignoreMessageIds: [],
                count: limit, clipHoles: true, anchor: .upperBound,
                namespaces: .just(Set([Namespaces.Message.Cloud]))
            )
            var counts: [PeerId: Int] = [:]
            for entry in history.entries where !entry.isRead {
                let message = entry.message
                guard message.id.peerId == peerId, message.flags.contains(.Incoming),
                      let author = message.author?.id, author != own, author.namespace == Namespaces.Peer.CloudUser else { continue }
                counts[author, default: 0] += 1
            }
            return (counts, filterBlocked)
        }
        |> mapToSignal { counts, filterBlocked -> Signal<Int, NoError> in
            guard !counts.isEmpty else { return .single(count) }
            let actors: Signal<Set<PeerId>, NoError> = filterBlocked ? self.blockedGroupActors(Set(counts.keys)) : .single([])
            return actors |> map { blocked in
                max(0, count - EnginePeerReadCounters.hiddenGroupCount(counts, blocked: blocked.union(hidden)))
            }
        }
        |> distinctUntilChanged
    }

    func canFilterGroupReactions(_ message: EngineMessage) -> Bool {
        let value = message._asMessage()
        return supportsGroupFiltering(value.peers[value.id.peerId]) && value.reactionsAttribute?.isTags != true
    }

    func visibleGroupReactions(_ state: EngineMessageReactionListContext.State) -> Signal<EngineMessageReactionListContext.State, NoError> {
        let own = self.account.peerId
        var ids = Set<PeerId>()
        for item in state.items where item.reaction != nil && item.peer.id != own {
            if item.peer.id.namespace == Namespaces.Peer.CloudUser { ids.insert(item.peer.id) }
        }
        return self.blockedGroupActors(ids)
        |> map { state.groupPresentation(excluding: $0, account: own) }
    }
}

public extension EngineMessageReactionListContext.State {
    /// The engine publishes cumulative deduplicated pages. Subtract every
    /// known hidden row once, without consuming the next offset or changing
    /// read receipts. A peer who merely read the message is not a reactor.
    func groupPresentation(excluding blocked: Set<PeerId>, account: PeerId) -> Self {
        guard !blocked.isEmpty else { return self }
        var result = self
        result.items.removeAll { item in
            item.reaction != nil && item.peer.id != account && blocked.contains(item.peer.id)
        }
        let removed = self.items.count - result.items.count
        result.totalCount = max(result.items.count, max(0, self.totalCount) - removed)
        return result
    }
}
