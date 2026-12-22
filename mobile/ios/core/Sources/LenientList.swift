/// A JSON list without its malformed entries. One bad entry must not cost the user the rest.
@propertyWrapper
public struct LenientList<Element: Decodable>: Decodable {
    public let wrappedValue: [Element]

    public init(from decoder: any Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode([Entry].self).compactMap(\.value)
    }

    private struct Entry: Decodable {
        let value: Element?

        init(from decoder: any Decoder) {
            value = try? Element(from: decoder)
        }
    }
}

extension LenientList: Equatable where Element: Equatable {}
extension LenientList: Sendable where Element: Sendable {}
