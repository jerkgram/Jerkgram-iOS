import UIKit
import AsyncDisplayKit
import XCTest
import Display
@testable import PeerInfoScreen

final class PeerInfoScrollVisibilityTests: XCTestCase {
    @MainActor
    func testSupersededAvatarIsNotUsedDuringPeerRefresh() {
        let node = ImageNode()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        var requests = 0
        func requestPhoto() -> UIImage {
            requests += 1
            return image
        }
        node.contents = image.cgImage
        XCTAssertTrue(PeerInfoScreenNode.primaryMaterialImage(requestPhoto(), node: node, resource: "old", removed: []) === image)
        XCTAssertNil(PeerInfoScreenNode.primaryMaterialImage(requestPhoto(), node: node, resource: "old", removed: ["old"]))
        XCTAssertNil(PeerInfoScreenNode.primaryMaterialImage(requestPhoto(), node: node, resource: nil, removed: []))
        node.contents = nil
        XCTAssertNil(PeerInfoScreenNode.primaryMaterialImage(requestPhoto(), node: node, resource: "old", removed: []))
        XCTAssertEqual(requests, 1)
    }

    @MainActor
    func testUIKitRootAttachmentAndRepeatedDismissal() throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow)
        let root = ViewControllerTracingNode()
        let scroll = PeerInfoScrollNode()
        root.addSubnode(scroll)
        var changes: [Bool] = []
        scroll.materialHierarchyChanged = { changes.append($0) }
        for _ in 0 ..< 2 {
            window.addSubview(root.view)
            XCTAssertTrue(scroll.isInHierarchy)
            root.view.removeFromSuperview()
            XCTAssertFalse(scroll.isInHierarchy)
        }
        XCTAssertEqual(changes, [true, false, true, false])
    }
}
