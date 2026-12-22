import Foundation

private let scales: [(digits: Int, suffix: String)] = [(12, "T"), (9, "B"), (6, "M"), (3, "K")]

/// A number for an axis or a summary, such as "81.25" or "12.3K". The server formats all others.
public func numberText(_ value: Double) -> String {
    guard value != 0, value.isFinite else { return value == 0 ? "0" : "\(value)" }
    // Four digits count. All digits before the fifth are exact, so a half always goes up.
    let written = String(format: "%.20e", abs(value)).split(separator: "e")
    let digits = written[0].filter { $0 != "." }.prefix(5).compactMap(\.wholeNumberValue)
    var exponent = Int(written[1]) ?? 0
    var number = digits.prefix(4).reduce(0) { $0 * 10 + $1 } + (digits[4] >= 5 ? 1 : 0)
    if number == 10_000 { (number, exponent) = (1000, exponent + 1) }

    let sign = value < 0 ? "-" : ""
    if exponent < -6 || exponent >= 15 {
        return "\(sign)\(plain(number, exponent: 0))E\(exponent < 0 ? "-" : "+")\(abs(exponent))"
    }
    let scale = exponent < 4 ? nil : scales.first { exponent >= $0.digits }
    return sign + plain(number, exponent: exponent - (scale?.digits ?? 0)) + (scale?.suffix ?? "")
}

/// A number of bytes, such as "12.5 kB".
public func sizeText(_ bytes: Double) -> String {
    let units = ["bytes", "kB", "MB", "GB", "TB"]
    var (value, unit) = (bytes, 0)
    while abs(value) >= 1000, unit < units.count - 1 { (value, unit) = (value / 1000, unit + 1) }
    return "\(numberText(value)) \(units[unit])"
}

/// Writes a number of four digits whose first one counts `10^exponent`, without zeros at the end.
private func plain(_ number: Int, exponent: Int) -> String {
    let digits = exponent < 0 ? String(repeating: "0", count: -exponent) + "\(number)" : "\(number)"
    let wholeDigits = max(exponent, 0) + 1
    let whole = String(digits.prefix(wholeDigits))
    var fraction = String(digits.dropFirst(wholeDigits))
    while fraction.last == "0" { fraction.removeLast() }
    return fraction.isEmpty ? whole : "\(whole).\(fraction)"
}

/// A text with its unit, as in "12 Mbps" and "75%". Some servers send the unit in the text too.
public func withUnit(_ text: String, _ unit: String?) -> String {
    guard let unit, !unit.isEmpty else { return text }
    let ending = unit == "%" ? unit : " \(unit)"
    return text.hasSuffix(ending) ? text : text + ending
}

/// A value axis with round numbers. All values it was made for lie between its first and last tick.
struct ValueAxis {
    let ticks: [Double]

    private static let steps = 3.0
    /// Beyond these the arithmetic below would overflow.
    private static let largest = 1e300
    private static let smallest = 1e-300

    /// With `fromZero` the axis includes 0, which a filled area needs to be honest.
    init(_ values: [Double], fromZero: Bool) {
        let shown = (fromZero ? values + [0] : values).map { min(max($0, -Self.largest), Self.largest) }
        var low = shown.min() ?? 0
        var high = shown.max() ?? 0
        // One value, or values that a Double hardly tells apart.
        if high - low <= max(abs(low), abs(high)) * 1e-9 { (low, high) = (min(low, 0), max(high, 0)) }
        if high - low < Self.smallest { (low, high) = (0, 1) }

        let step = Self.roundStep((high - low) / Self.steps)
        let first = (low / step).rounded(.down)
        let count = Int((high / step).rounded(.up) - first)
        ticks = (0...count).map { (first + Double($0)) * step }
    }

    /// Where a value is, from 0 at the first tick to 1 at the last.
    func position(_ value: Double) -> Double {
        let (bottom, top) = (ticks[0], ticks[ticks.count - 1])
        return min(max((value - bottom) / (top - bottom), 0), 1)
    }

    private static func roundStep(_ least: Double) -> Double {
        let magnitude = pow(10, log10(least).rounded(.down))
        return [1, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= least } ?? 10 * magnitude
    }
}
