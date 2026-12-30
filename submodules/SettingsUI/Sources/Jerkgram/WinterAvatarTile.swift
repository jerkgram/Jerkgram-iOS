import Foundation
import UIKit
import AsyncDisplayKit
import Display
import AvatarNode
import AccountContext
import TelegramCore
import TelegramPresentationData
import PeerNameColorItem
import PeerNameColorScreen

// Only the large preview gets a live player. Slots reuse the same local-only
// peer and predecoded posters. Both halves of the pair share one tap target.
final class WinterAvatarTile: ASDisplayNode {
    private final class Slot: ASDisplayNode {
        let avatar: AvatarNode
        let placeholder = ASImageNode()
        let image = ASImageNode()
        let ring = ASImageNode()

        init(diameter: CGFloat) {
            avatar = AvatarNode(font: avatarPlaceholderFont(size: floor(diameter * 16 / 37)))
            super.init()
            ring.displaysAsynchronously = false
            image.displaysAsynchronously = false
            addSubnode(ring)
            addSubnode(avatar)
            placeholder.displaysAsynchronously = false
            addSubnode(placeholder)
            addSubnode(image)
        }
    }

    private var slots: [Slot] = []

    func update(size: CGSize, context: AccountContext, theme: PresentationTheme, peer: EnginePeer?,
                selected: Bool, choices: [WinterSettings.Decoration], images: [WinterSettings.Decoration: UIImage],
                renderer: WinterPreviewRendering?) {
        self.isUserInteractionEnabled = false
        self.accessibilityElementsHidden = true
        let pair = choices.count == 2
        let step = pair ? size.width * 0.5 : size.width
        let diameter = max(1, min(pair ? 44 : 60, floor(step - (pair ? 9 : 18))))
        if slots.count != choices.count {
            for slot in slots { slot.removeFromSupernode() }
            slots = choices.map { _ in Slot(diameter: diameter) }
            for slot in slots { addSubnode(slot) }
        }
        for (index, choice) in choices.enumerated() {
            let slot = slots[index]
            slot.frame = CGRect(x: CGFloat(index) * step, y: 0, width: step, height: size.height)
            let frame = CGRect(x: floor((step - diameter) / 2), y: floor((size.height - diameter) / 2),
                               width: diameter, height: diameter)
            slot.avatar.isHidden = peer == nil
            slot.avatar.setPeer(context: context, theme: theme, peer: peer, displayDimensions: frame.size)
            slot.placeholder.image = peer == nil ? winterNeutralAvatarImage : nil
            slot.placeholder.frame = frame
            slot.avatar.frame = frame
            slot.ring.frame = frame.insetBy(dx: -4, dy: -4)
            slot.ring.image = selected ? generatePeerNameColorRingImage(color: theme.list.itemAccentColor, size: slot.ring.frame.size) : nil
            slot.image.image = images[choice]
            slot.image.frame = renderer?.posterFrame(avatar: frame, choice: choice) ?? .zero
        }
    }
}
