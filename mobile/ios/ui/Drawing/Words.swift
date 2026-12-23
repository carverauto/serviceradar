import Foundation

/// "17 min", "1 h 6 min" or "2 days 3 h". Seconds are left out, because the checks run once a minute at most.
public func durationText(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int(seconds / 60))
    let (hours, days) = (minutes / 60, minutes / 1440)
    if minutes == 0 { return "under 1 min" }
    if hours == 0 { return "\(minutes) min" }
    if days == 0 { return joined("\(hours) h", minutes % 60, "min") }
    return joined(days == 1 ? "1 day" : "\(days) days", hours % 24, "h")
}

private func joined(_ large: String, _ small: Int, _ unit: String) -> String {
    small == 0 ? large : "\(large) \(small) \(unit)"
}

/// "1 device" or "12 devices".
func devicesText(_ count: Int) -> String { count == 1 ? "1 device" : "\(count) devices" }

/// "a", "a and b" or "a, b and c".
public func listText(_ items: [String]) -> String {
    guard let last = items.last, items.count > 1 else { return items.first ?? "" }
    return items.dropLast().joined(separator: ", ") + " and " + last
}

/// Leaves out the middle of a long name: the site stands at its front and the number at its end.
public func shortened(_ name: String, to length: Int) -> String {
    guard name.count > length, length > 2 else { return name }
    let front = ((length - 1) * 9 + 19) / 20
    return "\(name.prefix(front))…\(name.suffix(length - 1 - front))"
}
