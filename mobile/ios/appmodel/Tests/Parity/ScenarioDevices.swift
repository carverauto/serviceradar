import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The tab Devices, the page of a device and the list of its ports, in the words of the scenarios.
extension ScenarioScreens {
    /// Returns whether it was a word about them.
    func performOnDevices(_ action: String, _ parameters: [String: JSONValue]) throws -> Bool {
        switch action {
        case "open_segment":
            guard case .devices(let screen)? = shown else { return false }
            let word = try text(parameters["segment"])
            screen.open(try found(DeviceSegment(rawValue: word), word))
        case "choose_site":
            guard case .devices(let screen)? = shown else { throw ScenarioError("Devices is not open") }
            screen.choose(site: parameters["site"] == .null ? nil : try text(parameters["site"]))
        case "open_ports": screens.openPorts(of: try device(), in: tab)
        case "choose_measure":
            let word = try text(parameters["measure"])
            try device().choose(try found(try device().measures.first { $0.title == word }, word))
        case "choose_range":
            let word = try text(parameters["range"])
            try device().choose(try found(TimeRange.allCases.first { $0.words == word }, word))
        case "choose_moment":
            let word = try text(parameters["time"])
            try device().choose(moment: try found(Date(serverText: word), word))
        default: return false
        }
        return true
    }

    /// The alert that the buttons of the screen are about.
    func answeredAlert() throws -> (id: String, title: String) {
        guard case .device(let screen)? = shown else {
            let screen = try alert()
            return (screen.id, screen.title)
        }
        let alert = try found(screen.page(context)?.answered, "alert")
        return (try found(alert.id, alert.title), alert.title)
    }

    /// Nil for a key that is about something else.
    func deviceValue(of key: String) throws -> JSONValue? {
        switch shown {
        case .devices(let screen): try listValue(of: key, screen)
        case .device(let screen): try pageValue(of: key, screen)
        case .ports(let screen): try portsValue(of: key, screen)
        default: nil
        }
    }

    private func listValue(of key: String, _ screen: DevicesScreen) throws -> JSONValue? {
        let (tally, formats) = (screen.tally, context.formats)
        let segments = tally?.segments(at: screen.site) ?? []
        func title(_ segment: DeviceSegment) -> String {
            tally?.title(of: segment, at: screen.site, formats) ?? segment.rawValue
        }
        switch key {
        case "sites":
            return .array(
                (tally?.firstSites ?? []).map { object(["name": $0.name, "text": $0.text(formats)]) })
        case "rows_failure": return word(screen.contents(installation: name, context).failure)
        case "message": return word(screen.contents(installation: name, context).message)
        case "more_sites": return word(tally?.moreSites(formats))
        case "segments": return texts(segments.map(title))
        case "segment": return segments.isEmpty ? .null : .string(title(screen.segment))
        case "groups":
            return .array(
                (screen.groups(context) ?? []).map { group in
                    .object([
                        "title": .string(group.title),
                        "rows": .array(
                            group.rows.map { row in
                                object([
                                    "name": row.name, "detail": row.detail, "value": row.value, "below": row.below,
                                ])
                            }),
                    ])
                })
        default: return nil
        }
    }

    private func pageValue(of key: String, _ screen: DeviceScreen) throws -> JSONValue? {
        guard let page = screen.page(context) else { throw ScenarioError("the device is not here") }
        switch key {
        case "title": return .string(page.device.title)
        case "sentence": return .string(page.device.sentence)
        case "place": return word(page.device.place)
        case "note": return word(page.note)
        case "last_reply": return word(page.lastReplyText(context))
        case "site": return word(page.site)
        case "logs": return texts((page.logs.value ?? []).map(\.text))
        case "alerts": return texts((page.alerts.value ?? []).map(\.title))
        case "actions":
            guard screens.access.canChangeAlerts else { return .array([]) }
            return texts((page.answered?.actions(now: context.now) ?? []).map(\.label))
        case "availability": return page.uptime.value.map(describe) ?? .null
        case "ports":
            return page.ports.value.map { ports in
                .object([
                    "title": .string(ports.title), "drawn": .integer(Int64(ports.drawn.count)),
                    "state": word(ports.age),
                ])
            } ?? .null
        case "faults": return texts((page.ports.value?.faults ?? []).map(\.name))
        case "ports_note": return word(page.portsNote)
        case "parts": return texts(page.parts.map(\.rawValue))
        case "measures": return texts((page.measures.value ?? []).map(\.title))
        case "measure":
            return screen.measureView(context).map { view in
                object([
                    "name": view.measure.title, "range": view.range.words,
                    "at": view.sample?.at.formatted(.iso8601),
                    "value": view.sample?.value.map(view.measure.text),
                ])
            } ?? .null
        case "sections":
            return .object(
                Dictionary(uniqueKeysWithValues: page.sections.map { ($0.title, .string($0.word)) }))
        default: return nil
        }
    }

    private func portsValue(of key: String, _ screen: PortsScreen) throws -> JSONValue? {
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

    private func describe(_ uptime: DeviceUptime) -> JSONValue {
        .object([
            "title": .string(uptime.title), "detail": word(uptime.detail),
            "parts": .array(
                uptime.spans.map { span in
                    object([
                        "state": span.standing.rawValue, "from": span.from.formatted(.iso8601),
                        "to": span.to.formatted(.iso8601),
                    ])
                }),
        ])
    }

    private func device() throws -> DeviceScreen {
        guard case .device(let screen)? = shown else { throw ScenarioError("no device is shown") }
        return screen
    }

    func object(_ fields: [String: String?]) -> JSONValue { .object(fields.mapValues(word)) }
    func texts(_ items: [String]) -> JSONValue { .array(items.map(JSONValue.string)) }
    func word(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
}
