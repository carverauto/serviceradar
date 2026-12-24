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
        case "open_ports", "open_faults":
            let device = try device()
            let ports = try found(device.ports(context).value, "ports")
            if action == "open_faults" { _ = try found(ports.faults, "faults") }
            screens.openPorts(
                of: device, on: action == "open_ports" ? ports.firstChoice : ports.choiceOfFaults, in: tab)
        case "open_segment":
            guard case .ports(let screen)? = shown else { return false }
            let word = try text(parameters["segment"])
            screen.choose(try found(PortChoice(rawValue: word), word))
        case "open_port":
            let name = try text(parameters["port"])
            // The rows that the user sees.
            let (device, rows): (DeviceScreen, [DevicePort])
            if case .ports(let list)? = shown {
                (device, rows) = (list.device, (list.ports(context).value?.groups(list.choice) ?? []).flatMap(\.ports))
            } else {
                device = try self.device()
                rows = device.ports(context).value?.onPage ?? []
            }
            let port = try found(rows.first { $0.name == name }, name)
            screens.openInterface(port.row, of: device, in: tab)
        case "choose_direction":
            let word = try text(parameters["direction"])
            try found(port, "port").choose(try found(Traffic(rawValue: word), word))
        case "retry":
            if case .ports(let screen)? = shown {
                screen.retry()
                return true
            }
            guard let traffic = port?.traffic else { return false }
            traffic.retry()
        default: return false
        }
        return true
    }

    func portsValue(of key: String, _ screen: PortsScreen) throws -> JSONValue? {
        guard let ports = screen.ports(context).value else { throw ScenarioError("the ports are not here") }
        let choice = screen.choice
        switch key {
        case "title": return .string(screen.title(context))
        case "state": return word(screen.caption(context))
        case "segments": return texts(PortChoice.allCases.map { ports.title(of: $0, context.formats) })
        case "segment": return .string(ports.title(of: choice, context.formats))
        case "more": return .bool(ports.isCut && screen.rest.results.hasMore)
        case "note": return word(ports.note(choice))
        case "message":
            if !ports.isCut { return word(ports.groups(choice).isEmpty ? ports.emptyText(choice) : nil) }
            let contents = screen.restContents(installation: name, empty: ports.emptyText(choice), context)
            return word(contents.message ?? contents.failure)
        case "groups":
            return .array(
                ports.groups(choice).map { group in
                    .object([
                        "title": word(group.title),
                        "rows": .array(
                            group.ports.map { port in
                                object([
                                    "name": port.name, "detail": port.detail(namesState: ports.namesState(choice)),
                                    "value": port.value, "below": port.below,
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
