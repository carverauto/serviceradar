import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing

/// A button of the state field.
public enum HomeButton: Hashable, Sendable {
    /// `isAll` when nothing else waits for somebody.
    case acknowledge([AlertLink], isAll: Bool)
    case open(AlertLink)
    case openDevice(id: String, name: String)
    case resolve(AlertLink)
    case openAlerts
    case tryAgain
    /// After the first devices were added.
    case checkAgain

    public var title: String {
        switch self {
        case .acknowledge(let alerts, let isAll):
            switch (alerts.count, isAll) {
            case (1, true): "Acknowledge"
            case (1, false): "Acknowledge 1 alert"
            case (let count, true): "Acknowledge all \(count)"
            case (let count, false): "Acknowledge these \(count)"
            }
        case .open, .openDevice: "Open"
        case .resolve: "Resolve"
        case .openAlerts: "Open alerts"
        case .tryAgain: "Try again"
        case .checkAgain: "Check again"
        }
    }
}

/// An alert that can be opened or changed.
public struct AlertLink: Hashable, Sendable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    /// Nil when the server did not say its ID.
    public init?(_ alert: Alert) {
        guard let id = alert.id else { return nil }
        self.init(id: id, title: alert.title)
    }
}

/// The sentence at the top of Home.
public struct HomeField: Equatable, Sendable {
    public enum Situation: String, Sendable {
        case critical
        /// Critical, but somebody has it.
        case acknowledged
        case fault
        /// Nothing is known to be wrong, but not all is known.
        case unknown
        case calm
        /// The last state that is known. It is never red or green.
        case old
        case loading
        case empty
        /// The user sees neither devices nor alerts.
        case cameras
    }

    public let situation: Situation
    public var title: String?
    public var detail: String?
    public var buttons: [HomeButton] = []

    /// `name` is where the first devices are added. `cameras` is for a user who sees nothing else.
    public init(
        _ state: InstallationState, name: String, cameras: (rows: [ExploreRow], hasMore: Bool)? = nil,
        _ context: RowContext
    ) {
        let lost = state.failure.map { $0 == .offline ? "No connection" : "No answer" }
        if !state.access.hasDevices, !state.access.hasAlerts {
            self.init(.cameras, cameras.flatMap { camerasTitle($0.rows, hasMore: $0.hasMore) })
        } else if let home = state.home {
            let words = StateSentence(state, home, context)
            if state.isHomeOld(at: context.now) {
                // As it was then, also for what is counted from now.
                let then = StateSentence(state, home, RowContext(formats: context.formats, now: home.at)).past()
                let (time, end) = (context.point(home.at), context.point(state.answeredAt ?? home.at))
                if let lost {
                    self.init(
                        .old, "\(lost) since \(end)", time == end ? "\(then)." : "At \(time): \(then).", [.tryAgain])
                } else {
                    self.init(.old, then, "At \(time). Checking the state now.")
                }
            } else if home.devices?.all == 0, state.open?.alerts.isEmpty != false {
                self.init(
                    .empty, "No devices yet", "Open \(name) on a computer to add the first ones.", [.checkAgain])
            } else {
                self = words.field()
            }
        } else if let lost {
            self.init(.old, lost, nil, [.tryAgain])
        } else {
            self.init(.loading)
        }
    }

    fileprivate init(
        _ situation: Situation, _ title: String? = nil, _ detail: String? = nil, _ buttons: [HomeButton] = []
    ) {
        self.situation = situation
        self.title = title
        self.detail = detail
        self.buttons = buttons
    }
}

/// The state in words.
private struct StateSentence {
    /// Of the devices that stopped first.
    private static let mostNames = 2

    private let state: InstallationState
    private let home: HomeRound
    private let context: RowContext
    private let scene: Scene
    /// Without the snoozed ones.
    private let open: [Alert]

    init(_ state: InstallationState, _ home: HomeRound, _ context: RowContext) {
        self.state = state
        self.home = home
        self.context = context
        scene = Scene(state, home, now: context.now)
        open = (state.open?.alerts ?? []).filter { !$0.isSnoozed(at: context.now) }
    }

    private var formats: Formats { context.formats }
    private var now: Date { context.now }

    func field() -> HomeField {
        if !scene.alerts.isEmpty { return critical() }
        if isCountMissing { return uncounted() }
        if scene.offline > 0 { return fault() }
        return state.open?.alerts.isEmpty == false ? openAlerts() : calm()
    }

    /// The user may see the devices, but the server did not count them.
    private var isCountMissing: Bool { state.access.hasDevices && home.devices == nil }
    private static let uncountedTitle = "The devices could not be counted"

    /// "12 devices were offline at Porto", without an end.
    func past() -> String {
        if scene.speaksForItself, let oldest { return oldest.title }
        if scene.offline > 0 { return outageTitle(wasOrWere(scene.offline)) }
        if isCountMissing { return Self.uncountedTitle }
        if let unknown = home.devices?.unknown, unknown > 0 {
            return "\(counted(unknown, "device", formats)) \(wasOrWere(unknown)) unknown"
        }
        return home.devices != nil ? "No device was offline" : "No alert was critical"
    }

    private var oldest: Alert? {
        scene.alerts.min { ($0.raisedAt ?? .distantFuture) < ($1.raisedAt ?? .distantFuture) }
    }

    // MARK: Critical

    private func critical() -> HomeField {
        let alerts = scene.alerts
        // The other critical alerts are not here yet.
        let isListCut = !scene.isOwned && state.open?.hasMoreCritical == true
        let single = alerts.count == 1 && !isListCut ? AlertLink(alerts[0]) : nil
        let title = scene.speaksForItself ? oldest?.title : outageTitle(isOrAre(scene.offline))
        let open: HomeButton = single.map { .open($0) } ?? .openAlerts
        var buttons = [open]
        if state.access.canChangeAlerts {
            let waiting = alerts.filter { $0.waits(at: now) }.compactMap(AlertLink.init)
            if !waiting.isEmpty {
                buttons.insert(.acknowledge(waiting, isAll: !isListCut), at: 0)
            } else if let single {
                buttons.append(.resolve(single))
            }
        }
        let who = scene.isOwned ? owners(alerts) : waiting(isListCut)
        return HomeField(
            scene.isOwned ? .acknowledged : .critical, title,
            sentences(isListCut ? nil : start(), siteSize(), who), buttons)
    }

    /// How many alerts nobody has.
    private func waiting(_ isListCut: Bool) -> String {
        let count = scene.alerts.count { $0.waits(at: now) }
        if isListCut {
            return count == 0
                ? "More critical alerts are not acknowledged."
                : "More than \(counted(count, "critical alert", formats)) \(isOrAre(count)) not acknowledged."
        }
        if count == 1 { return "Not acknowledged." }
        // All that is offline has no common start then.
        let first = scene.isCut && !scene.speaksForItself ? oldest?.raisedAt : nil
        let from = first.map { ", the first from \(context.point($0))" } ?? ""
        return "\(formats.count(count)) critical alerts are not acknowledged\(from)."
    }

    private func start() -> String? {
        if scene.speaksForItself { return oldest?.raisedAt.map { "For \(lengthText(from: $0, to: now))." } }
        if scene.sites.count > 1 {
            let first = scene.sites.compactMap { site in scene.since(at: site).map { (site, $0) } }.min { $0.1 < $1.1 }
            return first.map { "First \($0), at \(context.point($1))." }
        }
        guard !scene.isCut, let since = scene.since else { return nil }
        if scene.sites.isEmpty, scene.offline > 1 {
            let names = scene.first.map(\.name)
            let who = names.count <= Self.mostNames ? listText(names) : counted(names.count, "device", formats)
            return "\(who) stopped first, at \(context.point(since))."
        }
        let length = lengthText(from: since, to: now)
        return isToday(since) ? "Since \(formats.time(since)), for \(length)." : "For \(length)."
    }

    /// Only where so much is offline that the whole matters.
    private func siteSize() -> String? {
        guard scene.sites.count == 1, let size = scene.outage.sizes[scene.sites[0]], let devices = home.devices,
            scene.offline > InstallationState.mostDevices
        else { return nil }
        return "The site has \(formats.count(size)) of your \(formats.count(devices.all)) devices."
    }

    private func owners(_ alerts: [Alert]) -> String {
        if alerts.count == 1 { return alerts[0].owner(me: state.access.email, context) }
        if alerts.allSatisfy({ $0.isOwned(by: state.access.email) }) {
            return "You acknowledged \(alerts.count) alerts."
        }
        let isAll = alerts.allSatisfy { $0.status == .acknowledged }
        return "\(alerts.count) alerts are acknowledged\(isAll ? "" : " or snoozed")."
    }

    // MARK: Fault and calm

    private func fault() -> HomeField {
        let device = scene.offline == 1 && scene.recent.count == 1 ? scene.recent[0] : nil
        let uids = Set(scene.recent.map(\.uid))
        let alerts = open.filter { $0.deviceUID.map(uids.contains) ?? false }
        let single = alerts.count == 1 ? AlertLink(alerts[0]) : nil
        let since = scene.since.map {
            isToday($0) ? "Since \(formats.time($0))." : "For \(lengthText(from: $0, to: now))."
        }
        let buttons: [HomeButton]
        if let single {
            buttons = answers(single, alerts[0])
        } else if !open.isEmpty {
            buttons = [.openAlerts]
        } else {
            buttons = device.map { [.openDevice(id: $0.uid, name: $0.name)] } ?? []
        }
        return HomeField(
            .fault, outageTitle(isOrAre(scene.offline)), sentences(since, online(), missingAlerts), buttons)
    }

    private func openAlerts() -> HomeField {
        let all = state.open?.alerts ?? []
        let waiting = all.filter { $0.waits(at: now) }
        let buttons: [HomeButton]
        if state.open?.hasMore == false, all.count == 1, let alert = AlertLink(all[0]) {
            buttons = answers(alert, all[0])
        } else if state.open?.hasMore == false, waiting.count == 1, let alert = AlertLink(waiting[0]),
            state.access.canChangeAlerts
        {
            buttons = [.acknowledge([alert], isAll: false), .openAlerts]
        } else {
            buttons = [.openAlerts]
        }
        return HomeField(
            .fault, home.devices == nil ? capitalized(openWords) : "No device is offline, \(openWords)",
            sentences(unknown, missingDevices), buttons)
    }

    /// "2 warnings are open"
    private var openWords: String {
        let all = state.open?.alerts ?? []
        if open.isEmpty { return "\(counted(all.count, "alert", formats)) \(isOrAre(all.count)) snoozed" }
        if state.open?.hasMore == true { return "more than \(open.count) alerts are open" }
        let noun = open.allSatisfy { $0.level == .warning } ? "warning" : "alert"
        return "\(counted(open.count, noun, formats)) \(isOrAre(open.count)) open"
    }

    /// For the only alert that the sentence is about.
    private func answers(_ link: AlertLink, _ alert: Alert) -> [HomeButton] {
        let waits = alert.waits(at: now) && state.access.canChangeAlerts
        return (waits ? [.acknowledge([link], isAll: true)] : []) + [.open(link)]
    }

    private func uncounted() -> HomeField {
        let hasAlerts = state.open?.alerts.isEmpty == false
        let alerts = hasAlerts ? "\(capitalized(openWords))." : missingAlerts ?? "No open alerts."
        return HomeField(.unknown, Self.uncountedTitle, alerts, hasAlerts ? [.openAlerts] : [])
    }

    private func calm() -> HomeField {
        let alerts = state.access.hasAlerts && home.devices != nil ? "No open alerts." : missingAlerts
        guard let devices = home.devices else {
            return HomeField(.unknown, "No alert is open", sentences(alerts, missingDevices))
        }
        if devices.unknown > 0 {
            let online =
                devices.online == 0
                ? "No device is online."
                : "\(counted(devices.online, "device", formats)) \(isOrAre(devices.online)) online, none is offline."
            return HomeField(
                .unknown, "\(counted(devices.unknown, "device", formats)) \(isOrAre(devices.unknown)) unknown",
                sentences(online, alerts))
        }
        let title =
            devices.all == 1 ? "The device is online" : "All \(formats.count(devices.all)) devices are online"
        return HomeField(state.access.hasAlerts ? .calm : .unknown, title, alerts)
    }

    // MARK: Parts

    private func outageTitle(_ verb: String) -> String {
        let sites = scene.places
        let place = sites.isEmpty ? "" : sites.count == 1 ? " at \(sites[0])" : " at \(sites.count) sites"
        let name = scene.offline == 1 && scene.recent.count == 1 ? scene.recent[0].name : nil
        return "\(name ?? counted(scene.offline, "device", formats)) \(verb) offline\(place)"
    }

    private func online() -> String? {
        home.devices.map { devices in
            let known =
                devices.online == 0
                ? "No device is online"
                : "\(counted(devices.online, "device", formats)) \(isOrAre(devices.online)) online"
            return known + (devices.unknown > 0 ? ", \(formats.count(devices.unknown)) unknown." : ".")
        }
    }

    /// Said only when not every device answers, because the title says the rest.
    private var unknown: String? { (home.devices?.unknown ?? 0) > 0 ? online() : nil }
    private var missingAlerts: String? { state.access.hasAlerts ? nil : "Your role does not show alerts." }
    private var missingDevices: String? { home.devices == nil ? "Your role does not show devices." : nil }

    private func isToday(_ at: Date) -> Bool { now.timeIntervalSince(at) < 86400 }
}

extension Alert {
    func isOwned(by person: String?) -> Bool {
        status == .acknowledged && acknowledgedBy != nil && acknowledgedBy == person
    }

    /// Who has it: "You acknowledged it at 12:00." or "Not acknowledged."
    func owner(me: String?, _ context: RowContext) -> String {
        if let end = snoozedUntil(now: context.now) { return "Snoozed until \(context.moment(end))." }
        guard status == .acknowledged else { return "Not acknowledged." }
        let at = acknowledgedAt.map { " at \(context.moment($0))" } ?? ""
        guard let by = acknowledgedBy else { return "Acknowledged\(at)." }
        return "\(by == me ? "You" : by) acknowledged it\(at)."
    }
}
