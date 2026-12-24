import ServiceRadarCore

extension ArrowTable {
    /// Every value of the table, by row and then in the order of the columns.
    func values() -> [[JSONValue]] {
        (0..<rowCount).map { row in columnNames.map { value($0, row) } }
    }
}
