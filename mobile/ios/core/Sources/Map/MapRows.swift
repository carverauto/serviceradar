/// The rows of one map layer. The Arrow reader's result needs only these two members.
public protocol MapRows: Sendable {
    var count: Int { get }

    /// A single value, never an array or object; `.null` when the value or the whole column is missing.
    func value(_ field: String, _ row: Int) -> JSONValue
}

extension MapRows {
    /// A finite number, or nil.
    func number(_ field: String, _ row: Int) -> Double? {
        switch value(field, row) {
        case .integer(let value): Double(value)
        case .number(let value) where value.isFinite: value
        default: nil
        }
    }

    /// The value as an author writes it in a colour map: `up`, `true`, `12`, `0.00015`. Nil when it is not finite.
    func text(_ field: String, _ row: Int) -> String? {
        switch value(field, row) {
        case .string(let value): value
        case .bool(let value): String(value)
        case .integer(let value): String(value)
        case .number(let value) where value.rounded() == value && abs(value) < 1e18: String(Int64(value))
        case .number(let value) where value.isFinite: withoutExponent(value)
        case .number, .null, .array, .object: nil
        }
    }
}

/// Swift writes an exponent for small and large numbers: `1.5e-05` instead of `0.000015`.
private func withoutExponent(_ value: Double) -> String {
    let parts = String(value).split(separator: "e")
    guard parts.count == 2, let exponent = Int(parts[1]) else { return String(value) }
    let sign = value < 0 ? "-" : ""
    let digits = parts[0].filter(\.isNumber)
    if exponent < 0 { return sign + "0." + String(repeating: "0", count: -exponent - 1) + digits }
    return sign + digits + String(repeating: "0", count: max(0, exponent + 1 - digits.count))
}
