import XCTest

/// The simulator, used the way a person does: by what is on the screen.
@MainActor final class Phone {
    enum Look: String {
        case light
        case dark
        case largestText = "largest-text"
    }

    let app = XCUIApplication()
    let look: Look
    /// The simulators of GitHub can be very slow.
    private static let patience: TimeInterval = 60

    /// Starts the app without any installation, and the server without any session.
    init(_ test: XCTestCase, _ look: Look = .light) throws {
        self.look = look
        test.continueAfterFailure = false
        try StubServer.reset()
        if look == .largestText {
            app.launchArguments = [
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            ]
        }
        let name = test.name.filter { $0.isLetter || $0.isNumber }
        test.addTeardownBlock { [self, unowned test] in
            MainActor.assumeIsolated {
                // While the test runs, it has not succeeded either.
                guard let run = test.testRun, run.totalFailureCount > 0 else { return }
                let failure = Self.failure(of: name)
                screenshot(failure)
                // With the time, to find the moment in the logs.
                save(Data("\(Date.now.formatted(.iso8601))\n\(app.debugDescription)".utf8), as: failure + ".txt")
            }
        }
        app.launch()
        leaveInstallations()
    }

    /// The sessions of the test before are over, so the app shows the sign-in of an installation or
    /// has none.
    private func leaveInstallations() {
        let connect = app.buttons["Connect"]
        let installations = app.buttons["Installations"]
        // While the app connects, a tap can meet the change to the sign-in and be lost.
        let isSettled = { [self] in
            connect.exists || installations.exists && !labelled("Connecting to ").exists
        }
        waitUntil("the app shows a first screen") { isLocked || isSettled() }
        // A test that failed can leave the lock on.
        let wasLocked = isLocked
        if wasLocked {
            unlock()
            waitUntil("the app shows a first screen behind the lock", isSettled)
        }
        guard installations.exists else { return }
        installations.tap()
        if wasLocked { chooseLock("Off") }
        let row = savedInstallation("[^ ,]+:8443")
        see(row)
        while row.exists { removeInstallation(String(row.label.prefix { $0 != "," })) }
        see(connect)
    }

    // MARK: Steps that many tests share

    func connect(to address: String) {
        let field = app.textFields["Address of your installation"]
        write(address, in: field)
        // The largest text leaves no room for the button above the keyboard.
        if look == .largestText { field.typeText("\n") } else { tap("Connect") }
    }

    /// Goes through the browser. `inBrowser` runs while its page is open.
    func signIn(inBrowser: () -> Void = {}) {
        tap("Sign in")
        let question = see(XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Continue"])
        // A simulator that stood still for a while can lose the tap.
        for _ in 0..<3 where question.exists {
            question.tap()
            _ = question.waitForNonExistence(timeout: Self.patience / 4)
        }
        let page = see(app.webViews.links["Allow"])
        inBrowser()
        page.tap()
    }

    func signInFromStart() {
        connect(to: StubServer.address)
        signIn()
        seeHome()
    }

    /// No other screen has the account.
    func seeHome() { see(app.buttons["Account"]) }

    /// The dashboard that the user chose on the server.
    func openHomeDashboard() {
        openTab("Explore")
        scroll(to: element("SITE01 overview, Your home dashboard")).tap()
        see(app.navigationBars["SITE01 overview"])
    }

    /// All folders and dashboards. Also right after a step back to them.
    func openCatalog() {
        guard !app.navigationBars["Dashboards"].exists else { return }
        openTab("Explore")
        scroll(to: app.buttons["All dashboards"]).tap()
        see(app.navigationBars["Dashboards"])
    }

    func openTab(_ name: String) {
        // On an iPad the tabs are not in a tab bar.
        let bar = app.tabBars.firstMatch
        see((bar.exists ? bar.buttons[name] : app.buttons[name]).firstMatch).tap()
    }

    func openAccountMenu(_ item: String) {
        openTab("Home")
        tap("Account")
        tap(item)
    }

    /// From the page that the tab Explore starts with. Also right after a step back to it.
    func openFromExplore(_ entry: String) {
        see(app.navigationBars["Explore"])
        // Not the tab with the same name.
        scroll(to: app.collectionViews.buttons[entry].firstMatch).tap()
    }

    /// From the list of alerts to the question about an alert of a host that does not answer.
    func askToResolveWhileOffline() {
        scroll(to: saying("Disk is almost full on host22.example.com")).tap()
        // From now on the page knows the device.
        see(labelled("Switch 22, Switch, "))
        scroll(to: app.buttons["More"]).tap()
        tap("Resolve")
        see(text: "Resolve while Switch 22 is offline?")
    }

    /// Answers the question with this button. The screen below can have one with the same name.
    func answer(_ button: String) {
        see(app.alerts.buttons[button]).tap()
        waitUntil("the question is closed") { !app.alerts.firstMatch.exists }
    }

    /// A row of the list: the name, and what the app says about it. The page below has the name in its header.
    private func savedInstallation(_ pattern: String) -> XCUIElement {
        app.collectionViews.buttons
            .matching(NSPredicate(format: "label MATCHES %@", pattern + "(, .+)?")).firstMatch
    }

    /// In the list of installations.
    func removeInstallation(_ name: String) {
        let row = savedInstallation(NSRegularExpression.escapedPattern(for: name))
        see(row).swipeLeft()
        tap("Remove")
        // The question has a button with the same name.
        see(text: "Remove this installation?")
        app.buttons.matching(identifier: "Remove").allElementsBoundByIndex.last(where: \.isHittable)?.tap()
        waitUntil("\(name) is gone") { !row.exists }
    }

    func goBack() { see(app.navigationBars.buttons.firstMatch).tap() }

    /// On a tablet an alert stands beside the list, and there is no way back.
    func backToList() { if !isTablet { goBack() } }

    func leaveApp() {
        // A simulator that is slow can lose the button.
        for _ in 0..<3 where app.state == .runningForeground {
            XCUIDevice.shared.press(.home)
            _ = app.wait(for: .runningBackground, timeout: Self.patience / 4)
        }
        waitUntil("the app has left the screen") { app.state != .runningForeground }
    }

    // MARK: Looking and touching

    @discardableResult
    func see(_ element: XCUIElement) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: Self.patience), "not on the screen: \(element)")
        return element
    }

    @discardableResult
    func see(text: String) -> XCUIElement { see(element(text)) }

    /// A text, or a row that starts with it: a screen reader gets the texts of a row as one.
    func element(_ text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", text, text + ", ")).firstMatch
    }

    @discardableResult
    func see(textWith part: String) -> XCUIElement {
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch)
    }

    /// The page of the stub server that says this. Safari starts slowly the first time.
    func seeInBrowser(_ text: String) {
        let browser = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(browser.wait(for: .runningForeground, timeout: Self.patience), "the browser is not open")
        see(browser.staticTexts[text])
    }

    func tap(_ button: String) { see(app.buttons[button].firstMatch).tap() }

    /// Replaces what the field holds.
    func write(_ text: String, in field: XCUIElement) {
        // After its last line, where the text starts to be deleted.
        see(field).coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.95)).tap()
        let old = field.value as? String ?? ""
        let count = old == field.placeholderValue ? 0 : old.count
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count) + text)
    }

    /// Replaces the query in the editor.
    func writeQuery(_ text: String) {
        let editor = app.textViews["Query"]
        write(text, in: editor)
        waitUntil("the editor has only the query \(text)") { editor.value as? String == text }
    }

    /// Anything a screen reader says, such as the description of a chart.
    func labelled(_ start: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch
    }

    /// Anything that says this somewhere, such as a row that begins with its severity.
    func saying(_ part: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    /// The field at the top of a list, whatever the system calls its kind.
    var searchField: XCUIElement {
        let kinds: [XCUIElement.ElementType] = [.searchField, .textField]
        return app.descendants(matching: .any)
            .matching(NSPredicate(format: "elementType IN %@", kinds.map(\.rawValue))).firstMatch
    }

    private var isTablet: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// Where the finger touches a list. On a tablet that is at the left, beside what is open.
    private var listX: CGFloat { isTablet ? 0.25 : 0.5 }

    /// Moves down until the element is on the screen.
    @discardableResult
    func scroll(to element: XCUIElement, inList: Bool = false) -> XCUIElement {
        for _ in 0..<40 {
            if element.exists, element.isHittable, !isBelowBar(element) { return element }
            swipe(from: 0.7, to: 0.4, x: inList ? listX : 0.5)
        }
        XCTFail("not found by scrolling: \(element)")
        return element
    }

    /// It scrolls away with the list, at the top of which it is.
    func scrollToSearchField() -> XCUIElement {
        for _ in 0..<40 where !(searchField.exists && searchField.isHittable) { swipe(from: 0.3, to: 0.7) }
        return searchField
    }

    /// The red bar and the answers on the page of a device lie over what scrolls. A tap in the middle of something
    /// below them would be for their alert, but `isHittable` is true for it.
    private func isBelowBar(_ element: XCUIElement) -> Bool {
        [app.buttons["Red bar"], app.otherElements["Answers"]].contains { bar in
            guard bar.exists else { return false }
            let (frame, bars) = (element.frame, bar.frame)
            return frame.midY > bars.minY - 8 && frame.maxX > bars.minX && frame.minX < bars.maxX
        }
    }

    /// Without the speed at the end that would carry the list on.
    func swipe(from start: CGFloat, to end: CGFloat, x: CGFloat = 0.5) {
        let window = app.windows.firstMatch
        let finger = window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: start))
        finger.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: end)),
            withVelocity: .default, thenHoldForDuration: 0.2)
    }

    /// Pulls the page down, which asks the server again, until the element is there.
    func pull(until element: XCUIElement) {
        waitUntil("\(element) after a refresh") {
            if element.exists { return true }
            swipe(from: 0.45, to: 0.85, x: listX)
            return element.waitForExistence(timeout: 3)
        }
    }

    func waitUntil(_ what: String, _ isTrue: () -> Bool) {
        let end = Date.now + Self.patience
        while !isTrue() {
            if Date.now > end { return XCTFail("not in time: \(what)") }
            RunLoop.current.run(until: .now + 0.2)
        }
    }

    /// The page of a device that is online, with all of its parts. One that arrives later can be above the screen when
    /// a test looks for it.
    func seeWholeDevice() {
        see(labelled("Online for "))
        seeNoLonger(element("Loading"))
    }

    func seeNoLonger(_ element: XCUIElement) { waitUntil("\(element) is gone") { !element.exists } }

    /// Waits until the stub server has got such a request. The first `count` ones do not matter.
    func waitForRequest(_ what: String, after count: Int = 0, _ isRight: (StubServer.Request) -> Bool) {
        waitUntil("the request for \(what)") {
            ((try? StubServer.requests()) ?? []).dropFirst(count).contains(where: isRight)
        }
    }

    // MARK: Pictures

    /// Of the whole screen on average. The start screen is green in both.
    var isDark: Bool {
        let context = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let context, let image = XCUIScreen.main.screenshot().image.cgImage else { return false }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let red = context.data?.load(as: UInt8.self) else { return false }
        return red < 128
    }

    /// Saves what is on the screen. The names are the same on Android.
    func screenshot(_ name: String) {
        save(XCUIScreen.main.screenshot().pngRepresentation, as: "\(look.rawValue)-\(name).png")
    }

    /// A simulator writes to the disk of the Mac.
    private static var outputs: URL? {
        ProcessInfo.processInfo.environment["TEST_UNDECLARED_OUTPUTS_DIR"].map { URL(filePath: $0) }
    }

    /// A test that failed runs again, and a second failure must not replace what the first one left.
    private static func failure(of test: String) -> String {
        var attempt = 1
        while let file = outputs?.appending(path: "failed-\(test)-\(attempt).txt"),
            FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        { attempt += 1 }
        return "failed-\(test)-\(attempt)"
    }

    private func save(_ content: Data, as name: String) {
        guard let outputs = Self.outputs else { return XCTFail("run this with Bazel") }
        do {
            try content.write(to: outputs.appending(path: name))
        } catch {
            XCTFail("\(name) was not saved: \(error)")
        }
    }
}
