import Foundation
import ServiceRadarCore

extension OpenDashboard {
    public struct PanelState: Equatable, Sendable {
        /// The last answer for the current inputs.
        public internal(set) var result: PanelResult?
        /// Why the newest load failed. `result` is then from a load before it.
        public internal(set) var failure: APIError?
        /// Also while a layer is on its way.
        public internal(set) var isLoading: Bool
        /// The layers of a map that this app can draw, by ID.
        public var layers: [String: LayerState]

        public init(
            result: PanelResult? = nil, failure: APIError? = nil, isLoading: Bool = false,
            layers: [String: LayerState] = [:]
        ) {
            self.result = result
            self.failure = failure
            self.isLoading = isLoading
            self.layers = layers
        }

        private var failures: [APIError] { [failure].compactMap(\.self) + layers.values.compactMap(\.failure) }

        /// The server no longer has the panel or one of its layers.
        var isGone: Bool { failures.contains(.notFound) }

        /// The longest pause in seconds that the server asked for.
        var pause: Double? {
            failures.compactMap { if case .serverUnavailable(let retryAfter) = $0 { retryAfter } else { nil } }.max()
        }
    }

    /// One layer of a map. Each is loaded by itself.
    public struct LayerState: Equatable, Sendable {
        /// Stays the same instance while the rows do. Has no rows before the first answer, or after an error.
        public internal(set) var drawn: MapLayerRows
        /// When the server had these rows. Nil before the first answer.
        public internal(set) var loadedAt: Date?
        public internal(set) var isTruncated = false
        public internal(set) var unplaced = 0
        /// Why the server has no rows.
        public internal(set) var error: PanelError?
        /// Why the newest load failed. The rows are then from a load before it.
        public internal(set) var failure: APIError?

        public init(_ layer: MapLayer) { drawn = MapLayerRows(layer: layer, rows: NoRows()) }

        /// Takes the answer to a request made with the panel's answer of that time.
        public mutating func finish(_ answer: Result<LayerResult, APIError>, at time: Date) {
            switch answer {
            case .success(let result):
                self = LayerState(drawn.layer)
                loadedAt = time
                switch result {
                case .rows(let table, let isTruncated, let unplaced):
                    drawn = MapLayerRows(layer: drawn.layer, rows: table)
                    self.isTruncated = isTruncated
                    self.unplaced = unplaced
                case .error(let error): self.error = error
                }
            case .failure(let error): failure = error
            }
        }
    }
}

private struct NoRows: MapRows {
    let count = 0
    func value(_ field: String, _ row: Int) -> JSONValue { .null }
}
