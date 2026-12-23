import ServiceRadarDashboards

/// What the chips and the search field of a list say. `text` is the same as a query.
public struct ExploreQuery: Equatable, Sendable {
    /// Narrows a list to what a link was about. The rows have one of the values.
    public struct Scope: Hashable, Sendable {
        let key: String
        let values: [String]

        init(_ key: String, _ values: [String]) {
            self.key = key
            self.values = values
        }

        public var label: String { "\(key == "trace_id" ? "Trace" : "Device"): \(values.first ?? "")" }

        var token: String {
            let quoted = values.map(SRQLText.quoted)
            return "\(key):" + (quoted.count == 1 ? quoted[0] : "(\(quoted.joined(separator: ",")))")
        }
    }

    public let list: ExploreList
    public var scope: Scope?
    /// The title of the choice by the title of its group. A group without a choice is missing.
    public private(set) var choices: [String: String]
    /// Empty for no search.
    public private(set) var search = ""
    /// Nil when the list has no time range.
    public private(set) var time: TimeRange?

    /// What the list starts with.
    public init(_ list: ExploreList, scope: Scope? = nil) {
        self.list = list
        self.scope = scope
        choices = list.defaultChoices
        time = list.defaultTime
    }

    /// Nil takes the filter of the group away. Does nothing for a choice the list does not have.
    public mutating func choose(_ choice: String?, in group: String) {
        guard let group = list.groups.first(where: { $0.title == group }) else { return }
        let choice = choice == group.none ? nil : choice
        guard choice == nil || group.choices.contains(where: { $0.title == choice }) else { return }
        choices[group.title] = choice
    }

    /// Does nothing for a list without a time range.
    public mutating func setTime(_ range: TimeRange) {
        if time != nil { time = range }
    }

    /// Returns whether the list can be searched for the text. If not, the search stays as it was.
    @discardableResult
    public mutating func setSearch(_ text: String) -> Bool {
        let next = list.normalized(text)
        guard next.isEmpty || list.searchToken(next) != nil else { return false }
        search = next
        return true
    }

    public var text: String {
        let chosen = list.groups.compactMap { group in group.choices.first { $0.title == choices[group.title] } }
        var tokens = ["in:\(list.entity)"]
        if let scope { tokens.append(scope.token) }
        tokens += chosen.filter { !$0.isOrder }.flatMap(\.tokens)
        if let token = list.searchToken(search) { tokens.append(token) }
        if let time { tokens.append("time:\(time.rawValue)") }
        tokens += chosen.first(where: \.isOrder)?.tokens ?? [list.sort]
        return tokens.joined(separator: " ")
    }

    /// Nil when the chips cannot say the same as the text, whose order does not matter.
    public static func read(_ list: ExploreList, _ text: String) -> Self? {
        var rest = SRQLText.tokens(text)
        /// Takes all of the tokens or none.
        func take(_ tokens: [String]) -> Bool {
            var left = rest
            for token in tokens {
                guard let index = left.firstIndex(of: token) else { return false }
                left.remove(at: index)
            }
            rest = left
            return true
        }

        var query = Self(list)
        guard take(["in:\(list.entity)"]) else { return nil }
        for group in list.groups {
            query.choices[group.title] = group.choices.first { take($0.tokens) }?.title
        }
        let isOrdered = list.groups.contains { group in
            group.choices.contains { $0.isOrder && $0.title == query.choices[group.title] }
        }
        guard isOrdered || take([list.sort]) else { return nil }
        if query.time != nil {
            guard let time = TimeRange.allCases.first(where: { take(["time:\($0.rawValue)"]) }) else { return nil }
            query.time = time
        }
        for token in rest {
            if query.scope == nil, let scope = Scope(token, in: list) {
                query.scope = scope
            } else if query.search.isEmpty, let search = list.searchText(of: token) {
                query.search = search
            } else {
                return nil
            }
        }
        return query
    }
}

extension ExploreQuery.Scope {
    /// Nil when the list has no such scope, or would write it in another way.
    fileprivate init?(_ token: String, in list: ExploreList) {
        guard let key = SRQLText.key(token), list.scopes.contains(key), let values = SRQLText.values(token) else {
            return nil
        }
        self.init(key, values)
        guard !values.isEmpty, self.token == token else { return nil }
    }

    /// Nil for a list that has nothing of a single device. `names` are its other names.
    static func device(_ uid: String, names: [String], in list: ExploreList) -> Self? {
        switch list {
        case .events:
            Self("device_uid", ([uid] + names).reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
        case .alerts: Self("device_uid", [uid])
        case .logs, .flows: Self("device_id", [uid])
        case .devices, .traces, .metrics: nil
        }
    }

    /// The logs of a trace.
    public static func trace(_ id: String) -> Self { Self("trace_id", [id]) }
}
