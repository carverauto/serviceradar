import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@MainActor @Suite struct OpenDashboardTests {
    private let transport = HeldTransport()
    private let open: OpenDashboard

    init() throws {
        let dashboard = try Dashboard(document: example("dashboard"))
        open = OpenDashboard(dashboard, api: DashboardsAPI(client: try signedInClient(transport)))
    }

    private var panel: Panel { open.dashboard.panels[0] }

    private func answer(_ text: String) -> Result<HTTPResponse, TransportError> {
        let body = """
            {"panel_id":"p","type":"stat","generated_at":"2027-01-02T00:00:00Z","error":null,"data":{"kind":"value",
             "value":null,"text":"\(text)","unit":null,"label":null,"severity":null,"trend":null}}
            """
        return .success(HTTPResponse(status: 200, body: Data(body.utf8)))
    }

    /// The text a panel shows.
    private func text(_ panel: Panel) -> String? {
        guard case .value(let value) = open.states[panel.id]?.result?.data else { return nil }
        return value.text
    }

    @Test func aChangedInputLoadsEveryPanelAgain() async throws {
        open.setVariable("host", to: "host02")
        let requests = try await transport.received(3)

        let root = "https://host01.example.com/api/mobile/v1/dashboards/authored/\(open.dashboard.id)/panels/"
        #expect(Set(requests.map(\.url.absoluteString)) == Set(open.dashboard.panels.map { "\(root)\($0.id)/data" }))
        let folder = try #require(open.dashboard.folder?.id)
        for request in requests {
            let variables = ["host": "host02", "limit": "10", "later": ""].mapValues(JSONValue.string)
            #expect(
                try body(of: request)
                    == .object(["folder": .string(folder), "variables": .object(variables), "time": .null]))
        }

        // The same inputs again change nothing.
        open.setVariable("host", to: "host02")
        open.setVariable("not a variable", to: "x")
        open.setTimeRange(nil)
        open.setTimeRange(.last6Hours)
        for request in try await transport.received(6).dropFirst(3) {
            guard case .object(let fields) = try body(of: request) else { return #expect(Bool(false)) }
            #expect(fields["time"] == .string("last_6h"))
        }
    }

    @Test func onePanelThatFailsLeavesTheOthersAlone() async throws {
        let load = Task { await open.reload() }
        for (index, request) in try await transport.received(3).enumerated() {
            await transport.answer(index, request.url.path.contains(panel.id) ? .failure(.offline) : answer("new"))
        }
        await load.value
        #expect(open.dashboard.panels.map(text) == [nil, "new", "new"])
        #expect(open.dashboard.panels.map { open.states[$0.id]?.failure } == [.offline, nil, nil])
        #expect(open.states.values.allSatisfy { !$0.isLoading })
    }

    @Test(arguments: [true, false])
    func anAnswerForOlderInputsIsDropped(arrivesLast: Bool) async throws {
        let old = Task { await open.reload(panel) }
        _ = try await transport.received(1)
        open.setVariable("host", to: "host02")
        let requests = try await transport.received(4)
        let new = try #require(requests.lastIndex { $0.url.path.contains(panel.id) })
        for request in arrivesLast ? [new, 0] : [0, new] {
            await transport.answer(request, answer(request == 0 ? "old" : "new"))
            await request == 0 ? old.value : open.reload(panel)
        }
        #expect(text(panel) == "new")
        #expect(open.states[panel.id]?.isLoading == false)
    }

    @Test func aReloadWhileTheSameRequestRunsIsIgnored() async throws {
        let first = Task { await open.reload(panel) }
        _ = try await transport.received(1)
        let second = Task { await open.reload(panel) }
        for _ in 0..<100 { await Task.yield() }
        // The system cancels a pull to refresh when the screen changes.
        first.cancel()
        await transport.answer(0, answer("only"))
        await second.value
        #expect(await transport.requests.count == 1)
        #expect(text(panel) == "only" && open.states[panel.id]?.isLoading == false)
    }

    @Test func aFailedReloadKeepsTheDataUntilTheInputsChange() async throws {
        for (index, answer) in [answer("first"), .failure(.offline)].enumerated() {
            let load = Task { await open.reload(panel) }
            _ = try await transport.received(index + 1)
            #expect(open.states[panel.id]?.isLoading == true)
            await transport.answer(index, answer)
            await load.value
            #expect(text(panel) == "first")
            #expect(open.states[panel.id]?.failure == (index == 1 ? .offline : nil))
            #expect(open.states[panel.id]?.isLoading == false)
        }
        open.setTimeRange(.last7Days)
        #expect(text(panel) == nil && open.states[panel.id]?.failure == nil)
    }
}
