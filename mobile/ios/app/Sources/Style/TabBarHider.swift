import SwiftUI
import UIKit

extension View {
    /// Goes around the stack of a tab, and counts while that tab is open. No page inside may set the visibility of the
    /// tab bar itself, because the stack would win.
    @ViewBuilder func hidesTabBar(_ isHidden: Bool) -> some View {
        if #available(iOS 27, *) {
            toolbar(isHidden ? .hidden : .automatic, for: .tabBar)
        } else if #available(iOS 26, *) {
            // With `toolbar`, iOS 26.5 hides the bar only in the first tab. In the others it stays, and SwiftUI also
            // keeps UIKit from hiding it, so nothing here may use both.
            background { TabBarHider(isHidden: isHidden).accessibilityHidden(true) }
        } else {
            toolbar(isHidden ? .hidden : .automatic, for: .tabBar)
        }
    }
}

private struct TabBarHider: UIViewControllerRepresentable {
    let isHidden: Bool

    final class Controller: UIViewController {
        var isHidden = false {
            didSet { if isHidden != oldValue { apply() } }
        }

        /// All tabs share the bar, so the tab that opens sets it anew.
        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            apply()
        }

        private func apply() {
            guard viewIfLoaded?.window != nil, let tabs = tabBarController, tabs.isTabBarHidden != isHidden else {
                return
            }
            tabs.setTabBarHidden(isHidden, animated: true)
        }
    }

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) { controller.isHidden = isHidden }
}
