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
    /// The user wants to see more than the first sites.
    public var showsAllSites = false

    let counts: Part<DeviceTally>
    /// When both the counts and the list came the last time.
    private(set) var goodAt: Date?
    /// It stays while the app runs.
    private var choice = DeviceChoice()
    /// The server has said how many devices there are, or why not.
    private var isCounted = false
    /// The user may not see devices, and each list would say the same. It is the last answer to the counts that says so.
    private var isRefused = false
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

    /// Nil for all sites.
    public var site: String? { choice.site }

    public var segment: DeviceSegment { choice.shown(tally) }

    /// What the user can choose from, with the numbers that are known. Empty when there is nothing to choose from.
    public func segments(_ formats: Formats) -> [(value: DeviceSegment, title: String)] {
        guard isOverview, isCounted, !isRefused, tally?.counts.all != 0, !hasNoDevices else { return [] }
        return DeviceSegment.allCases.map { ($0, $0.title(tally?.count($0, at: site), formats)) }
    }

    /// The server answered that there is no device. Without counts only the list of all devices can say so.
    var hasNoDevices: Bool {
        let results = list.rows.results
        guard isOverview, results.pages.allSatisfy(\.rows.isEmpty) else { return false }
        if let tally { return tally.counts.all == 0 }
        return segment == .all && site == nil && !results.pages.isEmpty && !results.hasMore
    }

    public func open(_ segment: DeviceSegment) {
        choice.segment = segment
        openRows()
    }

    /// Nil for all sites. The segment stays.
    public func choose(site: String?) {
        choice.site = site
        openRows()
    }

    /// Nil for a query of the user, whose order says something else.
    public func groups(_ context: RowContext) -> [DeviceGroup]? {
        guard list.query != nil else { return nil }
        let results = list.rows.results
        let rows = ExploreList.devices.pages.rows(results.pages, context)
        guard isOverview else { return DeviceGroup.byState(rows, context) }
        return DeviceGroup.of(segment, rows, isWhole: !results.hasMore, at: site, context)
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
        let (wish, before) = (wish, counts.value)
        // The counts did not come the last time, and need not now.
        let isListed = isCounted && tally == nil
        async let listed: Void = isListed && !keepsPlace ? list.rows.refresh() : ()
        if counts.isAsked { await counts.refresh() } else { _ = await counts.loaded() }
        choice = choice.after(before, counts.value)
        isCounted = true
        isRefused = counts.value == nil && counts.failure == .forbidden
        guard isOverview else { return }
        if text != list.rows.text { return await openText() }
        guard wish == self.wish else { return }
        if !keepsPlace, !isListed { await list.rows.refresh() }
        await listed
    }

    private func openRows() {
        wish += 1
        Task { await openText() }
    }

    /// The query of the rows.
    public var text: String { isOverview ? PartQuery.devices(segment, at: site) : list.text }

    private func openText() async { await list.rows.open(text, pageSize: list.list.pageSize) }
}
