import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The tab Devices: the devices of each site by their state, and one segment of them. With a search or a filter it is a
/// list as any other.
@MainActor @Observable
public final class DevicesScreen: ScreenModel {
    /// The search field, the filters and the rows.
    public let list: ListScreen
    /// Nil for all sites.
    public private(set) var site: String?
    /// The user wants to see more than the first sites.
    public var showsAllSites = false

    let counts: Part<DeviceTally>
    /// When both the counts and the list came the last time.
    private(set) var goodAt: Date?
    private var chosen: DeviceSegment?
    @ObservationIgnored private let source: ExploreSource
    /// Goes up when the user wants to see something else.
    @ObservationIgnored private var wish = 0
    @ObservationIgnored private var askedAt: ContinuousClock.Instant?
    public private(set) var isAsking = false

    init(source: ExploreSource) {
        self.source = source
        list = ListScreen(.devices, text: ExploreQuery(.devices).text, source: source)
        let srql = source.srql
        counts = Part(time: source.time) { () async throws(APIError) in
            func rows(_ query: PartQuery) async throws(APIError) -> [SRQLRow] {
                try await srql.query(query.text, limit: query.limit).rows
            }
            let groups = try await rows(.devicesBySiteAndState)
            let all = DeviceTally.isCut(groups) ? DeviceCounts(try await rows(.devicesByAvailability)) : nil
            return DeviceTally(groups, all: all)
        }
        list.onAsk = { [weak self] in self?.ask() }
    }

    /// Without a search and without a filter.
    public var isOverview: Bool { list.query == ExploreQuery(.devices) }

    /// Nil before the first answer, when the devices could never be counted, and with a search or a filter.
    public var tally: DeviceTally? { isOverview ? counts.value : nil }

    public var segment: DeviceSegment { tally?.segment(chosen, at: site) ?? .all }

    public func open(_ segment: DeviceSegment) {
        chosen = segment
        openRows()
    }

    /// Nil for all sites.
    public func choose(site: String?) {
        self.site = site
        chosen = nil
        openRows()
    }

    /// Nil for a query of the user, whose order says something else.
    public func groups(_ context: RowContext) -> [DeviceGroup]? {
        guard list.query != nil else { return nil }
        let results = list.rows.results
        return DeviceGroup.groups(
            ExploreList.devices.pages.rows(results.pages, context), isWhole: isOverview && !results.hasMore, segment,
            at: tally == nil ? nil : site, tally, context)
    }

    // MARK: Asking

    /// As `ListScreen.keepFresh`.
    public func keepFresh() async {
        list.load()
        await everySecond(source.time) {
            guard isOverview else { return list.rows.refreshIfDue() }
            guard !isAsking, let askedAt, source.time.now() >= askedAt + refreshPause(after: failure) else { return }
            // With more pages the user would lose their place.
            Task { await load(keepsPlace: list.rows.results.pages.count > 1) }
        }
    }

    private var failure: APIError? { counts.failure ?? list.rows.failure }

    /// Asks for the counts and for the list again.
    public func refresh() async { if isOverview { await load(keepsPlace: false) } else { await list.rows.refresh() } }

    public func retry() async { if isOverview { await refresh() } else { await list.rows.retry() } }

    /// The search or a filter is another one.
    private func ask() {
        wish += 1
        guard isOverview else {
            let (rows, text) = (list.rows, list.text)
            Task { await rows.open(text, pageSize: list.list.pageSize) }
            return
        }
        if counts.isAsked { openRows() } else { Task { await load(keepsPlace: false) } }
    }

    /// The counts come first, because they say which list there is.
    private func load(keepsPlace: Bool) async {
        askedAt = source.time.now()
        isAsking = true
        defer {
            isAsking = false
            if failure == nil { goodAt = source.now() }
        }
        let (wish, shown) = (wish, text)
        // The counts did not come the last time, and need not now.
        let isListed = counts.isAsked && tally == nil
        async let listed: Void = isListed && !keepsPlace ? list.rows.refresh() : ()
        if counts.isAsked { await counts.refresh() } else { _ = await counts.loaded() }
        guard wish == self.wish else { return }
        if text != shown || text != list.rows.text { return await openText() }
        if !keepsPlace, !isListed { await list.rows.refresh() }
        await listed
    }

    private func openRows() {
        wish += 1
        Task { await openText() }
    }

    private var text: String { PartQuery.devices(segment, at: tally == nil ? nil : site) }

    private func openText() async { await list.rows.open(text, pageSize: list.list.pageSize) }
}
