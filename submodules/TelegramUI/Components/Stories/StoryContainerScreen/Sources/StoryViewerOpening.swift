import Foundation
import AccountContext
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore

/// One visit, one current author. A cached or preloaded item is not a decision
/// to open it. Keep the concrete content context for list editing and navigation.
public final class StoryViewerOpening {
    let context: AccountContext
    let content: StoryContentContext
    let confirmsAuthors: Bool
    private var approvedAuthor: EnginePeer.Id?
    private var requestedAuthor: EnginePeer.Id?
    private var request: MetaDisposable?

    public init(context: AccountContext, content: StoryContentContext) {
        self.context = context
        self.content = content
        self.confirmsAuthors = context.account.jerkgramOptions.current.contains(.confirmStoryView)
    }

    deinit {
        self.request?.dispose()
    }

    /// The caller hides its transition source and starts the viewer only on next.
    /// Completion without a value is cancellation, including an account switch.
    public var state: Signal<StoryContentContextState, NoError> {
        self.admittedState(self.content.state)
    }

    /// Member lists can emit a placeholder before the requested author is ready.
    public var stateWithItem: Signal<StoryContentContextState, NoError> {
        self.admittedState(self.content.state |> filter { $0.slice != nil })
    }

    private func admittedState(_ source: Signal<StoryContentContextState, NoError>) -> Signal<StoryContentContextState, NoError> {
        guard self.confirmsAuthors else { return source }
        return source
        |> take(1)
        |> deliverOnMainQueue
        |> mapToSignal { [self] state -> Signal<StoryContentContextState, NoError> in
            guard let slice = state.slice else { return .single(state) }
            let peer = slice.effectivePeer
            guard peer.id == slice.item.id.peerId else { return .complete() }
            if peer.id == self.context.account.peerId {
                self.approvedAuthor = peer.id
                return .single(state)
            }
            return JerkgramActionConfirmation.story.request(context: self.context, peer: peer)
            |> mapToSignal { [self] accepted -> Signal<StoryContentContextState, NoError> in
                guard accepted, let current = self.content.stateValue,
                      let displayed = current.slice, displayed.effectivePeer.id == peer.id,
                      displayed.item.id.peerId == peer.id else {
                    return .complete()
                }
                self.approvedAuthor = peer.id
                return .single(current)
            }
        }
    }

    var isWaiting: Bool { self.request != nil }

    func cancel() {
        let request = self.request
        self.request = nil
        self.requestedAuthor = nil
        request?.dispose()
    }

    func mayDisplay(_ slice: StoryContentContextState.FocusedSlice) -> Bool {
        guard self.confirmsAuthors else { return true }
        let author = slice.effectivePeer.id
        return slice.item.id.peerId == author && (author == self.context.account.peerId || author == self.approvedAuthor)
    }

    /// Preserve the last accepted frame while the engine changes focus.
    /// Refreshes of the same author update the pending slice, never the consent.
    func admitCurrent(resolved: @escaping (Bool) -> Void) -> Bool {
        guard self.confirmsAuthors else { return true }
        guard let slice = self.content.stateValue?.slice else {
            self.cancel()
            return true
        }
        let author = slice.effectivePeer
        if self.mayDisplay(slice) {
            self.cancel()
            self.approvedAuthor = author.id
            return true
        }
        guard self.requestedAuthor != author.id else { return false }
        self.cancel()
        let request = MetaDisposable()
        self.request = request
        self.requestedAuthor = author.id
        // UIKit must finish the pan or the layout pass before presenting a sheet.
        Queue.mainQueue().justDispatch { [weak self, weak request] in
            guard let self, let request, self.request === request else { return }
            guard let current = self.content.stateValue?.slice, current.item.id.peerId == author.id,
                  current.effectivePeer.id == author.id else {
                self.cancel()
                resolved(false)
                return
            }
            request.set(JerkgramActionConfirmation.story.request(context: self.context, peer: author).start(next: { [weak self, weak request] accepted in
                guard let self, let request, self.request === request else { return }
                self.request = nil
                self.requestedAuthor = nil
                guard accepted, let latest = self.content.stateValue?.slice,
                      latest.effectivePeer.id == author.id, latest.item.id.peerId == author.id else {
                    resolved(false)
                    return
                }
                self.approvedAuthor = author.id
                resolved(true)
            }))
        }
        return false
    }

    func markAsSeen(id: EngineStoryId) {
        if self.confirmsAuthors {
            guard !self.isWaiting, let slice = self.content.stateValue?.slice,
                  self.mayDisplay(slice), id == slice.item.id else { return }
        }
        self.content.markAsSeen(id: id)
    }
}
