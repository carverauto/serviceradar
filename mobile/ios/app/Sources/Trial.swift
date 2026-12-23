import SwiftUI
import UIKit

/// Throwaway: takes parts of the app away, as the test says.
enum Trial {
    static let flags: Set<String> = Set(
        (ProcessInfo.processInfo.environment["TRIAL"] ?? "").split(separator: "+").map(String.init))
    static func on(_ flag: String) -> Bool { flags.contains(flag) }

    @MainActor private static var file: FileHandle?
    private static let start = Date()

    @MainActor static func log(_ line: String) {
        if file == nil, let path = ProcessInfo.processInfo.environment["TRIAL_LOG"] {
            FileManager.default.createFile(atPath: path, contents: nil)
            file = FileHandle(forWritingAtPath: path)
        }
        let time = String(format: "%8.3f ", Date().timeIntervalSince(start))
        try? file?.write(contentsOf: Data((time + line + "\n").utf8))
    }
}

extension View {
    @ViewBuilder func unless(_ flag: String, @ViewBuilder _ change: (Self) -> some View) -> some View {
        if Trial.on(flag) { self } else { change(self) }
    }

    @ViewBuilder func only(_ flag: String, @ViewBuilder _ change: (Self) -> some View) -> some View {
        if Trial.on(flag) { change(self) } else { self }
    }
}

/// Writes down what UIKit says about the tab bar, each time that it changes.
@MainActor final class TrialWatch: NSObject {
    static let shared = TrialWatch()
    private var link: CADisplayLink?
    private var last = ""

    func begin() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(look))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func look() {
        let roots = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).compactMap(\.rootViewController)
        guard let tabs = roots.lazy.compactMap({ Self.tabs(in: $0) }).first else { return }
        let bar = tabs.tabBar
        let stack = tabs.selectedViewController.flatMap { Self.stack(in: $0) }
        let top = stack?.topViewController
        let inset = Int(top?.view.safeAreaInsets.bottom ?? -1)
        let line = [
            "tabBarHidden=\(tabs.isTabBarHidden) bar.isHidden=\(bar.isHidden) alpha=\(bar.alpha)",
            "y=\(Int(bar.frame.minY)) tab=\(tabs.selectedIndex) depth=\(stack?.viewControllers.count ?? -1)",
            "moving=\(stack?.transitionCoordinator != nil) inset=\(inset)",
            "pushHides=\(top?.hidesBottomBarWhenPushed ?? false)",
        ].joined(separator: " ")
        if line != last { Trial.log(line) }
        last = line
    }

    static func tabs(in root: UIViewController) -> UITabBarController? {
        if let tabs = root as? UITabBarController { return tabs }
        return root.children.lazy.compactMap { tabs(in: $0) }.first
    }

    private static func stack(in root: UIViewController) -> UINavigationController? {
        if let stack = root as? UINavigationController { return stack }
        return root.children.lazy.compactMap { self.stack(in: $0) }.first
    }
}

/// Hides the tab bar with UIKit.
struct TrialHider: UIViewControllerRepresentable {
    let isHidden: Bool

    final class Controller: UIViewController {
        var wants = false
        func apply() {
            guard let tabs = tabBarController else { return Trial.log("kit: no tab bar controller") }
            Trial.log("kit: wants \(wants), is \(tabs.isTabBarHidden)")
            if tabs.isTabBarHidden != wants { tabs.setTabBarHidden(wants, animated: true) }
        }
    }

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        guard controller.wants != isHidden else { return }
        controller.wants = isHidden
        controller.apply()
    }
}
