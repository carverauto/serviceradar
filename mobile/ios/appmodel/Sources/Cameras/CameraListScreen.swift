import Foundation
import Observation
import ServiceRadarCameras
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The cameras with their chips, their search field and the stills. Those that are not online stand first, when the
/// server could count them.
@MainActor @Observable
public final class CameraListScreen: ScreenModel {
    /// Those that are online, or all of them without counts or with a search or a filter.
    public let rows: RowList
    /// The first ones that are not online.
    private let others: RowList
    private let counts: Part<CameraTally>
    /// When the counts and the lists came the last time.
    private var goodAt: Date?
    public private(set) var isAsking = false
    public private(set) var query = CameraQuery()
    /// What the user typed. A search starts when they stop for a moment.
    public var searchText = "" { didSet { search() } }

    @ObservationIgnored private let source: ExploreSource
    @ObservationIgnored private let cameras: CameraSource
    @ObservationIgnored private var askedAt: ContinuousClock.Instant?
    /// Goes up when the user wants to see something else.
    @ObservationIgnored private var wish = 0
    @ObservationIgnored private var isVisible = false
    /// Goes up each time the user comes to the screen.
    @ObservationIgnored private var visits = 0
    @ObservationIgnored private var tiles: [String] = []
    /// Of all rows that were here, so that a filter does not take the other choices away.
    @ObservationIgnored private var vendors: Set<String> = []
    @ObservationIgnored private var pause: Task<Void, Never>?

    init(source: ExploreSource, cameras: CameraSource) {
        self.source = source
        self.cameras = cameras
        rows = source.rowList()
        others = source.rowList()
        let load = source.load(.camerasByState)
        counts = Part(time: source.time) { () async throws(APIError) in try await load().flatMap(CameraTally.init) }
    }

    /// From left to right.
    public var groups: [ChipGroup] { query.groups(vendors: vendors.union(shownVendors)) }

    private var shownVendors: Set<String> {
        Set(lists.flatMap(\.results.pages).flatMap(\.rows).compactMap(cameraVendor))
    }

    /// Nil without counts, and with a search or a filter.
    private var tally: CameraTally? {
        guard query.isPlain, let tally = counts.value, tally.online + tally.notOnline > 0 else { return nil }
        return tally
    }

    /// What the server counted. Nil without counts, and with a search or a filter.
    public var online: Int? { tally?.online }
    public var notOnline: Int? { tally?.notOnline }

    /// One below the other. A kind without a camera has none.
    private var lists: [RowList] {
        guard let tally else { return [rows] }
        return (tally.notOnline > 0 ? [others] : []) + (tally.online > 0 ? [rows] : [])
    }

    /// Loads the rows and the stills, and loads them again as they get old, until the calling task is cancelled.
    /// For use while the screen is visible.
    public func keepFresh() async {
        visits += 1
        let visit = visits
        isVisible = true
        if askedAt == nil { ask() }
        await everySecond(source.time) {
            cameras.stills.want(tiles, on: self)
            guard query.isPlain else { return rows.refreshIfDue() }
            guard !isAsking, let askedAt, source.time.now() >= askedAt + refreshPause(after: failure) else { return }
            // With more pages the user would lose their place.
            Task { await load(keepsPlace: rows.results.pages.count > 1) }
        }
        // The user may be back already.
        guard visit == visits else { return }
        isVisible = false
        cameras.stills.leave(self)
    }

    /// The user sees the tiles of these cameras, by the keys of their rows, and no others.
    public func see(_ cameras: [String]) {
        tiles = cameras
        if isVisible { self.cameras.stills.want(tiles, on: self) }
    }

    /// Nil until the first answer.
    public func still(of row: ExploreRow) -> CameraStill? { row.key.flatMap(cameras.stills.still) }

    /// Nil takes the filter of the group away.
    public func choose(_ choice: String?, in group: String) { change { $0.choose(choice, in: group) } }

    /// "6 of 24 cameras are not online". Nil with a search or a filter, and before the cameras are here.
    public func sentence(_ context: RowContext) -> String? {
        guard query.isPlain, !isLoadingCounts else { return nil }
        let results = rows.results
        let listed = RowPages.cameras.rows(results.pages, context)
        return (tally ?? CameraTally(of: listed, hasMore: results.hasMore))?.sentence(context.formats)
    }

    private var isLoadingCounts: Bool { counts.state == .loading }

    /// "48 more are not online", after the first ones of them. Pressing it chooses the filter for them.
    public func moreNotOnline(_ context: RowContext) -> String? {
        let shown = others.results.pages.reduce(0) { $0 + $1.rows.count }
        guard let tally, shown > 0, tally.notOnline > shown else { return nil }
        let count = tally.notOnline - shown
        return "\(context.formats.count(count)) more \(count == 1 ? "is" : "are") not online"
    }

    public func showNotOnline() { choose("Not online", in: "Availability") }

    /// How many of the rows stand before `moreNotOnline`.
    public func notOnlineCount(_ context: RowContext) -> Int {
        tally == nil ? 0 : RowPages.cameras.rows(others.results.pages, context).count
    }

    /// `isHome` for the start of a user who may see nothing but cameras: without counts, those of a page that are not
    /// online stand first there.
    public func contents(installation name: String, isHome: Bool = false, _ context: RowContext) -> ListContents {
        func list(_ list: RowList, isOrdered: Bool) -> [ExploreRow] {
            let pages = list.results.pages
            let all = RowPages.cameras.rows(pages, context)
            return isOrdered ? faultsFirst(all, pages: pages.map(\.rows.count)) : all
        }
        let lists = lists
        let all = lists.flatMap { list($0, isOrdered: $0 === others || isHome && tally == nil) }
        return ListContents(
            lists, all, empty: query.isPlain ? "No cameras yet. \(Self.wayToAdd(name))" : CameraQuery.emptyText,
            refreshes: true, name: name,
            countsFailure: tally == nil ? nil : counts.failure, goodAt: query.isPlain ? goodAt : nil, context)
    }

    /// How to get the first camera. `name` is the installation's.
    public static func wayToAdd(_ name: String) -> String {
        "Open \(name) on a computer. In the settings, give an agent the plugin for your cameras or their recorder."
    }

    /// The server answered that there is no camera.
    public var isEmpty: Bool {
        query.isPlain && !isAsking && rows.results.phase == .idle && !rows.results.pages.isEmpty
            && lists.flatMap(\.results.pages).allSatisfy(\.rows.isEmpty)
    }

    /// Asks for the counts and the lists again.
    public func refresh() async { if query.isPlain { await load(keepsPlace: false) } else { await rows.refresh() } }

    public func retry() async { if query.isPlain { await refresh() } else { await rows.retry() } }

    /// The user looks for some of the cameras.
    public var isSearched: Bool { !query.isPlain || !searchText.isEmpty }

    /// Takes the search and all filters away.
    public func clear() {
        searchText = ""
        change { $0 = CameraQuery() }
    }

    /// Takes along what the user has typed.
    private func change(_ edit: (inout CameraQuery) -> Void = { _ in }) {
        pause?.cancel()
        var next = query
        next.setSearch(searchText)
        edit(&next)
        guard next != query else { return }
        query = next
        ask()
    }

    private func search() {
        pause?.cancel()
        pause = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            change()
        }
    }

    private func ask() {
        vendors.formUnion(shownVendors)
        wish += 1
        let text = query.text
        if query.isPlain {
            Task { if counts.isAsked { await showLists(keepsPlace: false) } else { await load(keepsPlace: false) } }
        } else {
            Task { await rows.open(text, pageSize: CameraQuery.pageSize) }
        }
    }

    private var failure: APIError? { counts.failure ?? lists.lazy.compactMap(\.failure).first }

    /// The counts come first, because they say which lists there are.
    private func load(keepsPlace: Bool) async {
        askedAt = source.time.now()
        isAsking = true
        defer {
            isAsking = false
            if failure == nil { goodAt = source.now() }
        }
        let wish = wish
        if counts.isAsked { await counts.refresh() } else { _ = await counts.loaded() }
        if wish == self.wish { await showLists(keepsPlace: keepsPlace) }
    }

    private func showLists(keepsPlace: Bool) async {
        let tally = tally
        async let first: Void =
            tally.map { $0.notOnline > 0 } == true
            ? show(CameraQuery.notOnlineFirst, in: others, keepsPlace: false) : ()
        if tally.map({ $0.online > 0 }) != false {
            await show(tally == nil ? query.text : CameraQuery.online, in: rows, keepsPlace: keepsPlace)
        }
        await first
    }

    private func show(_ text: String, in list: RowList, keepsPlace: Bool) async {
        if text != list.text {
            await list.open(text, pageSize: CameraQuery.pageSize)
        } else if !keepsPlace {
            await list.refresh()
        }
    }
}
