import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// What a list of dashboards shows in each of its states.
@MainActor @Suite struct CatalogViewTests {
    private let device = AppFixture()

    private func entry(_ id: String, description: String = "") -> String {
        """
        {"type":"authored","id":"\(id)","title":"\(id)","description":"\(description)","favorite":true,
         "template":false,"folder_id":null,"path":[{"id":"f-1","title":"SITE01"},{"id":"f-2","title":"Hall A"}],
         "web_path":"/dashboard/\(id)"}
        """
    }

    private func page(_ dashboards: [String] = [], favorites: [String] = [], next: Int? = nil) -> String {
        """
        {"folder":null,"breadcrumbs":[{"id":"f-1","title":"SITE01"},{"id":"f-2","title":"Hall A"}],"folders":[],
         "dashboards":[\(dashboards.joined(separator: ","))],"templates":[],
         "favorites":[\(favorites.joined(separator: ","))],"next_page":\(next.map(String.init) ?? "null")}
        """
    }

    /// A folder whose list got these pages, and then this failure.
    private func folder(_ pages: [String], id: String? = nil, failure: APIError? = nil) async throws -> FolderScreen {
        try await device.signIn(to: "host01.example.com")
        let screens = try #require(device.app.screens)
        if let id { screens.openFolder(id, title: "", in: .dashboards) }
        let shown = id == nil ? screens.first(of: .dashboards) : screens.path(of: .dashboards).last
        guard case .folder(let folder)? = shown else { throw CancellationError() }
        await folder.list.open { page async throws(APIError) in
            let index = page ?? 0
            guard index < pages.count else { throw failure ?? .notFound }
            return try FolderPage(document: Data(pages[index].utf8))
        }
        for _ in pages.dropFirst() { await folder.list.loadMore() }
        if failure != nil { await folder.list.loadMore() }
        return folder
    }

    @Test func anEntryOnTwoPagesIsShownOnce() async throws {
        let first = page([entry("a", description: "Uplinks")], favorites: [entry("a")], next: 1)
        let folder = try await folder([first, page([entry("a"), entry("b")])])
        let sections = folder.contents(installation: "").sections
        #expect(sections.map(\.title) == ["Favorites", "Dashboards"])
        #expect(sections.map { $0.rows.map(\.detail) } == [["SITE01 / Hall A"], ["Uplinks", nil]])
        // A list with one ID twice is drawn wrong.
        #expect(Set(sections.flatMap(\.rows).map(\.id)).count == 3)
    }

    @Test func aFailureIsShownInPlaceOfTheListOrAboveIt() async throws {
        let offline = "host01 cannot be reached. Check your connection, then try again."
        let empty = try await folder([], failure: .offline).contents(installation: "host01")
        #expect(empty.message == offline && empty.canRetry && empty.notice == nil)

        let stale = try await folder([page([entry("a")], next: 1)], failure: .offline)
            .contents(installation: "host01")
        #expect(stale.notice == offline && stale.canRetry && stale.message == nil && stale.sections.count == 1)
        // The user asks for the next page again, not the list by itself.
        #expect(!stale.hasMore)
    }

    @Test func anEmptyFolderSaysSo() async throws {
        #expect(try await folder([page()]).contents(installation: "").message == "There are no dashboards yet.")
        let inner = try await folder([page()], id: "f-2")
        #expect(inner.contents(installation: "").message == "This folder is empty.")
        #expect(inner.parents.map(\.title) == ["SITE01"])
    }

    @Test func aListIsLoadingOnlyWhileItHasNothingToShow() async throws {
        try await device.signIn(to: "host01.example.com")
        guard case .folder(let root)? = device.app.screens?.first(of: .dashboards) else { throw CancellationError() }
        // Nothing is asked yet, so the screen must not say that there is nothing.
        #expect(root.contents(installation: "").isLoading && root.favorites(installation: "").isLoading)
        for isFirst in [true, false] {
            device.network.isHolding = true
            let request = Task { if isFirst { await root.load() } else { await root.list.refresh() } }
            try await device.wait { !device.network.heldPaths.isEmpty }
            let view = root.contents(installation: "")
            #expect(view.isLoading == isFirst && view.sections.isEmpty == isFirst && view.message == nil)
            device.network.isHolding = false
            await request.value
        }
    }

    @Test func favoritesDoNotPageThroughTheOtherDashboards() async throws {
        let favorite = page(favorites: [entry("a")], next: 1)
        #expect(try await folder([favorite]).favorites(installation: "").hasMore)
        #expect(try await !folder([favorite, page([entry("b")], next: 2)]).favorites(installation: "").hasMore)
        let none = try await folder([page([entry("b")])]).favorites(installation: "")
        #expect(none.message == "You have no favorites yet. Mark a dashboard as a favorite to see it here.")
    }

    @Test func aSearchThatFindsNothingNamesIt() async throws {
        try await device.signIn(to: "host01.example.com")
        device.app.screens?.openSearch(in: .dashboards)
        guard case .search(let search)? = device.app.screens?.path(of: .dashboards).last else {
            return #expect(Bool(false))
        }
        #expect(search.results(installation: "").message == "Search for folders and dashboards.")
        device.network.dashboards.isEmpty = true
        search.text = "uplink"
        try await device.wait { !search.list.pages.isEmpty }
        #expect(search.results(installation: "").message == "Nothing was found for \"uplink\".")
    }

    @Test(
        arguments: [
            (.rejected(reason: "unknown entity 'x'"), "unknown entity 'x'"),
            (.rejected(reason: "starrocks_required"), "This needs StarRocks on this installation."),
            (.rejected(reason: nil), "host01 did not accept the request."),
            (.forbidden, "Your account may not see this. Ask an administrator of host01 for access."),
            (.serverUnavailable(retryAfter: 3600), "host01 cannot answer right now. Try again in 60 minutes."),
            (.serverUnavailable(retryAfter: 61), "host01 cannot answer right now. Try again in 2 minutes."),
        ] as [(APIError, String)])
    func aFailedRequestSaysWhy(error: APIError, message: String) {
        #expect(error.message(for: "host01") == message)
    }
}
