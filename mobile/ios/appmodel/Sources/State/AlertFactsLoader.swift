import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

extension ExploreSource {
    /// Asks for what the page of an alert shows around it. A part that fails is left out, and the first failure is
    /// given back. `show` gets the facts as they come.
    func facts(
        of alert: Alert, _ access: ExploreAccess, show: (AlertFacts) -> Void
    ) async -> APIError? {
        let now = now()
        let time = AlertTime(raised: alert.raisedAt ?? now, resolved: alert.resolvedAt, now: now)
        var facts = AlertFacts(time: time, uid: alert.deviceUID)
        var failure: APIError?
        func rows(_ answer: Result<SRQLResult?, APIError>) -> SRQLResult? {
            switch answer {
            case .success(let result): return result
            case .failure(let error):
                failure = failure ?? error
                return nil
            }
        }
        defer { show(facts) }
        guard let uid = alert.deviceUID else { return nil }

        async let replies = answer(.replyTimes(of: uid, in: time), if: access.canSee(.metrics))
        async let metric = answer(
            alert.metric.map { .metric($0, of: uid, in: time) }.flatMap { access.canSee(.metrics) ? $0 : nil })
        facts.device = rows(await answer(.device(uid), if: access.canSee(.devices)))?.rows.first
            .flatMap(DeviceState.init)
        show(facts)

        // What is offline there now is not part of an alert that is over.
        if alert.isUnresolved, let site = facts.device?.site {
            facts.site = rows(await answer(.devicesByAvailability(at: site))).map { DeviceCounts($0.rows) }
            if (facts.site?.offline ?? 0) > 0 {
                facts.offline =
                    rows(await answer(.offlineDevices(at: [site])))?.rows.compactMap(DeviceState.init) ?? []
            }
        }
        let (uids, uidsOfLogs) = (facts.uids, facts.uidsOfLogs)
        async let alerts = answer(.openAlerts(ofAny: uids), if: access.canSee(.alerts))
        async let logs = answer(.logs(ofAny: uidsOfLogs, in: time), if: access.canSee(.logs))
        // The oldest points come first, so an answer that goes on lacks the newest ones.
        func points(_ answer: SRQLResult?) -> [SRQLRow] { answer?.next == nil ? answer?.rows ?? [] : [] }
        facts.replies = AlertFacts.replies(points(rows(await replies)))
        facts.metric = AlertFacts.values(points(rows(await metric)))
        facts.alerts = rows(await alerts)?.rows.map(Alert.init) ?? []
        let lines = rows(await logs)
        facts.logs = lines?.rows.compactMap(LogLine.init) ?? []
        facts.hasMoreLogs = lines?.next != nil
        return failure
    }
}
