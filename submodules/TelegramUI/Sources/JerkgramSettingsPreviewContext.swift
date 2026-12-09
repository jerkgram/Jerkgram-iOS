import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ContextUI
import ChatMessageItemView

// Ordinary-chat owner: ChatMessageContextExtractedContentSource in
// ChatMessageContextControllerContentSource.swift, pinned Telegram 13.2.
// Host substitutions: the selected in-memory bubble replaces history enumeration;
// the settings viewport replaces chatNode.frameForVisibleArea(). There is no
// engine subscription: the sample is intentionally absent from Postbox. Like the
// native custom-contents branch, dismissal follows the hosting presentation.
// No transition surface exists in this host; use the native nil-surface fallback
// also used by ordinary chat snapshot/overlay mode, not a Recent Actions source.
private final class JerkgramSettingsPreviewExtractedSource: ContextExtractedContentSource {
    let keepInPlace = false
    let ignoreContentTouches = false
    let blurBackground = true
    let centerVertically = false
    let keepDefaultContentTouches = false
    private weak var node: ChatMessageItemView?
    private let stableId: UInt32
    private let selectAll: Bool
    private let visibleArea: () -> CGRect?
    var shouldBeDismissed: Signal<Bool, NoError> { return .single(false) }
    init(node: ChatMessageItemView, stableId: UInt32, selectAll: Bool, visibleArea: @escaping () -> CGRect?) {
        self.node = node; self.stableId = stableId; self.selectAll = selectAll; self.visibleArea = visibleArea
    }
    func takeView() -> ContextControllerTakeViewInfo? {
        guard let node, let item = node.item,
              item.content.contains(where: { $0.0.stableId == self.stableId }),
              let content = node.getMessageContextSourceNode(stableId: self.selectAll ? nil : self.stableId),
              let area = self.visibleArea() else {
            NSLog("[JerkgramPreviewHold] extraction rejected")
            return nil
        }
        NSLog("[JerkgramPreviewHold] extracted native bubble")
        return ContextControllerTakeViewInfo(containingItem: .node(content), contentAreaInScreenSpace: area, sourceTransitionSurface: nil)
    }
    func putBack() -> ContextControllerPutBackViewInfo? {
        guard let node, let item = node.item,
              item.content.contains(where: { $0.0.stableId == self.stableId }),
              let area = self.visibleArea() else { return nil }
        return ContextControllerPutBackViewInfo(contentAreaInScreenSpace: area, sourceTransitionSurface: nil)
    }
}

func jerkgramBuildSettingsPreviewContextController(presentationData: PresentationData, message: EngineMessage, selectAll: Bool, node: ASDisplayNode, recognizer: UIGestureRecognizer?, visibleArea: @escaping () -> CGRect?, historyTitle: String, openHistory: @escaping () -> Void) -> ViewController? {
    guard let node = node as? ChatMessageItemView, let item = node.item,
          item.content.contains(where: { $0.0.stableId == message.stableId }),
          visibleArea() != nil else { return nil }
    let source = JerkgramSettingsPreviewExtractedSource(node: node, stableId: message.stableId, selectAll: selectAll, visibleArea: visibleArea)
    let action = ContextMenuActionItem(text: historyTitle, icon: { theme in
        generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Copy"), color: theme.actionSheet.primaryTextColor)
    }, action: { controller, _ in
        controller?.dismiss(completion: {
            NSLog("[JerkgramPreviewHold] context dismissed; presenting history")
            openHistory()
        })
    })
    return makeContextController(presentationData: presentationData, source: .extracted(source), items: .single(ContextController.Items(content: .list([.action(action)]))), recognizer: recognizer as? TapLongTapOrDoubleTapGestureRecognizer, gesture: recognizer as? ContextGesture)
}
