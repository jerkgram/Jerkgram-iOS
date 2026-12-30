import Postbox
import SwiftSignalKit

// The queue and the current track must observe the same Postbox revision
// for the message, basic peer and both copy-protection flags.
public struct JerkgramTideSnapshot {
    fileprivate let ids: Set<EngineMessage.Id>
    fileprivate let snapshot: CombinedView?

    public func entry(_ id: EngineMessage.Id) -> (message: EngineRawMessage, peer: EngineRawPeer, user: CachedUserData?)? {
        guard let snapshot, ids.contains(id),
              let messages = snapshot.views[.messages(ids)] as? MessagesView,
              let message = messages.messages[id],
              let peer = (snapshot.views[.basicPeer(id.peerId)] as? BasicPeerView)?.peer,
              peer.id == id.peerId else { return nil }
        let data = snapshot.views[.cachedPeerData(peerId: id.peerId)] as? CachedPeerDataView
        return (message, peer, data?.cachedPeerData as? CachedUserData)
    }
}

public extension TelegramEngine.Messages {
    func jerkgramTideSnapshot(ids: Set<EngineMessage.Id>) -> Signal<JerkgramTideSnapshot, NoError> {
        let users = Set(ids.map(\.peerId).filter { $0.namespace == Namespaces.Peer.CloudUser })
        let key = PostboxViewKey.mediaAccess(messages: ids, cached: users)
        return self.account.postbox.combinedView(keys: [key])
        |> map { JerkgramTideSnapshot(ids: ids, snapshot: ($0.views[key] as? MediaAccessView)?.snapshot) }
    }

    func jerkgramTideProfileUser(_ id: EnginePeer.Id) -> Signal<CachedUserData?, NoError> {
        guard id.namespace == Namespaces.Peer.CloudUser else { return .single(nil) }
        let key = PostboxViewKey.mediaAccess(messages: [], cached: [id])
        return self.account.postbox.combinedView(keys: [key])
        |> map { view -> CachedUserData? in
            let snapshot = (view.views[key] as? MediaAccessView)?.snapshot
            let data = snapshot?.views[.cachedPeerData(peerId: id)] as? CachedPeerDataView
            return data?.cachedPeerData as? CachedUserData
        }
        |> distinctUntilChanged(isEqual: { $0?.flags == $1?.flags })
    }

    func jerkgramTideHistory(_ location: EngineChatLocationInput, anchor: EngineMessage.Index,
                             tag: EngineMessage.Tags, namespaces: EngineMessageIdNamespaces)
        -> Signal<(EngineRawMessageHistoryView, EngineViewUpdateType, EngineInitialMessageHistoryData?), NoError> {
        return self.account.postbox.aroundMessageHistoryViewForLocation(
            location, anchor: .index(anchor), ignoreMessagesInTimestampRange: nil, ignoreMessageIds: Set(), count: 80,
            fixedCombinedReadStates: nil, topTaggedMessageIdNamespaces: [], tag: .tag(tag),
            appendMessagesFromTheSameGroup: false, namespaces: namespaces, orderStatistics: [])
    }
}
