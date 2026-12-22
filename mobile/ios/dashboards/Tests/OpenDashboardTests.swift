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

    @Test func loadsEveryPanelWithTheChosenInputs() async throws {
        open.setVariable("host", to: "host02")
        open.setVariable("not a variable", to: "x")
        open.setTimeRange(.last6Hours)
        let load = Task { await open.reload() }
        let requests = try await transport.received(3)

        let root = "https://host01.example.com/api/mobile/v1/dashboards/authored/\(open.dashboard.id)/panels/"
        #expect(Set(requests.map(\.url.absoluteString)) == Set(open.dashboard.panels.map { "\(root)\($0.id)/data" }))
        let folder = try #require(open.dashboard.folder?.id)
        for request in requests {
            let variables = ["host": "host02", "limit": "10", "later": ""].mapValues(JSONValue.string)
            #expect(
                try body(of: request)
                    == .object(["folder": .string(folder), "variables": .object(variables), "time": .string("last_6h")])
            )
        }

        // One panel that fails leaves the others alone.
        for (index, request) in requests.enumerated() {
            await transport.answer(index, request.url.path.contains(panel.id) ? .failure(.offline) : answer("new"))
        }
        await load.value
        #expect(open.dashboard.panels.map(text) == [nil, "new", "new"])
        #expect(open.dashboard.panels.map { open.states[$0.id]?.failure } == [.offline, nil, nil])
        #expect(open.states.values.allSatisfy { !$0.isLoading })
    }

    @Test func aTimeRangeThatIsNotChosenIsSentAsNull() async throws {
        let load = Task { await open.reload(panel) }
        let request = try #require(try await transport.received(1).first)
        guard case .object(let fields) = try body(of: request) else { return #expect(Bool(false)) }
        #expect(fields["time"] == .null)
        await transport.answer(0, answer("new"))
        await load.value
    }

    @Test(arguments: [true, false])
    func anAnswerForOlderInputsIsDropped(arrivesLast: Bool) async throws {
        let old = Task { await open.reload(panel) }
        _ = try await transport.received(1)
        open.setVariable("host", to: "host02")
        if !arrivesLast {
            await transport.answer(0, answer("old"))
            await old.value
            #expect(open.states.isEmpty)
        }
        let new = Task { await open.reload(panel) }
        _ = try await transport.received(2)
        await transport.answer(1, answer("new"))
        await new.value
        if arrivesLast {
            await transport.answer(0, answer("old"))
            await old.value
        }
        #expect(text(panel) == "new")
        #expect(open.states[panel.id]?.isLoading == false)
    }

    /// For example a pull to refresh that the system cancels while the first load is under way.
    @Test(arguments: [true, false])
    func aReloadThatIsGivenUpDoesNotCostTheAnswerBeforeIt(isGivenUpFirst: Bool) async throws {
        let first = Task { await open.reload(panel) }
        _ = try await transport.received(1)
        let second = Task { await open.reload(panel) }
        _ = try await transport.received(2)
        if isGivenUpFirst {
            await transport.answer(1, .failure(.cancelled))
            await second.value
            #expect(open.states[panel.id]?.isLoading == true)
        }
        await transport.answer(0, answer("first"))
        await first.value
        if !isGivenUpFirst {
            #expect(open.states[panel.id]?.isLoading == true)
            await transport.answer(1, .failure(.cancelled))
            await second.value
        }
        #expect(text(panel) == "first")
        #expect(open.states[panel.id]?.failure == nil && open.states[panel.id]?.isLoading == false)
    }

    @Test func anOlderAnswerDoesNotReplaceANewerOne() async throws {
        let old = Task { await open.reload(panel) }
        _ = try await transport.received(1)
        let new = Task { await open.reload(panel) }
        _ = try await transport.received(2)
        await transport.answer(1, answer("new"))
        await new.value
        await transport.answer(0, answer("old"))
        await old.value
        #expect(text(panel) == "new" && open.states[panel.id]?.isLoading == false)
    }

    @Test func aFailedReloadKeepsTheDataUntilTheInputsChange() async throws {
        for (index, answer) in [answer("first"), .failure(.offline), .failure(.cancelled)].enumerated() {
            let load = Task { await open.reload(panel) }
            _ = try await transport.received(index + 1)
            #expect(open.states[panel.id]?.isLoading == true)
            await transport.answer(index, answer)
            await load.value
            #expect(text(panel) == "first")
            #expect(open.states[panel.id]?.failure == (index == 1 ? .offline : nil))
            #expect(open.states[panel.id]?.isLoading == false)
        }
        open.setTimeRange(nil)
        #expect(text(panel) == "first")
        open.setTimeRange(.last7Days)
        #expect(open.states.isEmpty)
    }
}
