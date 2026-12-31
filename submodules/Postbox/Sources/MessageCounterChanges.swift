import Foundation

/// One in-flight refresh can see a reaction arrive, get read and disappear
/// between its two transactions. Deliver explicit reads on this Postbox's
/// queue only. Neither the transaction nor the journal owns a request.
public protocol MessageReactionReadObserver: AnyObject {
    var reactionMessageIds: Set<MessageId> { get }
    func didReadReactions(id: MessageId, attribute: MessageAttribute)
}

private struct WeakReactionReadObserver {
    weak var value: MessageReactionReadObserver?
}

/// The counter keys whose membership or count changed in this process, each with the mark of its latest change (in
/// memory: a page in flight does not survive a relaunch, so nothing needs it after one). A chat-list or topic page reads
/// the mark when its request goes out and writes nothing to a key changed after it: its answer can predate the change. A
/// change is seen once its transaction commits, so the page's own stores, in the transaction that writes it, are not a
/// race. Only the Postbox queue reads or writes it.
final class MessageCounterChanges {
    private(set) var mark: Int64 = 0
    private var changes: [MessageCounterKey: Int64] = [:]
    private var pending: [MessageCounterKey: Int64] = [:]
    private var reactionReads: [WeakReactionReadObserver] = []
    private var readTargets: [MessageId: [WeakReactionReadObserver]]?
    // A row read may finish before the overlapping read-all(s). Keep the
    // small, immutable action on this queue until those log entries leave.
    // No messages, transaction objects or account references are retained.
    private struct OverlappingRead {
        let tag: PeerOperationLogTag
        var indices: [Int32]
        let action: PendingMessageActionData
    }
    private var overlappingReads: [MessageId: OverlappingRead] = [:]

    func keepReactionView(id: MessageId, action: PendingMessageActionData, tag: PeerOperationLogTag, indices: [Int32]) {
        guard !indices.isEmpty else { return }
        if self.overlappingReads.count >= 64, self.overlappingReads[id] == nil, let first = self.overlappingReads.keys.first {
            self.overlappingReads.removeValue(forKey: first)
        }
        self.overlappingReads[id] = OverlappingRead(tag: tag, indices: indices, action: action)
    }

    func overlappingReactionView(id: MessageId) -> PendingMessageActionData? {
        return self.overlappingReads[id]?.action
    }

    func removedOperations(peerId: PeerId, tag: PeerOperationLogTag, indices: ClosedRange<Int32>) {
        guard !self.overlappingReads.isEmpty else { return }
        for (id, var read) in self.overlappingReads where id.peerId == peerId && read.tag == tag {
            guard read.indices.contains(where: indices.contains) else { continue }
            read.indices.removeAll(where: indices.contains)
            self.overlappingReads[id] = read.indices.isEmpty ? nil : read
        }
    }

    func observeReactionReads(_ observer: MessageReactionReadObserver) {
        self.reactionReads.removeAll { $0.value == nil }
        self.reactionReads.append(WeakReactionReadObserver(value: observer))
        self.readTargets = nil
    }

    func noteReactionRead(id: MessageId, attribute: MessageAttribute) {
        guard !self.reactionReads.isEmpty else { return }
        if self.reactionReads.count == 1 {
            if let value = self.reactionReads[0].value {
                if value.reactionMessageIds.contains(id) { value.didReadReactions(id: id, attribute: attribute) }
            } else {
                self.reactionReads.removeAll()
            }
            return
        }
        // A bulk read may touch thousands of rows. Build this lookup only
        // for overlapping refreshes and only for this write transaction.
        if self.readTargets == nil {
            self.reactionReads.removeAll { $0.value == nil }
            var targets: [MessageId: [WeakReactionReadObserver]] = [:]
            for entry in self.reactionReads {
                guard let observer = entry.value else { continue }
                for id in observer.reactionMessageIds {
                    targets[id, default: []].append(entry)
                }
            }
            self.readTargets = targets
        }
        if let targets = self.readTargets?[id] {
            for entry in targets { entry.value?.didReadReactions(id: id, attribute: attribute) }
        }
    }

    func note(_ key: MessageCounterKey) {
        self.mark += 1
        self.pending[key] = self.mark
    }

    func changed(_ key: MessageCounterKey, since mark: Int64) -> Bool {
        guard let change = self.changes[key] else {
            return false
        }
        return change > mark
    }

    /// The transaction's changes, seen from the next one.
    func commit() {
        self.readTargets = nil
        for (key, mark) in self.pending {
            self.changes[key] = mark
        }
        self.pending.removeAll()
    }
}
