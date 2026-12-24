import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore
import Testing

/// How the user gets to devices, observability data and alerts, and what the screens ask for.
@MainActor @Suite struct ExploreScreensTests {
    private let device = AppFixture()
    private let host = "host01.example.com"
    private var server: FakeExplore { device.network.explore }
    private var context: RowContext {
        RowContext(formats: Formats(timeZone: .gmt, locale: Locale(identifier: "en_US")), now: device.clock.now)
    }

    private func signIn() async throws -> Screens {
        try await device.signIn(to: host)
        return try #require(device.app.screens)
    }

    private func list(_ screens: Screens, _ list: ExploreList, _ text: String? = nil) throws -> ListScreen {
        screens.openList(list, text: text, in: .observe)
        guard case .list(let screen)? = screens.path(of: .observe).last else { throw CancellationError() }
        return screen
    }

    private func editor(_ screens: Screens, _ text: String) throws -> EditorScreen {
        guard case .editor(let editor)? = screens.path(of: .observe).last else { throw CancellationError() }
        editor.text = text
        return editor
    }

    private func words(_ screens: Screens) -> [String] {
        screens.path(of: .observe).map { screen in
            switch screen {
            case .list(let list): list.text
            case .editor(let editor): "editor \(editor.text)"
            case .result(let result): "result \(result.text)"
            default: "\(screen.feature)"
            }
        }
    }

    @Test func aSearchWaitsUntilTheUserStopsTyping() async throws {
        let list = try list(try await signIn(), .events)
        list.load()
        try await device.wait { server.queries.count == 1 }
        for text in ["l", "lo", "log", "login"] { list.searchText = text }
        // A chip does not wait, and takes along what was typed.
        list.choose("Medium", in: "Severity")
        try await device.wait { server.queries.count == 2 }
        try await Task.sleep(for: .milliseconds(400))
        try await device.letLateAnswersArrive()
        #expect(server.queries.map { $0.contains("\"%login%\"") } == [false, true])
        #expect(list.query?.search == "login" && list.query?.text == list.text)

        // The same filter again changes nothing.
        list.choose("Medium", in: "Severity")
        list.searchText = " login "
        #expect(server.queries.count == 2)
        list.resetFilters()
        try await device.wait { server.queries.count == 3 }
        #expect(list.searchText.isEmpty && list.text == "in:events time:last_24h sort:time:desc")
    }

    /// What the screens do by themselves goes on, such as a search that starts a moment after the last letter.
    @Test func theScreensSendNothingWhileTheAppIsLocked() async throws {
        let screens = try await signIn()
        let logs = try list(screens, .logs)
        screens.openAlert("a-1", title: "Alert a-1", in: .home)
        guard case .alert(let alert)? = screens.path(of: .home).last else { return #expect(Bool(false)) }
        let visible = [Task { await logs.keepFresh() }, Task { await alert.keepFresh() }]
        defer { for work in visible { work.cancel() } }
        try await device.wait { server.queries.count == 2 }
        device.app.lock.change(to: .atOnce)
        try await device.wait { device.app.lock.delay == .atOnce }

        logs.searchText = "login"
        screens.changeAlert("a-2", title: "Alert a-2", .acknowledge)
        screens.openEditor("in:l", in: .observe)
        let editor = try editor(screens, "in:l")
        editor.load()
        device.user.leave(device.app, for: 0)
        let sent = device.network.requestedHosts.count
        device.clock.advance(by: 60)
        try await device.wait("the search starts") { logs.text.contains("login") }
        try await device.letLateAnswersArrive()
        #expect(device.app.lock.isLocked)
        #expect(device.network.requestedHosts.count == sent)
        #expect(server.queries.count == 2 && server.actions.isEmpty && server.catalogRequests == 0)

        device.app.lock.unlock()
        try await device.wait {
            server.queries.contains { $0.contains("login") } && server.queries.count == 4 && server.actions.count == 1
                && editor.suggestions == ["in:logs"]
        }
    }

    @Test func whatCannotBeSearchedForIsNotSent() async throws {
        let list = try list(try await signIn(), .flows)
        list.load()
        try await device.wait { server.queries.count == 1 }
        list.searchText = "host01"
        #expect(list.searchNote == "Enter an IP address or a network such as 192.0.2.0/24.")
        try await Task.sleep(for: .milliseconds(400))
        #expect(server.queries.count == 1)
    }

    @Test func aListStaysFreshWhileItHasOnePage() async throws {
        server.rows = [#"{"id":"1"}"#]
        server.hasMore = true
        let list = try list(try await signIn(), .events)
        let visible = Task { await list.keepFresh() }
        defer { visible.cancel() }
        func age() -> String? { list.contents(installation: host, context).age?.components(separatedBy: ". ").last }
        try await device.wait { !list.rows.results.pages.isEmpty }
        #expect(age() == "Refreshes every minute.")
        device.clock.advance(by: 59)
        try await device.letLateAnswersArrive()
        #expect(server.queries.count == 1)
        device.clock.advance(by: 1)
        try await device.wait { server.queries.count == 2 && list.rows.results.phase == .idle }

        // A refresh would now take the user back to the top.
        await list.rows.results.loadMore()
        #expect(age() == "Pull down to refresh.")
        device.clock.advance(by: 600)
        try await device.letLateAnswersArrive()
        #expect(server.queries.count == 3)

        await list.rows.refresh()
        try await device.wait { server.queries.count == 4 && list.rows.results.pages.count == 1 }
        visible.cancel()
        try await device.letLateAnswersArrive()
        device.clock.advance(by: 600)
        try await device.letLateAnswersArrive()
        #expect(server.queries.count == 4)
    }

    /// The last one has all of its rows.
    @Test(arguments: [
        ("limit:20", "(20)", 20, []), ("limit:900", "(500)", 500, ["Showing the first 500 rows."]),
        ("limit:900", "(500)", 3, []),
    ])
    func aQueryWithALimitHasOnePage(limit: String, sent: String, rows: Int, notes: [String]) async throws {
        server.rows = (0..<rows).map { #"{"id":"\#($0)"}"# }
        server.hasMore = rows > 3
        let list = try list(try await signIn(), .events, "in:events \(limit)")
        list.load()
        try await device.wait { !list.rows.results.pages.isEmpty }
        let contents = list.contents(installation: host, context)
        #expect(contents.notes == notes && !contents.hasMore && contents.rows.count == rows)
        #expect(server.queries == ["in:events \(limit) \(sent)"])
    }

    /// The phone keeps all rows of a list, so there is an end to it.
    @Test func aListEndsAtTenThousandRows() async throws {
        server.rows = (0..<5000).map { #"{"id":"\#($0)"}"# }
        server.hasMore = true
        let list = try list(try await signIn(), .events)
        list.load()
        try await device.wait { !list.rows.results.pages.isEmpty }
        #expect(list.contents(installation: host, context).hasMore)
        await list.rows.results.loadMore()
        var contents = list.contents(installation: host, context)
        #expect(!contents.hasMore && contents.notes == ["Showing the first 10,000 rows."])
        await list.rows.refresh()
        contents = list.contents(installation: host, context)
        #expect(contents.hasMore && contents.notes.isEmpty)
    }

    @Test func aRefusedQueryCanBeEditedAndOldRowsStayAfterAFailure() async throws {
        server.rows = [#"{"id":"1","message":"Login"}"#]
        let list = try list(try await signIn(), .events)
        list.load()
        try await device.wait { !list.rows.results.pages.isEmpty }
        server.refusal = (503, "busy")
        await list.rows.refresh()
        var contents = list.contents(installation: host, context)
        #expect(contents.rows.count == 1 && contents.message == nil && contents.failure != nil && contents.canRetry)
        #expect(!contents.canEdit)

        server.refusal = (400, "unknown field colour")
        await list.rows.open("in:events colour:red", pageSize: 50)
        contents = list.contents(installation: host, context)
        #expect(contents.rows.isEmpty && contents.message == "unknown field colour" && contents.canEdit)

        server.refusal = nil
        server.rows = []
        await list.rows.retry()
        contents = list.contents(installation: host, context)
        #expect(contents.message == "No events match. Try a longer time range." && !contents.canRetry)
    }

    @Test func theAnswerTakesThePlaceOfTheListTheEditorCameFrom() async throws {
        let screens = try await signIn()
        let events = try list(screens, .events)
        screens.openEditor(events.text, in: .observe)
        screens.openEditor(events.text, in: .observe)
        screens.run(try editor(screens, "in:events time:last_1h"), in: .observe)
        #expect(screens.path(of: .observe) == [.list(events)] && events.text == "in:events time:last_1h")
        #expect(events.query == nil)

        // Another list, and then an answer that has no list.
        screens.openEditor(events.text, in: .observe)
        screens.run(try editor(screens, "in:logs"), in: .observe)
        #expect(words(screens) == ["in:logs"])
        screens.openEditor("in:logs", in: .observe)
        screens.run(try editor(screens, "in:logs stats:count()"), in: .observe)
        #expect(words(screens) == ["in:logs", "editor in:logs stats:count()", "result in:logs stats:count()"])
        // A second tap on a saved query opens nothing more.
        screens.openQuery("in:logs stats:count()", in: .observe)
        #expect(words(screens).count == 3)
        // "Edit query" goes back to the text.
        screens.openEditor("in:logs stats:count()", in: .observe)
        #expect(words(screens) == ["in:logs", "editor in:logs stats:count()"])

        let editor = try editor(screens, "time:last_1h")
        screens.run(editor, in: .observe)
        #expect(editor.problem == "Start with what to search, for example in:logs." && words(screens).count == 2)
        editor.text += " "
        #expect(editor.problem == nil)
    }

    @Test func aScreenTheUserLeftAsksForNothingMore() async throws {
        let screens = try await signIn()
        let events = try list(screens, .events)
        events.load()
        try await device.wait { server.queries.count == 1 }
        screens.openEditor(events.text, in: .observe)
        // The logs take the place of the events.
        screens.run(try editor(screens, "in:logs"), in: .observe)
        screens.openDevice("d1", title: "host01", in: .observe)
        guard case .device(let home)? = screens.path(of: .observe).last else { return #expect(Bool(false)) }
        home.identity.show()
        try await device.wait { server.queries.count == 2 }
        screens.setPath([], of: .observe)

        await events.rows.open(events.text, pageSize: 50)
        await events.rows.refresh()
        home.identity.retry()
        await home.refresh()
        #expect(server.queries.count == 2)
    }

    /// The server keeps it for longer than the lists go back by themselves.
    @Test func aTraceIsLookedForAroundTheRowThatLedToIt() async throws {
        let screens = try await signIn()
        let written = try #require(Date(serverText: "2026-05-10T12:00:00Z"))
        screens.openTrace("t-1", at: written, in: .observe)
        guard case .trace(let trace)? = screens.path(of: .observe).last else { return #expect(Bool(false)) }
        trace.trace.show()
        try await device.wait { trace.trace.state == .empty }
        let day = "time:[2026-05-09T12:00:00Z,2026-05-11T12:00:00Z]"
        #expect(server.queries.count == 2 && server.queries.allSatisfy { $0.contains(day) })
        #expect(trace.logs(now: written.addingTimeInterval(33 * 86400)).contains(day))
    }

    @Test func theFirstScreenOfATabStays() async throws {
        let screens = try await signIn()
        guard case .list(let devices)? = screens.first(of: .devices) else { return #expect(Bool(false)) }
        func run(_ text: String) {
            screens.openEditor(devices.text, in: .devices)
            guard case .editor(let editor)? = screens.path(of: .devices).last else { return #expect(Bool(false)) }
            editor.text = text
            screens.run(editor, in: .devices)
        }
        run("in:devices vendor_name:Example")
        #expect(screens.path(of: .devices).isEmpty && devices.text == "in:devices vendor_name:Example")
        run("in:logs")
        #expect(screens.first(of: .devices) == .list(devices))
        guard case .list(let logs)? = screens.path(of: .devices).last else { return #expect(Bool(false)) }
        #expect(logs.list == .logs)
    }

    @Test func theEditorOffersTheWordsOfTheInstallation() async throws {
        let screens = try await signIn()
        screens.openEditor(in: .observe)
        let editor = try editor(screens, "in:l time:last_1h")
        editor.load()
        editor.cursor = 4
        try await device.wait { !editor.suggestions.isEmpty }
        editor.accept(editor.suggestions[0])
        #expect(editor.text == "in:logs time:last_1h" && editor.cursor == 7)
    }

    @Test func theWordsAreAskedForAgainAfterAFailure() async throws {
        let screens = try await signIn()
        func open() throws -> EditorScreen {
            screens.openEditor("in:l", in: .observe)
            guard case .editor(let editor)? = screens.path(of: .observe).last else { throw CancellationError() }
            editor.load()
            return editor
        }
        server.catalogStatus = 503
        let first = try open()
        try await device.wait { server.catalogRequests == 1 }
        #expect(first.suggestions.isEmpty)
        server.catalogStatus = 200
        screens.setPath([], of: .observe)
        let second = try open()
        try await device.wait {
            // Does nothing until the app has the first answer, which no screen shows.
            second.load()
            return second.suggestions == ["in:logs"]
        }
        #expect(server.catalogRequests == 2)
    }

    @Test func anActionIsSentOnceAndShowsEverywhere() async throws {
        server.rows = [FakeExplore.alert("a-1"), FakeExplore.alert("a-2")]
        let screens = try await signIn()
        let alerts = try list(screens, .alerts)
        alerts.load()
        screens.openDevice("d1", title: "host01", in: .devices)
        guard case .device(let home)? = screens.path(of: .devices).last else { return #expect(Bool(false)) }
        home.alerts.show()
        screens.openAlert("a-1", title: "Alert a-1", in: .home)
        guard case .alert(let alert)? = screens.path(of: .home).last else { return #expect(Bool(false)) }
        alert.alert.show()
        try await device.wait {
            !alerts.rows.results.pages.isEmpty && home.alerts.value != nil && alert.alert.value != nil
        }

        device.network.isHolding = true
        screens.changeAlert("a-1", title: "Alert a-1", .acknowledge)
        screens.changeAlert("a-1", title: "Alert a-1", .resolve)
        // Nothing changes before the answer.
        #expect(alert.alert.value.map { Alert($0).status } == .pending && screens.changingAlerts == ["a-1"])
        device.network.isHolding = false
        try await device.wait { screens.changingAlerts.isEmpty }

        #expect(server.actions == ["/api/mobile/v1/alerts/a-1/acknowledge"])
        #expect(alert.result?.message(installation: host, context) == "Acknowledged." && screens.alertResult == nil)
        #expect(alert.alert.value.map { Alert($0).status } == .acknowledged)
        let both: [Alert.Status] = [.acknowledged, .pending]
        #expect(alerts.rows.results.pages.flatMap(\.rows).map { Alert($0).status } == both)
        #expect(home.alerts.value?.map { Alert($0).status } == both)
    }

    /// The server may have done it, so the user has to learn how it ended.
    @Test func theUserLearnsHowAnActionEndedAlsoAfterLeaving() async throws {
        server.rows = [FakeExplore.alert("a-1")]
        let screens = try await signIn()
        screens.openAlert("a-1", title: "Alert a-1", in: .home)
        device.network.isHolding = true
        screens.changeAlert("a-1", title: "Alert a-1", .resolve)
        screens.setPath([], of: .home)
        device.network.set(.offline, for: host)
        device.network.isHolding = false
        try await device.wait { screens.alertResult != nil }
        let text = try #require(screens.alertResult?.message(installation: host, context))
        #expect(text.hasPrefix("Not resolved. host01.example.com cannot be reached."))

        // It is never sent later.
        device.network.set(.working, for: host)
        device.app.refresh()
        try await device.letLateAnswersArrive()
        #expect(server.actions.isEmpty)
        screens.dismissAlertResult()
        #expect(screens.alertResult == nil)
    }

    @Test func anActionTellsNothingAfterTheUserHasSignedOut() async throws {
        let screens = try await signIn()
        device.network.isHolding = true
        screens.changeAlert("a-1", title: "Alert a-1", .resolve)
        try await device.wait { device.network.heldPaths == ["/api/mobile/v1/alerts/a-1/resolve"] }
        device.app.signOut()
        #expect(screens.changingAlerts.isEmpty)
        device.network.isHolding = false
        try await device.settle()
        try await device.letLateAnswersArrive()
        #expect(screens.alertResult == nil)
    }
}
