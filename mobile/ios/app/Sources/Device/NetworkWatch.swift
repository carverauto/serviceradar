import Network
import ServiceRadarAppModel

/// Tells the model each time the phone is on another network, and once at the start.
@MainActor final class NetworkWatch {
    private struct Connection: Equatable {
        /// Such as "en0" for Wi-Fi.
        let interface: String?
        let isMetered: Bool
    }

    private let monitor = NWPathMonitor()
    /// Nil without a network, so that the same one counts as new when it is back.
    private var current: Connection?

    init(model: AppModel) {
        // The handler runs on the main queue, but its type does not say so.
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            MainActor.assumeIsolated { self.changed(to: path, model) }
        }
        monitor.start(queue: .main)
    }

    private func changed(to path: NWPath, _ model: AppModel) {
        let next =
            path.status == .satisfied
            ? Connection(
                interface: path.availableInterfaces.first?.name, isMetered: path.isExpensive || path.isConstrained)
            : nil
        guard next != current else { return }
        current = next
        if let next { model.networkChanged(isMetered: next.isMetered) }
    }
}
