import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarExplore

/// The ports of a device, all and one, in the words of the scenarios.
extension ScenarioScreens {
    /// The one that is open.
    var port: InterfaceScreen? { if case .interface(let screen)? = shown { screen } else { nil } }

    /// Returns whether it was a word about them.
    func performOnPorts(_ action: String, _ parameters: [String: JSONValue]) throws -> Bool {
        switch action {
        case "open_ports": screens.openPorts(of: try device(), in: tab)
        case "open_port":
            let name = try text(parameters["port"])
            let device = if case .ports(let list)? = shown { list.device } else { try device() }
            let port = try found(device.ports(context).value?.ports.first { $0.name == name }, name)
            screens.openInterface(port.row, of: device, in: tab)
        case "choose_direction":
            let word = try text(parameters["direction"])
            try found(port, "port").choose(try found(Traffic(rawValue: word), word))
        case "retry":
            guard let traffic = port?.traffic else { return false }
            traffic.retry()
        default: return false
        }
        return true
    }

    func portsValue(of key: String, _ screen: PortsScreen) throws -> JSONValue? {
        let ports = screen.device.ports(context).value
        switch key {
        case "title": return .string(screen.title(context))
        case "state": return word(ports?.state)
        case "more": return .bool(ports?.isCut == true)
        case "groups":
            return .array(
                (ports?.groups ?? []).map { group in
                    .object([
                        "title": .string(group.title),
                        "rows": .array(
                            group.ports.map { port in
                                object([
                                    "name": port.name, "detail": port.alias, "value": port.value, "below": port.below,
                                ])
                            }),
                    ])
                })
        default: return nil
        }
    }

    func portValue(of key: String, _ screen: InterfaceScreen) -> JSONValue? {
        let port = InterfaceView(screen.row, isOffline: screen.isOffline, context)
        switch key {
        case "title": return .string(port.name)
        case "state": return .string(port.state)
        case "age": return word(port.age)
        case "alias": return word(port.alias)
        case "traffic":
            guard screens.access.canSee(.metrics), let view = screen.trafficView(context) else { return .null }
            return object([
                "direction": view.title, "range": view.range.words, "value": view.sample?.value.map(view.text),
                "moment": view.time, "message": view.message, "failure": view.failure?.message(for: name),
            ])
        default: return nil
        }
    }
}
