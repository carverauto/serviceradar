import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// The layers of a map panel, each loaded by itself.
@MainActor @Suite struct MapLayersTests {
    @MainActor final class Calls {
        var panelGone = 0
    }

    private let transport = HeldTransport()
    private let calls = Calls()
    private let open: OpenDashboard

    init() throws {
        let calls = calls
        open = OpenDashboard(
            try Dashboard(document: example("dashboard_package")),
            api: DashboardsAPI(client: try signedInClient(transport)), onPanelGone: { calls.panelGone += 1 })
    }

    private var map: Panel { open.dashboard.panels[0] }
    private var layers: [String: OpenDashboard.LayerState] { open.states[map.id]?.layers ?? [:] }

    private func rows(_ count: Int) -> Result<HTTPResponse, TransportError> {
        let file = ArrowWriter(.init("ap_count", integers: Array(repeating: 1, count: count))).file()
        return .success(HTTPResponse(status: 200, body: file))
    }

    /// Answers the panel's request, and waits for those of its two layers. Returns the places of `links` and `sites`.
    private func answerPanel(_ request: Int, then count: Int) async throws -> (links: Int, sites: Int) {
        await transport.answer(request, .success(HTTPResponse(status: 200, body: try example("panel_map"))))
        let requests = try await transport.received(count)
        func place(_ id: String) throws -> Int {
            try #require(requests.lastIndex { $0.url.path.hasSuffix("/layers/\(id)/data") })
        }
        return (try place("links"), try place("sites"))
    }

    @Test func eachLayerHasItsOwnAnswer() async throws {
        let load = Task { await open.reload(map) }
        _ = try await transport.received(1)
        let first = try await answerPanel(0, then: 3)
        #expect(open.states[map.id]?.result != nil && open.states[map.id]?.isLoading == true)
        await transport.answer(first.sites, rows(3))
        for _ in 0..<100_000 where layers["sites"]?.loadedAt == nil { await Task.yield() }
        // The other one is still on its way.
        #expect(layers["sites"]?.drawn.rows.count == 3 && open.states[map.id]?.isLoading == true)
        let refusal = Data(#"{"error":{"code":"starrocks_required","message":"This needs StarRocks."}}"#.utf8)
        await transport.answer(first.links, .success(HTTPResponse(status: 409, body: refusal)))
        await load.value
        #expect(layers["links"]?.error?.code == .starrocksRequired)
        #expect(open.states[map.id]?.isLoading == false)

        // The rows stay the same instance until there are new ones, so that the map is not drawn again.
        let drawn = try #require(layers["sites"]?.drawn)
        let refresh = Task { await open.reload(map) }
        _ = try await transport.received(4)
        let second = try await answerPanel(3, then: 6)
        #expect(layers["sites"]?.drawn === drawn)
        await transport.answer(second.sites, .failure(.offline))
        await transport.answer(second.links, rows(1))
        await refresh.value
        #expect(layers["sites"]?.drawn === drawn && layers["sites"]?.failure == .offline)
        #expect(layers["links"]?.drawn.rows.count == 1 && layers["links"]?.error == nil)
        #expect(calls.panelGone == 0)
    }

    @Test func anAnswerForOlderInputsIsDropped() async throws {
        let load = Task { await open.reload(map) }
        _ = try await transport.received(1)
        let old = try await answerPanel(0, then: 3)
        await transport.answer(old.links, rows(2))
        open.setVariable("region", to: "south")
        #expect(layers.isEmpty)
        // One request for each panel.
        let requests = try await transport.received(5)
        let panel = try #require(requests.lastIndex { $0.url.path.hasSuffix("/panels/\(map.id)/data") })
        let new = try await answerPanel(panel, then: 7)
        guard case .object(let inputs) = try body(of: await transport.requests[new.sites]) else {
            return #expect(Bool(false))
        }
        #expect(inputs["variables"] == .object(["region": .string("south")]))

        await transport.answer(old.sites, rows(9))
        await load.value
        #expect(layers["sites"]?.loadedAt == nil && layers["links"]?.loadedAt == nil)
        await transport.answer(new.sites, rows(4))
        await transport.answer(new.links, rows(5))
        await open.reload(map)
        #expect(layers["sites"]?.drawn.rows.count == 4 && layers["links"]?.drawn.rows.count == 5)
    }

    @Test func aMapThatLeftTheScreenKeepsNoRowsAndLoadsThemAgain() async throws {
        let load = Task { await open.reload(map) }
        _ = try await transport.received(1)
        let first = try await answerPanel(0, then: 3)
        await transport.answer(first.links, rows(2))
        open.dropMaps()
        await transport.answer(first.sites, rows(2))
        await load.value
        #expect(open.states[map.id] == nil)

        let screen = Task { await open.keepFresh() }
        // The other panel was never loaded.
        #expect(try await transport.received(5).suffix(2).contains { $0.url.path.hasSuffix("/\(map.id)/data") })
        screen.cancel()
        await screen.value
    }

    @Test func aLayerThatIsGoneMeansAnotherDashboard() async throws {
        let load = Task { await open.reload(map) }
        _ = try await transport.received(1)
        let first = try await answerPanel(0, then: 3)
        for request in [first.links, first.sites] {
            await transport.answer(request, .success(HTTPResponse(status: 404)))
        }
        await load.value
        #expect(calls.panelGone == 1)
    }

    @Test func aGoneLayerIsNotReportedAgainWhenThePanelCannotBeAsked() async throws {
        let load = Task { await open.reload(map) }
        _ = try await transport.received(1)
        let first = try await answerPanel(0, then: 3)
        await transport.answer(first.links, .success(HTTPResponse(status: 404)))
        await transport.answer(first.sites, rows(2))
        await load.value
        #expect(calls.panelGone == 1)

        let retry = Task { await open.reload(map) }
        _ = try await transport.received(4)
        await transport.answer(3, .failure(.offline))
        await retry.value
        #expect(open.states[map.id]?.failure == .offline && layers["links"]?.failure == nil)
        #expect(calls.panelGone == 1)
    }
}
