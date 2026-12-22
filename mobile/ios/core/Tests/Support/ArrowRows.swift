import ServiceRadarCore

extension ArrowTable {
    /// Every value of the table, by row and then in the order of the columns.
    func values() -> [[JSONValue]] {
        let columns = columnNames.map { self[$0]! }
        return (0..<rowCount).map { row in
            columns.map { column in
                switch column {
                case .boolean(let values): values[row].map(JSONValue.bool) ?? .null
                case .integer(let values): values[row].map(JSONValue.integer) ?? .null
                case .number(let values): values[row].map(JSONValue.number) ?? .null
                case .text(let values): values[row].map(JSONValue.string) ?? .null
                }
            }
        }
    }
}
