extension ArrowTable: MapRows {
    public var count: Int { rowCount }

    public func value(_ field: String, _ row: Int) -> JSONValue {
        switch self[field] {
        case .boolean(let values)?: values[row].map(JSONValue.bool) ?? .null
        case .integer(let values)?: values[row].map(JSONValue.integer) ?? .null
        case .number(let values)?: values[row].map(JSONValue.number) ?? .null
        case .text(let values)?: values[row].map(JSONValue.string) ?? .null
        case nil: .null
        }
    }
}
