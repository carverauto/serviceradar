import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@Suite struct DocumentTests {
    static let site = "a1000000-0000-4000-8000-000000000001"
    static let closet = "a1000000-0000-4000-8000-000000000002"
    static let overview = "d1000000-0000-4000-8000-000000000001"
    static let template = "d1000000-0000-4000-8000-000000000002"

    /// Also covers documents that are added later, such as those the server's own tests write.
    @Test func everyExampleDecodes() throws {
        #expect(!examples.isEmpty)
        for (name, document) in examples.sorted(by: { $0.key < $1.key }) {
            switch name {
            case _ where name.hasPrefix("dashboards_search"): _ = try SearchPage(document: document)
            case _ where name.hasPrefix("dashboards_"): _ = try FolderPage(document: document)
            case _ where name.hasPrefix("dashboard"): _ = try Dashboard(document: document)
            case _ where name.hasPrefix("panel_"): _ = try PanelResult(document: document)
            case _ where name.hasPrefix("srql"): _ = try SRQLResult(document: document)
            default: Issue.record("\(name) is not a known document")
            }
        }
    }

    @Test func theRootKeepsWhatIsWellFormed() throws {
        let page = try FolderPage(document: example("dashboards_root"))
        #expect(page.folder == nil && page.breadcrumbs.isEmpty && page.templates.isEmpty)
        #expect(page.folders.map(\.title) == ["SITE01"])
        #expect(page.dashboards.map(\.id) == ["example-package"])
        #expect(page.dashboards.first?.type == .package)
        #expect(page.next == 1)

        let favorite = try #require(page.favorites.first)
        #expect(favorite.type == .authored && favorite.id == Self.overview)
        #expect(favorite.isFavorite && !favorite.isTemplate)
        #expect(favorite.description == "Links and hosts")
        #expect(favorite.path.map(\.id) == [Self.site])
        #expect(favorite.webPath == "/dashboard/\(Self.overview)")
    }

    @Test func aFolderListsTheTemplatesThatApplyToIt() throws {
        let page = try FolderPage(document: example("dashboards_folder"))
        #expect(page.folder?.title == "Closet 1")
        #expect(page.breadcrumbs.map(\.id) == [Self.site, Self.closet])
        #expect(page.templates.map(\.folderID) == [Self.closet])
        #expect(page.templates.allSatisfy { $0.isTemplate && !$0.isFavorite })
        #expect(page.next == nil)
    }

    @Test func searchResultsCarryTheirPath() throws {
        let page = try SearchPage(document: example("dashboards_search"))
        #expect(page.folders.map(\.path) == page.dashboards.map(\.path))
        #expect(page.folders.first?.path.map(\.title) == ["SITE01"])
        #expect(page.next == 3)
    }

    @Test func aDashboardKeepsWhatIsNewerThanThisApp() throws {
        let dashboard = try Dashboard(document: example("dashboard"))
        #expect(dashboard.id == Self.template && dashboard.isTemplate && !dashboard.isFavorite)
        #expect(dashboard.folder?.id == Self.closet)
        #expect(dashboard.folder?.path.map(\.title) == ["SITE01", "Closet 1"])

        #expect(dashboard.variables.map(\.name) == ["host", "limit", "later"])
        #expect(dashboard.variables.map(\.type) == [.string, .integer, .string])
        #expect(dashboard.variables.map(\.options) == [["host01", "host02"], [], []])
        #expect(dashboard.variables.map(\.defaultValue) == ["host01", "10", ""])

        // The panel without a layout is malformed.
        #expect(dashboard.panels.map(\.title) == ["Hosts", "States", "Newer panel"])
        #expect(dashboard.panels.map(\.type) == ["stat", "status_list", "added_later"])
        #expect(dashboard.panels.map(\.refreshSeconds) == [30, nil, nil])
        #expect(dashboard.panels[1].layout.place == [3, 0, 9, 6])
    }

    @Test func aPackageCanHaveAMapWithTiles() throws {
        let dashboard = try Dashboard(document: example("dashboard_package"))
        #expect(dashboard.basemap?.attribution == "Example Maps")
        #expect(dashboard.basemap?.tiles(isDark: true) == "https://tiles.example.com/dark/{z}/{x}/{y}.png")
        #expect(dashboard.basemap?.tiles(isDark: false) == "https://tiles.example.com/light/{z}/{x}/{y}.png")
        #expect(try Dashboard(document: example("dashboard")).basemap == nil)

        guard case .map(let map)? = try PanelResult(document: example("panel_map")).data, map.layers.count == 3,
            case .drawable(let links) = map.layers[0], case .drawable(let sites) = map.layers[2]
        else { return #expect(Bool(false)) }
        #expect(map.camera == MapCamera(longitude: 10.5, latitude: 50, zoom: 4))
        #expect(links.id == "links" && map.layers[1] == .unsupported(id: "heat", type: "added_later"))
        // The names an author chose stay as they are, also in the keys of a colour map.
        guard case .points(let position, let fill, _, let cluster?) = sites.kind else { return #expect(Bool(false)) }
        #expect(position.longitude == "longitude" && cluster.sums == ["ap_count"] && fill.field == "link_state")
        #expect(fill.color("up_link", .light) != fill.color("downLink", .light))
        #expect(sites.sheet?.titleField == "site_name" && sites.sheet?.link?.field == "device_uid")
    }

    @Test(arguments: ["null", "false", "true"])
    func onlyAPackageWithAMobileViewOpensInTheApp(native: String) throws {
        func opens(_ type: String) throws -> Bool? {
            let entry = """
                {"type":"\(type)","id":"p","title":"","description":null,"favorite":false,"template":false,
                 "folder_id":null,"path":[],"web_path":"/dashboards/p","native":\(native)}
                """
            let page = #"{"folders":[],"dashboards":[\#(entry)],"next_page":null}"#
            return try SearchPage(document: Data(page.utf8)).dashboards.first?.opensInApp
        }
        #expect(try opens("package") == (native == "true"))
        #expect(try opens("authored") == true)
    }

    @Test func theFirstOfTwoVariablesWithOneNameCounts() throws {
        let variables = ["1", "2"].map {
            #"{"name":"limit","label":"","type":"integer","options":[],"default":"\#($0)"}"#
        }
        let text = """
            {"id":"d","title":"","description":null,"favorite":false,"template":false,"web_path":"/dashboard/d",
             "folder":null,"panels":[],"variables":[\(variables.joined(separator: ","))]}
            """
        #expect(try Dashboard(document: Data(text.utf8)).variables.map(\.defaultValue) == ["1"])
    }

    /// The server accepts at most a day, and treats no refresh and zero alike.
    @Test(arguments: [("null", "0"), ("86400", "90000")])
    func refreshTimesThatMeanTheSameAreTheSameContent(one: String, other: String) throws {
        func dashboard(_ refresh: String) throws -> Dashboard {
            let text = """
                {"id":"d","title":"","description":null,"favorite":false,"template":false,"web_path":"/dashboard/d",
                 "folder":null,"variables":[],
                 "panels":[{"id":"p","title":"","type":"stat","layout":{},"refresh_seconds":\(refresh)}]}
                """
            return try Dashboard(document: Data(text.utf8))
        }
        #expect(try dashboard(one).hasSameContent(as: dashboard(other)))
        #expect(try !dashboard("10").hasSameContent(as: dashboard("20")))
    }

    @Test(arguments: ["", "[]", "{}", "<html>", #"{"folders":{},"dashboards":[],"next_page":null}"#])
    func anotherDocumentIsAnUnexpectedAnswer(text: String) {
        let error = APIError.unexpected(status: nil)
        #expect(throws: error) { try FolderPage(document: Data(text.utf8)) }
        #expect(throws: error) { try SearchPage(document: Data(text.utf8)) }
        #expect(throws: error) { try Dashboard(document: Data(text.utf8)) }
        #expect(throws: error) { try PanelResult(document: Data(text.utf8)) }
        #expect(throws: error) { try SRQLResult(document: Data(text.utf8)) }
    }
}
