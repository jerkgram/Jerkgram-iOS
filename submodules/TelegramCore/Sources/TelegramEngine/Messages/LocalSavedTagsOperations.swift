import Foundation
import Postbox

func _internal_localSavedTagsEligible(_ id: MessageId, selfPeerId: PeerId) -> Bool {
    return id.peerId == selfPeerId && id.namespace == Namespaces.Message.Cloud && id.id > 0
}
func _internal_localSavedTagsPage(transaction: Transaction, selfPeerId: PeerId, tagId: String, cursor: LocalSavedTagsCursor?, direction: LocalSavedTagsDirection) -> Result<(LocalSavedTagsPage, [Message]), LocalSavedTagsError> {
    switch transaction.localSavedTagsPage(selfPeerId: selfPeerId, tagId: tagId, cursor: cursor, direction: direction, limit: 45) {
    case let .failure(error): return .failure(error)
    case let .success(page):
        guard cursor == nil || cursor?.revision == page.revision else { return .failure(.invalidPage) }
        return .success((page, page.messages.compactMap { transaction.getMessage($0.id) }))
    }
}
