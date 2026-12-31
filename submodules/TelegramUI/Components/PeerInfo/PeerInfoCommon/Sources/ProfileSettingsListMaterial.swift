import UIKit
import AccountContext
import TelegramCore
import Display
import SwiftSignalKit

/// The settings root already receives avatar and gallery events while a
/// child covers it. Forward only invalidations to visible descendants.
/// No images, account data or controllers are held here.
public final class ProfileSettingsImageSource {
    private let observers = Bag<() -> Void>()
    // Only mounted materials retain the request during an interactive transition.
    weak var compactPhoto: ProfileCompactPhoto?

    public init() {}

    public var isObserved: Bool { !self.observers.isEmpty }

    func observe(_ update: @escaping () -> Void) -> Disposable {
        let index = self.observers.add(update)
        return ActionDisposable { [weak self] in
            self?.observers.remove(index)
        }
    }

    public func changed() {
        for update in self.observers.copyItems() {
            update()
        }
    }

    deinit {
        // A detached source must not leave the last account's image mounted.
        self.changed()
    }
}

extension ProfilePrimaryMaterial {
    /// Use the originating settings page's already loaded source. Never retain
    /// that page or start a second avatar request for a child controller.
    public static func attachSettingsBackground(to list: JerkgramSettingsSurface, context: AccountContext, images: ProfileSettingsImageSource?, sourcePeerId: EnginePeer.Id? = nil, update: @escaping (ProfilePrimaryMaterial, UIView) -> Void) {
        var visible: ProfilePrimaryMaterial?
        list.prepareSettingsBackground({ [weak list, weak images] in
            guard let list else { return }
            if let visible {
                // A cancelled interactive pop can report appearance again.
                visible.refreshIfNeeded()
                return
            }
            var host: UIView?
            let material = ProfilePrimaryMaterial(context: context, settings: true, settingsChild: true, settingsImages: images, sourcePeerId: sourcePeerId) { material in
                let view = host ?? UIView()
                host = view
                update(material, view)
            }
            visible = material
            let synchronize: () -> Void = { [weak list, weak material] in
                if let material, material.isMounted, let host {
                    list?.setListBackground(host, themeUpdated: { [weak material] in
                        material?.refreshIfNeeded()
                    })
                } else {
                    list?.setListBackground(nil, themeUpdated: nil)
                    host = nil
                }
            }
            material.onMountedChanged = synchronize
            if material.isMounted { synchronize() }
        }, teardown: { [weak list] in
            visible?.onMountedChanged = nil
            visible = nil
            list?.setListBackground(nil, themeUpdated: nil)
        })
    }
}
