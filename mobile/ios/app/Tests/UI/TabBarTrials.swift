import XCTest

/// Throwaway: opens an alert in an app with one part less, and writes down if the tab bar goes and comes back.
final class TabBarTrials: XCTestCase {
    private static let bare = "plain+noInset+noStrips+noRed+noBadge+noWrap+noScheme"
    private static let trials = [
        "base", "noInset", "emptyInset", "noInset+inline", "oneButton", "noSheet", "noStrips", "noBadge", "noRed",
        "noScheme", "noField", "noFull", "noWrap", "inPage+noStack", "plain", "plain+noInset", "plainScroll",
        "plainScroll+noInset", bare, "kit", "kit+noStack", "largest",
    ]

    @MainActor func testForward() throws { try run(Self.trials, rounds: 3) }
    @MainActor func testBackward() throws { try run(Self.trials.reversed(), rounds: 3) }
    @MainActor func testShort() throws { try run(["base", "plain+noInset", "kit+noStack"], rounds: 1) }

    @MainActor private func run(_ trials: [String], rounds: Int) throws {
        let phone = try Phone(self)
        try StubServer.tell("outage")
        phone.signInFromStart()
        let folder = URL(filePath: ProcessInfo.processInfo.environment["TEST_UNDECLARED_OUTPUTS_DIR"] ?? "/")
        var results = "round,trial,opened,gone,seconds,back\n"
        for round in 1...rounds {
            for trial in trials {
                let name = "trial-\(trial.replacingOccurrences(of: "+", with: "_"))-\(round)"
                phone.app.terminate()
                try StubServer.tell("outage")
                phone.app.launchArguments =
                    trial == "largest"
                    ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
                phone.app.launchEnvironment = [
                    "TRIAL": trial, "TRIAL_LOG": folder.appending(path: name + ".log").path(percentEncoded: false),
                ]
                phone.app.launch()
                let bar = phone.app.tabBars.firstMatch
                _ = bar.waitForExistence(timeout: 30)
                bar.buttons["Alerts"].firstMatch.tap()
                let open = phone.app.buttons["Open"].firstMatch
                _ = open.waitForExistence(timeout: 30)
                for _ in 0..<8 where !(open.exists && open.isHittable) { phone.swipe(from: 0.7, to: 0.4) }
                if open.exists { open.tap() }
                let opened = phone.app.navigationBars.buttons["Alerts"].waitForExistence(timeout: 20)
                let start = Date.now
                let gone = bar.waitForNonExistence(timeout: 10)
                let seconds = Date.now.timeIntervalSince(start)
                phone.screenshot(name)
                phone.app.navigationBars.buttons.firstMatch.tap()
                let back = bar.waitForExistence(timeout: 10)
                results += "\(round),\(trial),\(opened),\(gone),\(String(format: "%.1f", seconds)),\(back)\n"
                try Data(results.utf8).write(to: folder.appending(path: "results.csv"))
            }
        }
    }
}
