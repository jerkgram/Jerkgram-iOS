import UIKit
import Display

/// A settings screen with its own node hierarchy borrows the originating
/// page's background only while visible. Keep the unprojected feed so a
/// style change never reuses a translucent or obsolete account theme.
public final class JerkgramSettingsNodeSurface: JerkgramSettingsSurface {
    public var preparesInitialSettingsTheme = false
    private let container: () -> UIView?
    private let updateContent: () -> Void
    private var background: UIView?
    private var themeUpdated: (() -> Void)?
    private var prepare: (() -> Void)?
    private var teardown: (() -> Void)?

    public init(container: @escaping () -> UIView?, updateContent: @escaping () -> Void) {
        self.container = container
        self.updateContent = updateContent
    }

    public func prepareSettingsBackground(_ prepare: @escaping () -> Void, teardown: @escaping () -> Void) {
        guard self.prepare == nil else { return }
        self.prepare = prepare
        self.teardown = teardown
    }

    /// Only the exceptions picker requests a projection before its node
    /// exists. The material still has to supply a real view synchronously.
    public func willLoadNode() {
        if self.preparesInitialSettingsTheme { self.prepare?() }
    }

    public func didLoadNode() {
        guard let view = self.background else { return }
        guard let container = self.container() else {
            self.setListBackground(nil, themeUpdated: nil)
            return
        }
        self.install(view, in: container)
    }

    private func install(_ view: UIView, in container: UIView) {
        view.isUserInteractionEnabled = false
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.insertSubview(view, at: 0)
    }

    public func willAppear() { self.prepare?() }
    public func didDisappear() { self.teardown?() }

    public func setListBackground(_ view: UIView?, themeUpdated: (() -> Void)?) {
        guard self.background !== view else { return }
        let wasMounted = self.background != nil
        self.background?.removeFromSuperview()
        self.background = nil
        self.themeUpdated = nil
        if let view {
            let container = self.container()
            if let container { self.install(view, in: container) }
            if container != nil || self.preparesInitialSettingsTheme {
                self.background = view
                self.themeUpdated = themeUpdated
            }
        }
        if self.background == nil { self.projection = nil }
        if wasMounted != (self.background != nil) { self.updateContent() }
    }

    public func themeChanged() { self.themeUpdated?() }

    private var original: PresentationData?
    private var projection: (source: PresentationTheme, value: PresentationTheme)?

    /// Component screens already have a resolved theme. Do not fetch a second
    /// presentation feed or rebuild PresentationData on every layout.
    public func mountedTheme(for source: PresentationTheme) -> PresentationTheme? {
        if let projection = self.projection, projection.source !== source { self.themeChanged() }
        return self.project(source)
    }

    private func project(_ source: PresentationTheme) -> PresentationTheme? {
        guard self.background != nil else { return nil }
        if let projection = self.projection, projection.source === source {
            return projection.value
        }
        let theme = source.jerkgramSettingsSurfaceTheme()
        self.projection = (source, theme)
        return theme
    }

    public func received(_ data: PresentationData) -> PresentationData {
        if let original = self.original, original.theme !== data.theme { self.themeChanged() }
        return self.updated(data)
    }

    /// For screens that keep the projected value in their existing property.
    public func reproject(_ current: PresentationData) -> PresentationData {
        return self.updated(self.original ?? current)
    }

    public func updated(_ data: PresentationData) -> PresentationData {
        guard let theme = self.project(data.theme) else {
            self.original = nil
            return data
        }
        self.original = data
        return data.withUpdated(theme: theme)
    }
}
