import XCTest

/// Throwaway: opens an alert in an app with one part changed, and writes down if the tab bar goes and comes back.
/// What stands before the colon is the way to the page.
final class TabBarTrials: XCTestCase {
    private static let causes = [
        "alerts:base", "alerts:rootInline", "alerts:rootLarge", "alerts:rootAutomatic", "alerts:noMode",
        "alerts:covered", "alerts:pageLarge", "alerts:noRemoving", "alerts:noTop", "alerts:noAppearance",
        "alerts:visible", "home:base", "row:base", "camera:noStack",
    ]
    private static let fixes = [
        "alerts:base", "alerts:fix+noStack", "redbar:base", "redbar:fix+noStack", "home:fix+noStack",
        "row:fix+noStack", "camera:base", "camera:fix+noStack", "alerts:rootInline", "alerts:covered",
    ]

    @MainActor func testCauses() throws { try run(Self.causes, rounds: 3) }
    @MainActor func testFixes() throws { try run(Self.fixes, rounds: 4) }
    @MainActor func testShort() throws { try run(Self.fixes + ["home:base", "row:base"], rounds: 1) }

    @MainActor private func run(_ trials: [String], rounds: Int) throws {
        let phone = try Phone(self)
        try StubServer.tell("outage")
        phone.signInFromStart()
        let folder = URL(filePath: ProcessInfo.processInfo.environment["TEST_UNDECLARED_OUTPUTS_DIR"] ?? "/")
        var results = "round,trial,opened,gone,seconds,back\n"
        for round in 1...rounds {
            for trial in trials {
                let parts = trial.split(separator: ":").map(String.init)
                let name = "trial-\(parts[0])-\(parts[1].replacingOccurrences(of: "+", with: "_"))-\(round)"
                phone.app.terminate()
                try StubServer.tell(parts[0] == "camera" ? "one_site" : "outage")
                phone.app.launchEnvironment = [
                    "TRIAL": parts[1],
                    "TRIAL_LOG": folder.appending(path: name + ".log").path(percentEncoded: false),
                ]
                phone.app.launch()
                let bar = phone.app.tabBars.firstMatch
                _ = bar.waitForExistence(timeout: 30)
                open(phone, parts[0])
                let start = Date.now
                let gone = bar.waitForNonExistence(timeout: 10)
                let seconds = Date.now.timeIntervalSince(start)
                let opened = !phone.app.buttons["Search"].exists && !phone.app.buttons["Account"].exists
                phone.screenshot(name)
                if parts[0] == "camera" { XCUIDevice.shared.orientation = .portrait } else { goBack(phone) }
                let back = bar.waitForExistence(timeout: 10)
                if parts[0] == "redbar" { phone.screenshot(name + "-back") }
                results += "\(round),\(trial),\(opened),\(gone),\(String(format: "%.1f", seconds)),\(back)\n"
                try Data(results.utf8).write(to: folder.appending(path: "results.csv"))
            }
        }
    }

    @MainActor private func goBack(_ phone: Phone) { phone.app.navigationBars.buttons.firstMatch.tap() }

    @MainActor private func open(_ phone: Phone, _ way: String) {
        let app = phone.app
        let tabs = app.tabBars.firstMatch.buttons
        let target: XCUIElement
        switch way {
        case "home": target = app.buttons["Open"].firstMatch
        case "row":
            tabs["Alerts"].tap()
            target = phone.labelled("Warning, wan-2 at Oslo is at 91%")
        case "redbar":
            tabs["Alerts"].tap()
            _ = app.buttons["Open"].firstMatch.waitForExistence(timeout: 30)
            app.buttons["Open"].firstMatch.tap()
            _ = app.staticTexts["History of this alert"].firstMatch.waitForExistence(timeout: 20)
            goBack(phone)
            _ = app.buttons["Open"].firstMatch.waitForExistence(timeout: 20)
            tabs["Explore"].tap()
            target = app.buttons["Red bar"].firstMatch
        case "camera":
            tabs["Cameras"].tap()
            target = phone.element("SITE01 entrance")
        default:
            tabs["Alerts"].tap()
            target = app.buttons["Open"].firstMatch
        }
        _ = target.waitForExistence(timeout: 30)
        if target.exists { target.tap() }
        if way == "camera" {
            _ = app.buttons["Recordings"].waitForExistence(timeout: 20)
            XCUIDevice.shared.orientation = .landscapeLeft
        } else {
            _ = app.staticTexts["History of this alert"].firstMatch.waitForExistence(timeout: 20)
        }
    }
}
