import Foundation
import ServiceRadarCore

/// A map, and the same rows as a list for those who cannot see or use it.
public struct MapView: Equatable, Sendable {
    /// Nil shows all rows.
    public let camera: MapCamera?
    /// From the lowest to the uppermost. Also those without rows, so that the style stays the same.
    public let layers: [Layer]

    /// What a screen reader says in place of the map.
    public var description: String {
        "Map. " + layers.map { "\($0.title): \($0.count) \($0.count == 1 ? "row" : "rows")." }.joined(separator: " ")
    }

    /// The layers for a list: first those with details, and of these the uppermost, which matters most.
    public var listed: [Layer] {
        let layers = layers.reversed()
        return layers.filter { $0.drawn.layer.sheet != nil } + layers.filter { $0.drawn.layer.sheet == nil }
    }

    /// The layer with the `rows` that the user tapped, also when newer ones have arrived since. Nil when the layer is
    /// gone.
    public func layer(_ rows: MapLayerRows) -> Layer? {
        layers.first { $0.id == rows.layer.id }.map { Layer(drawn: rows, formats: $0.formats) }
    }
}

extension MapView {
    /// The rows of one layer in words. They are made one by one, because there can be many.
    public struct Layer: Equatable, Identifiable, Sendable {
        public let drawn: MapLayerRows
        fileprivate let formats: Formats

        public init(drawn: MapLayerRows, formats: Formats) {
            self.drawn = drawn
            self.formats = formats
        }

        public var id: String { drawn.layer.id }
        public var title: String { words(id) }
        public var count: Int { drawn.rows.count }

        /// The title and the fields that the author chose, and what gives the row its colour.
        public func row(_ index: Int) -> RowView {
            let fields = fields.map { RowView.Field(label: words($0), value: text($0, index)) }
            let detail = fields.prefix(RowView.detailColumns).map { "\($0.label): \($0.value)" }
            let name = titleField.flatMap { drawn.rows.text($0, index) } ?? ""
            let isBlank = name.allSatisfy(\.isWhitespace)
            var row = RowView(
                title: isBlank ? "\(title) \(index + 1)" : name,
                detail: detail.isEmpty ? nil : detail.joined(separator: ", "))
            row.fields = fields
            return row
        }

        /// Nil when the row leads nowhere.
        public func link(_ index: Int) -> MapLink? {
            guard let link = drawn.layer.sheet?.link, let id = drawn.rows.text(link.field, index) else { return nil }
            return MapLink(link.type, id)
        }

        private var titleField: String? { drawn.layer.sheet?.titleField ?? drawn.layer.textField }

        private var fields: [String] {
            let chosen = drawn.layer.sheet?.fields ?? []
            guard let color = drawn.layer.colorField, color != titleField, !chosen.contains(color) else {
                return chosen
            }
            // A colour alone says nothing to some users.
            return [color] + chosen
        }

        private func text(_ field: String, _ index: Int) -> String {
            switch drawn.rows.value(field, index) {
            case .bool(let value): value ? "Yes" : "No"
            case .string(let value) where !value.isEmpty: formats.dateTime(value)
            case .string: "-"
            default: drawn.rows.text(field, index) ?? "-"
            }
        }
    }
}

/// Where a row of a map leads.
public enum MapLink: Equatable, Sendable {
    case device(id: String)
    case alert(id: String)
    case dashboard(DashboardType, id: String)

    /// What the button says.
    public var label: String {
        switch self {
        case .device: "Open device"
        case .alert: "Open alert"
        case .dashboard: "Open dashboard"
        }
    }

    /// Nil when `id` is not an ID. The rows come from many sources, and a link must lead where it says.
    init?(_ type: MapLinkType, _ id: String) {
        guard isID(id) else { return nil }
        switch type {
        case .device: self = .device(id: id)
        case .alert: self = .alert(id: id)
        // Packages are known by a name, and all others by a number.
        case .dashboard:
            guard (try? Requests.segment(id)) != nil else { return nil }
            self = .dashboard(UUID(uuidString: id) == nil ? .package : .authored, id: id)
        }
    }
}

private func isID(_ text: String) -> Bool { text.wholeMatch(of: /[A-Za-z0-9_-][A-Za-z0-9._:@+,=-]*/) != nil }

/// The page of one thing in the web interface, such as "/devices/d1". Nil when `id` is not an ID.
public func webPagePath(_ directory: String, _ id: String) -> String? { isID(id) ? "\(directory)/\(id)" : nil }

extension MapData {
    func body(_ state: OpenDashboard.PanelState, _ formats: Formats) -> PanelView.Body {
        guard drawable.isEmpty else {
            let layers = drawable.compactMap { state.layers[$0.id] }
            return .map(MapView(camera: camera, layers: layers.map { .init(drawn: $0.drawn, formats: formats) }))
        }
        let newer = layers.compactMap(\.unsupported)
        return newer.isEmpty ? .message(noData) : .unsupported(newer.joined(separator: "\n"))
    }

    /// What is missing on the map, with the name of the layer when there are more. `describe` tells why a request
    /// failed.
    func notes(
        _ state: OpenDashboard.PanelState, _ formats: Formats, describe: (APIError) -> String
    ) -> [String] {
        let omitted =
            omittedLayers > 0 ? "Not all layers are shown, because a map can have at most \(Self.maximumLayers)." : nil
        guard !drawable.isEmpty else { return [omitted].compactMap(\.self) }
        let notes = layers.flatMap { layer -> [String] in
            guard case .drawable(let layer) = layer else { return [layer.unsupported].compactMap(\.self) }
            let prefix = layers.count > 1 ? "\(words(layer.id)): " : ""
            return state.layers[layer.id]?.notes(formats, describe: describe).map { prefix + $0 } ?? []
        }
        let isEmpty = drawable.allSatisfy { state.layers[$0.id]?.isKnownToBeEmpty == true }
        return notes + [omitted, isEmpty ? "There is nothing to show on this map." : nil].compactMap(\.self)
    }
}

extension MapData.Layer {
    fileprivate var unsupported: String? {
        guard case .unsupported(let id, let type) = self else { return nil }
        return "This app cannot show the map layer \"\(words(id))\" of the type \"\(type)\" yet."
    }
}

extension OpenDashboard.LayerState {
    /// Whether asking again can help.
    var canRetry: Bool { failure != nil || error?.code == .queryFailed }

    fileprivate var isKnownToBeEmpty: Bool {
        loadedAt != nil && error == nil && failure == nil && drawn.rows.count == 0 && unplaced == 0
    }

    fileprivate func notes(_ formats: Formats, describe: (APIError) -> String) -> [String] {
        let old = failure.map(describe).map { reason in
            loadedAt.map { "Data from \(formats.time($0)). \(reason)" } ?? reason
        }
        let missing: String? =
            switch unplaced {
            case ..<1: nil
            case 1: "1 row is not shown, because it has no position."
            default: "\(unplaced) rows are not shown, because they have no position."
            }
        let part = isTruncated ? "Not all rows are shown, because there are too many." : nil
        return [old, error?.message, part, missing].compactMap(\.self)
    }
}

/// The name of a field or a layer as people write it: "ap_count" is "Ap count".
private func words(_ name: String) -> String {
    let text = name.replacing("_", with: " ").replacing("-", with: " ").trimmingCharacters(in: .whitespaces)
    return text.prefix(1).uppercased() + text.dropFirst()
}
