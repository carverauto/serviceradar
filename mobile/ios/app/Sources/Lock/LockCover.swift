import Observation
import ServiceRadarAppModel
import SwiftUI
import UIKit

/// A window over the whole app while it is locked, and while the app switcher may show it. A view would
/// not do: sheets, alerts and the page of a sign-in are over every view.
@MainActor final class LockCover: NSObject {
    private let model: AppModel
    /// The user may be about to see the app switcher, or sees it.
    private var isLeaving = false
    private var cover: UIWindow?
    /// The windows of the app, hidden while it is locked, so that no screen reader finds them.
    private var hidden: [UIWindow] = []

    init(model: AppModel) {
        self.model = model
        super.init()
        for (name, action) in [
            (UIApplication.willResignActiveNotification, #selector(willResignActive)),
            (UIApplication.didEnterBackgroundNotification, #selector(didEnterBackground)),
            (UIApplication.willEnterForegroundNotification, #selector(willEnterForeground)),
            (UIApplication.didBecomeActiveNotification, #selector(didBecomeActive)),
        ] {
            NotificationCenter.default.addObserver(self, selector: action, name: name, object: nil)
        }
        watchLock()
    }

    @objc private func willResignActive() {
        // The system asks its own question before the page of a sign-in, which must stay usable.
        isLeaving = !model.isBrowserOpen
        update()
    }

    @objc private func didEnterBackground() {
        model.leftScreen()
        closeLiveCameras(of: model)
        isLeaving = true
        // The system takes the picture for the app switcher right after this.
        update()
    }

    @objc private func willEnterForeground() {
        model.lock.returned()
        if model.isBrowserOpen { isLeaving = false }
        update()
    }

    @objc private func didBecomeActive() {
        isLeaving = false
        // Does nothing when the app was in the background before.
        model.lock.returned()
        update()
        model.lock.shown()
    }

    /// Follows the lock without a view, because those of a hidden window may stand still.
    private func watchLock() {
        withObservationTracking {
            _ = model.lock.isLocked
        } onChange: {
            Task { @MainActor in
                self.update()
                self.watchLock()
            }
        }
    }

    private func update() {
        let isLocked = model.lock.isLocked
        if isLocked || (isLeaving && model.lock.delay != nil) { show() } else { remove() }
        if isLocked { hideApp() } else { showApp() }
    }

    private func show() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        // While the app was in the background, the system may have replaced the scene.
        if let cover, !scenes.contains(where: { $0 === cover.windowScene }) { remove() }
        guard cover == nil, let scene = scenes.first else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: LockView(lock: model.lock))
        window.isHidden = false
        cover = window
    }

    private func remove() {
        cover?.isHidden = true
        cover = nil
    }

    private func hideApp() {
        guard let cover, let scene = cover.windowScene else { return }
        let visible = scene.windows.filter { $0 !== cover && $0.windowLevel == .normal && !$0.isHidden }
        guard !visible.isEmpty else { return }
        hidden = hidden.filter { $0.windowScene === scene } + visible
        cover.makeKey()
        for window in visible {
            // The keyboard is in a window of the system.
            window.endEditing(true)
            window.isHidden = true
        }
    }

    private func showApp() {
        for window in hidden { window.isHidden = false }
        hidden.first?.makeKey()
        hidden = []
    }
}
