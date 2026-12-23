import Foundation
import ServiceRadarDashboards
import ServiceRadarDrawing

/// What a line of a list says about an alert below its title.
extension Alert {
    /// For how long it is there, as in "17 min".
    public func age(at now: Date) -> String? { raisedAt.map { lengthText(from: $0, to: now) } }

    /// "Limit 85%, not acknowledged". `me` is the email of the user.
    public func stateText(me: String?, _ context: RowContext) -> String {
        let owner = owner(me: me, context).dropLast()
        guard let limit = limitText else { return String(owner) }
        // A name keeps its first letter.
        let isName = status == .acknowledged && acknowledgedBy != nil && acknowledgedBy != me
        return "\(limit), \(isName ? String(owner) : owner.prefix(1).lowercased() + owner.dropFirst())"
    }

    /// In a list whose groups say who has it.
    public func lineText(me: String?, _ context: RowContext) -> String {
        if let end = snoozedUntil(now: context.now) { return "Until \(context.moment(end))" }
        let about = limitText ?? summary
        guard status == .acknowledged, !isOwned(by: me), let person = acknowledgedBy else {
            return about ?? severityWord
        }
        return [shortPerson(person), about].compactMap(\.self).joined(separator: ", ")
    }

    /// "Resolved after 18 min"
    public var endText: String {
        guard let raisedAt, let resolvedAt else { return "Resolved" }
        return "Resolved after \(lengthText(from: raisedAt, to: resolvedAt))"
    }

    /// Without the server of an email address, which is the same for most.
    private func shortPerson(_ name: String) -> String { name.split(separator: "@").first.map(String.init) ?? name }

    /// Nil for a value without a unit, which says nothing in a list.
    private var limitText: String? {
        guard metric != nil, isPercent else { return nil }
        return limit.map { "Limit \(metricText($0.value))" }
    }
}

extension InstallationState {
    /// The open alerts without the snoozed ones, the most severe first.
    public func openAlerts(at now: Date) -> [Alert] { (open?.alerts ?? []).filter { !$0.isSnoozed(at: now) } }
}
