import UIKit
import AsyncDisplayKit
import XCTest
@testable import Display

/// The hostless steering tests count endEditing calls. Only the application
/// host can tell us whether UIKit actually moved the responder and keyboard.
private final class EditingScreen: ViewController, InteractivePopKeyboardOwner {
    let field = UITextView(frame: CGRect(x: 12, y: 120, width: 220, height: 44))
    private(set) var suspensions = 0

    init() {
        super.init(navigationBarPresentationData: nil)
    }

    required init(coder: NSCoder) {
        fatalError("Unused in the test host")
    }

    override func loadDisplayNode() {
        super.loadDisplayNode()
        self.displayNode.view.addSubview(self.field)
    }

    func suspendInteractivePopInputFocus() {
        self.suspensions += 1
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIView.performWithoutAnimation {
            self.view.endEditing(true)
        }
    }
}

private struct MenuKeyboardHost: StatusBarHost {
    let keyboardWindow: UIWindow?
    let keyboardView: UIView?
    let statusBarFrame = CGRect.zero
    let isApplicationInForeground = true
}

final class KeyboardNavigationTests: XCTestCase {
    @MainActor
    func test_messageMenuUsesVisibleKeyboardWindowAndReturnsToChat() throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive }))
        let window = try XCTUnwrap(scene.keyWindow)
        let host = try XCTUnwrap(window.rootViewController?.view)
        let size = window.screen.bounds.size
        let bar = NavigationBarTheme(overallDarkAppearance: false, buttonColor: .blue, disabledButtonColor: .gray, primaryTextColor: .black, badgeBackgroundColor: .red, badgeTextColor: .white, accentButtonColor: .blue, accentDisabledButtonColor: .gray, accentForegroundColor: .white)
        let theme = NavigationControllerTheme(statusBar: .black, navigationBar: bar, emptyAreaColor: .white, separatorColor: .gray, opaqueBackgroundColor: .white)
        let navigation = NavigationController(mode: .single, theme: theme)
        navigation.view.frame = host.bounds
        host.addSubview(navigation.view)
        let chat = EditingScreen()
        chat.field.text = "draft"
        navigation.setViewControllers([chat], animated: false)
        let keyboard = UIWindow(windowScene: scene)
        keyboard.frame = window.frame
        keyboard.rootViewController = UIViewController()
        let keys = UIView(frame: CGRect(x: 0, y: size.height - 310, width: size.width, height: 310))
        keyboard.addSubview(keys)
        keyboard.isHidden = false
        defer {
            keyboard.isHidden = true
            navigation.view.removeFromSuperview()
        }
        var layout = ContainerViewLayout(
            size: size, metrics: LayoutMetrics(widthClass: .compact, heightClass: .regular, orientation: nil),
            deviceMetrics: .iPhone13, intrinsicInsets: .zero, safeInsets: host.safeAreaInsets, reservedCorners: .none,
            division: nil, additionalInsets: .zero, statusBarHeight: nil, inputHeight: 310,
            inputHeightIsInteractivellyChanging: false, inVoiceOver: false, presentedInFormSheet: false
        )
        navigation.statusBarHost = MenuKeyboardHost(keyboardWindow: keyboard, keyboardView: keys)
        navigation.containerLayoutUpdated(layout, transition: .immediate)
        let menu = ViewController(navigationBarPresentationData: nil)
        navigation.presentOverlay(controller: menu, inGlobal: true)
        XCTAssertTrue(menu.view.window === keyboard)
        let actionPoint = CGPoint(x: size.width / 2, y: size.height - 120)
        let target = try XCTUnwrap(keyboard.hitTest(actionPoint, with: nil))
        XCTAssertTrue(target.isDescendant(of: menu.view))
        XCTAssertFalse(navigation.needsKeyboardDismissalForGlobalOverlay)
        XCTAssertTrue(window.isKeyWindow)

        keys.isHidden = true
        navigation.containerLayoutUpdated(layout, transition: .immediate)
        XCTAssertTrue(menu.view.window === window)
        XCTAssertTrue(navigation.needsKeyboardDismissalForGlobalOverlay)
        keys.isHidden = false
        navigation.containerLayoutUpdated(layout, transition: .immediate)
        XCTAssertTrue(menu.view.window === keyboard)

        navigation.statusBarHost = nil
        layout.size.width *= 0.75
        navigation.containerLayoutUpdated(layout, transition: .immediate)
        XCTAssertFalse(navigation.needsKeyboardDismissalForGlobalOverlay)
        XCTAssertEqual(menu.view.bounds.height, size.height - 310)
        layout.size = size
        layout.inputHeight = nil
        navigation.containerLayoutUpdated(layout, transition: .immediate)
        XCTAssertFalse(navigation.needsKeyboardDismissalForGlobalOverlay)
        XCTAssertTrue(menu.view.window === window)
        XCTAssertEqual(menu.view.bounds.height, size.height)
        menu.dismiss(animated: false)
        XCTAssertNil(menu.view.window)
        XCTAssertTrue(navigation.topViewController === chat)
        XCTAssertTrue(chat.field.window === window)
        XCTAssertEqual(chat.field.text, "draft")
    }

    @MainActor
    func test_chatSwipeReleasesRealResponderAndReopenedChatsCanType() throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow)
        let host = try XCTUnwrap(window.rootViewController?.view)
        let size = host.bounds.size
        let layout = ContainerViewLayout(
            size: size, metrics: LayoutMetrics(widthClass: .compact, heightClass: .regular, orientation: nil),
            deviceMetrics: .iPhone13, intrinsicInsets: .zero, safeInsets: host.safeAreaInsets, reservedCorners: .none,
            division: nil, additionalInsets: .zero, statusBarHeight: nil, inputHeight: nil,
            inputHeightIsInteractivellyChanging: false, inVoiceOver: false, presentedInFormSheet: false
        )
        let list = ViewController(navigationBarPresentationData: nil)
        let first = EditingScreen()
        let second = EditingScreen()
        let container = NavigationContainer(isFlat: false, controllerRemoved: { _ in })
        container.frame = host.bounds
        host.addSubview(container.view)
        defer {
            container.view.endEditing(true)
            container.view.removeFromSuperview()
        }
        container.canHaveKeyboardFocus = true
        container.controllerRemoved = { [weak container] _ in
            container?.update(layout: layout, canBeClosed: false, controllers: [list], transition: .immediate)
        }

        func settle(_ screen: ViewController) {
            let deadline = Date(timeIntervalSinceNow: 5.0)
            while container.transitionCoordinatorForTesting != nil && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            XCTAssertNil(container.transitionCoordinatorForTesting)
            XCTAssertTrue(container.topControllerForTesting === screen)
            XCTAssertEqual(container.subnodes?.count, 1)
            XCTAssertTrue(container.subnodes?.first === screen.displayNode)
        }

        let guide = host.keyboardLayoutGuide
        for (index, screen) in [first, first, second].enumerated() {
            container.update(layout: layout, canBeClosed: false, controllers: [list, screen], transition: .immediate)
            let field = screen.field
            XCTAssertTrue(field.window === window)
            func openKeyboard() {
                let shown = self.expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil) { note in
                    let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                    return (frame?.height ?? 0) > 100
                }
                XCTAssertTrue(field.becomeFirstResponder())
                self.wait(for: [shown], timeout: 5.0)
                XCTAssertGreaterThan(guide.layoutFrame.height, 100)
            }
            openKeyboard()
            field.insertText(index == 0 ? "a" : "b")
            XCTAssertEqual(field.text, ["a", "ab", "b"][index])
            if index == 0 {
                let dismissed = self.expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
                container.interactivePopBegan(translation: 0, velocity: 250)
                XCTAssertFalse(field.isFirstResponder)
                XCTAssertEqual(screen.suspensions, 1)
                container.interactivePopChanged(translation: size.width * 0.3, velocity: 250)
                container.interactivePopEnded(translation: size.width * 0.3, velocity: 0, isCancelled: true)
                settle(screen)
                self.wait(for: [dismissed], timeout: 5.0)
                XCTAssertFalse(field.isFirstResponder)
                XCTAssertLessThan(guide.layoutFrame.height, 100)
                XCTAssertEqual(field.text, "a")
                openKeyboard()
                field.insertText("!")
                XCTAssertEqual(field.text, "a!")
                field.deleteBackward()
            }
            let hidden = self.expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
            container.interactivePopBegan(translation: 0, velocity: 300)
            XCTAssertFalse(field.isFirstResponder)
            XCTAssertEqual(screen.suspensions, [2, 3, 1][index])
            container.interactivePopChanged(translation: size.width * 0.8, velocity: 1500)
            container.interactivePopEnded(translation: size.width * 0.85, velocity: 1500, isCancelled: false)
            XCTAssertFalse(field.isFirstResponder)
            XCTAssertTrue(field.window === window)
            settle(list)
            XCTAssertNil(field.window)
            self.wait(for: [hidden], timeout: 5.0)
            XCTAssertLessThan(guide.layoutFrame.height, 100)
        }
    }
}
