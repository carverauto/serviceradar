import SwiftUI
import UIKit

extension View {
    /// For the whole stack of a tab: hides the tab bar while the tab is open.
    @ViewBuilder func hidesTabBar(_ isHidden: Bool) -> some View {
        if #available(iOS 27, *) {
            toolbar(isHidden ? .hidden : .automatic, for: .tabBar)
        } else if #available(iOS 26, *) {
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

        /// The bar is the same for all tabs, and each one has its own wish.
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
