import Postbox
import XCTest
@testable import TelegramCore

final class GroupReactionPresentationTests: XCTestCase {
    func testOwnAnonymousAndUnattributedCountsArePreserved() {
        let own = PeerId(1)
        let other = PeerId(2)
        let reaction = MessageReaction.Reaction.builtin("👍")
        let recent = ReactionsMessageAttribute.RecentPeer(value: reaction, isLarge: false, isUnseen: false, isMy: false, peerId: other, timestamp: nil)
        let anonymous = ReactionsMessageAttribute.TopPeer(peerId: other, count: 10, isTop: false, isMy: false, isAnonymous: true)
        let hidden = ReactionsMessageAttribute.TopPeer(peerId: other, count: 2, isTop: false, isMy: false, isAnonymous: false)
        let mine = ReactionsMessageAttribute.TopPeer(peerId: own, count: 1, isTop: false, isMy: true, isAnonymous: false)
        let input = ReactionsMessageAttribute(canViewList: true, isTags: false, reactions: [.init(value: reaction, count: 6, chosenOrder: 0)], recentPeers: [recent, recent], topPeers: [anonymous, hidden, mine])
        XCTAssertTrue(input.groupPresentation(excluding: [], account: own) === input)
        let visible = input.groupPresentation(excluding: [own, other], account: own)
        XCTAssertEqual(visible.reactions.first?.count, 4)
        XCTAssertEqual(visible.reactions.first?.chosenOrder, 0)
        XCTAssertEqual(visible.topPeers, [anonymous, mine])
        XCTAssertTrue(visible.recentPeers.isEmpty)
        XCTAssertEqual(input.recentPeers.count, 2)
        XCTAssertEqual(input.reactions.first?.count, 6)
    }

    func testAmbiguousTopActorCannotSubtractFromAnotherPill() {
        let hidden = PeerId(2)
        let first = MessageReaction(value: .builtin("A"), count: 2, chosenOrder: nil)
        let second = MessageReaction(value: .stars, count: 4, chosenOrder: nil)
        let recent = ReactionsMessageAttribute.RecentPeer(value: first.value, isLarge: false, isUnseen: false, isMy: false, peerId: hidden, timestamp: nil)
        let top = ReactionsMessageAttribute.TopPeer(peerId: PeerId(3), count: 3, isTop: true, isMy: false, isAnonymous: false)
        let input = ReactionsMessageAttribute(canViewList: true, isTags: false, reactions: [first, second], recentPeers: [recent], topPeers: [top])
        let visible = input.groupPresentation(excluding: [hidden, PeerId(3)], account: PeerId(1))
        XCTAssertEqual(visible.reactions, [MessageReaction(value: first.value, count: 1, chosenOrder: nil), second])
        XCTAssertTrue(visible.topPeers.isEmpty)
        XCTAssertTrue(visible.recentPeers.isEmpty)
    }

    func testTopActorAppliedAfterLastOtherKindDisappears() {
        let hidden = PeerId(2)
        let first = MessageReaction(value: .builtin("A"), count: 1, chosenOrder: nil)
        let second = MessageReaction(value: .stars, count: 4, chosenOrder: nil)
        let recent = ReactionsMessageAttribute.RecentPeer(value: first.value, isLarge: false, isUnseen: false, isMy: false, peerId: hidden, timestamp: nil)
        let top = ReactionsMessageAttribute.TopPeer(peerId: PeerId(3), count: 3, isTop: true, isMy: false, isAnonymous: false)
        let input = ReactionsMessageAttribute(canViewList: true, isTags: false, reactions: [first, second], recentPeers: [recent], topPeers: [top])
        let visible = input.groupPresentation(excluding: [hidden, PeerId(3)], account: PeerId(1))
        XCTAssertEqual(visible.reactions, [MessageReaction(value: second.value, count: 1, chosenOrder: nil)])
        XCTAssertEqual(input.reactions, [first, second])
        XCTAssertTrue(visible.topPeers.isEmpty)
    }

    func testPendingSelectionChangesAttributionBeforeFilteringAndStarsApplyOnce() throws {
        let own = PeerId(1)
        let hidden = PeerId(2)
        let leaders = [hidden, PeerId(3)].map { ReactionsMessageAttribute.TopPeer(peerId: $0, count: 2, isTop: true, isMy: false, isAnonymous: false) }
        let current = ReactionsMessageAttribute(canViewList: true, isTags: false, reactions: [
            MessageReaction(value: .stars, count: 12, chosenOrder: nil)
        ], recentPeers: [], topPeers: leaders)
        let pending = PendingReactionsMessageAttribute(accountPeerId: own, reactions: [
            .init(value: .custom(56), sendAsPeerId: nil)
        ], isLarge: false, storeAsRecentlyUsed: false, isTags: false)
        let stars = PendingStarsReactionsMessageAttribute(accountPeerId: own, count: 2, privacy: .anonymous)
        let source: [MessageAttribute] = [pending, current, stars]
        var copy = source
        XCTAssertNil(ReactionsMessageAttribute.groupPresentation(in: &copy, excluding: [], account: own))
        XCTAssertEqual(copy.count, 3)
        let visible = try XCTUnwrap(ReactionsMessageAttribute.groupPresentation(in: &copy, excluding: [hidden], account: own))
        let rendered = try XCTUnwrap(mergedMessageReactions(attributes: copy, isTags: false))
        XCTAssertEqual(rendered, visible)
        XCTAssertEqual(rendered.reactions.map(\.count), [14, 1])
        XCTAssertEqual(rendered.topPeers.compactMap(\.peerId), [PeerId(3), own])
        XCTAssertTrue(rendered.topPeers.last?.isAnonymous == true)
        XCTAssertNil(ReactionsMessageAttribute.groupPresentation(in: &copy, excluding: [hidden], account: own))
        XCTAssertTrue((source[0] as? PendingReactionsMessageAttribute) === pending)
        XCTAssertTrue((source[1] as? ReactionsMessageAttribute) === current)
        XCTAssertTrue((source[2] as? PendingStarsReactionsMessageAttribute) === stars)
        XCTAssertEqual(mergedMessageReactions(attributes: source, isTags: false)?.topPeers.count, 3)
        var again: [MessageAttribute] = [current]
        let normal = try XCTUnwrap(ReactionsMessageAttribute.groupPresentation(in: &again, excluding: [hidden, PeerId(3)], account: own))
        XCTAssertEqual(normal.reactions.map(\.count), [10])
        XCTAssertEqual(normal.topPeers, [])
    }

    func testHidingLastReactionRestoresEmptyStateWithoutDestroyingTags() {
        let other = PeerId(2)
        let actor = ReactionsMessageAttribute.RecentPeer(value: .builtin("A"), isLarge: false, isUnseen: false, isMy: false, peerId: other, timestamp: nil)
        for tags in [true, false] {
            let item = ReactionsMessageAttribute(canViewList: true, isTags: tags, reactions: [
                MessageReaction(value: actor.value, count: 1, chosenOrder: nil)
            ], recentPeers: [actor], topPeers: [])
            var copy: [MessageAttribute] = [item]
            let changed = ReactionsMessageAttribute.groupPresentation(in: &copy, excluding: [other], account: PeerId(1))
            XCTAssertEqual(changed != nil, !tags)
            XCTAssertEqual(mergedMessageReactions(attributes: copy, isTags: tags), tags ? item : nil)
            XCTAssertEqual(item.reactions.first?.count, 1)
        }
    }
}
