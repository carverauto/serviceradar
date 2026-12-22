/// Reads and writes the text of a query by the rules of the server's parser.
///
/// Works on scalars, because a quote with an accent after it is one `Character` and still a quote.
public enum SRQLText {
    /// The parts between white space that is outside of quotes and brackets.
    public static func tokens(_ text: String) -> [String] { split(text) { $0.properties.isWhitespace } }

    /// A value from a user or a row, so that it cannot be read as anything else.
    public static func quoted(_ value: String) -> String {
        var text = String.UnicodeScalarView("\"".unicodeScalars)
        for scalar in value.unicodeScalars {
            if scalar == "\\" || scalar == "\"" { text.append("\\") }
            text.append(scalar)
        }
        text.append("\"")
        return String(text)
    }

    /// The part before the first colon, in lower case. Nil when there is no colon.
    public static func key(_ token: String) -> String? {
        let scalars = token.unicodeScalars
        guard let colon = scalars.firstIndex(of: ":") else { return nil }
        return String(scalars[..<colon]).lowercased()
    }

    /// The part after the first colon, without its quotes. Nil when there is no colon.
    public static func value(_ token: String) -> String? { rawValue(token).map(unquoted) }

    /// The values of a token like `key:("a","b")`, or the one of `key:"a"`.
    static func values(_ token: String) -> [String]? {
        guard let raw = rawValue(token)?.unicodeScalars else { return nil }
        guard raw.first == "(", raw.last == ")" else { return [unquoted(String(raw))] }
        return split(String(raw.dropFirst().dropLast())) { $0 == "," }.map(unquoted)
    }

    /// The name of what the query searches, in lower case. Nil when it says none.
    public static func entity(_ text: String) -> String? { last("in", in: text)?.lowercased() }

    public static func searchesSomething(_ text: String) -> Bool { entity(text)?.isEmpty == false }

    /// How many rows the query itself asks for.
    public static func limit(_ text: String) -> Int? {
        guard let value = last("limit", in: text), !value.isEmpty, value.allSatisfy({ ("0"..."9").contains($0) })
        else { return nil }
        let limit = Int(value) ?? .max
        return limit > 0 ? limit : nil
    }

    /// Whether the query answers with something else than the rows it searches.
    static func isSummary(_ text: String) -> Bool { has(["stats", "rollup_stats"], in: text) || hasBuckets(text) }

    static func hasBuckets(_ text: String) -> Bool { has(["bucket", "downsample"], in: text) }

    private static func has(_ keys: Set<String>, in text: String) -> Bool {
        tokens(text).contains { key($0).map(keys.contains) ?? false }
    }

    /// The server lets the last one count.
    private static func last(_ key: String, in text: String) -> String? {
        tokens(text).last { self.key($0) == key }.flatMap(value)
    }

    private static func rawValue(_ token: String) -> String? {
        let scalars = token.unicodeScalars
        return scalars.firstIndex(of: ":").map { String(scalars[scalars.index(after: $0)...]) }
    }

    private static func unquoted(_ text: String) -> String {
        guard let quote = text.unicodeScalars.first, quote == "\"" || quote == "'" else { return text }
        var value = String.UnicodeScalarView()
        var isEscaped = false
        var rest = text.unicodeScalars.dropFirst()
        while let scalar = rest.popFirst() {
            if !isEscaped, scalar == quote { return rest.isEmpty ? String(value) : text }
            isEscaped = !isEscaped && scalar == "\\"
            if !isEscaped { value.append(scalar) }
        }
        return text
    }

    private static func split(_ text: String, at isSeparator: (Unicode.Scalar) -> Bool) -> [String] {
        var parts: [String.UnicodeScalarView] = [.init()]
        var quote: Unicode.Scalar?
        var isEscaped = false
        var depth = 0
        for scalar in text.unicodeScalars {
            if quote == nil, depth == 0, isSeparator(scalar) {
                parts.append(.init())
                continue
            }
            parts[parts.count - 1].append(scalar)
            if isEscaped {
                isEscaped = false
            } else if let open = quote {
                if scalar == "\\" { isEscaped = true } else if scalar == open { quote = nil }
            } else {
                switch scalar {
                case "\"", "'", "`": quote = scalar
                case "(", "[": depth += 1
                case ")", "]": depth = max(depth - 1, 0)
                default: break
                }
            }
        }
        return parts.filter { !$0.isEmpty }.map { String($0) }
    }
}
