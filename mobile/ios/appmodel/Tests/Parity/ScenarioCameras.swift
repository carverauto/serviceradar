import Foundation
import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarCore
import ServiceRadarExplore

/// The words of the scenarios for a list, whatever it lists.
@MainActor protocol ScenarioList: AnyObject {
    var rows: RowList { get }
    var searchText: String { get set }
    /// What the server was asked.
    var text: String { get }
    /// The search in the text. Nil when the chips cannot say what the text does.
    var search: String? { get }
    func choose(_ choice: String?, in group: String)
    func contents(installation name: String, _ context: RowContext) -> ListContents
}

extension ListScreen: ScenarioList {
    var search: String? { query?.search }
}

extension CameraListScreen: ScenarioList {
    var text: String { query.text }
    var search: String? { query.search }

    func contents(installation name: String, _ context: RowContext) -> ListContents {
        contents(installation: name, isHome: false, context)
    }
}

/// The cameras of the signed-in user, in the words of the scenarios.
extension ScenarioScreens {
    /// Returns whether it was a word about cameras.
    func performOnCameras(_ action: String, _ parameters: [String: JSONValue]) throws -> Bool {
        switch action {
        case "see_tiles":
            guard case .cameras(let screen)? = shown else { throw ScenarioError("no cameras are shown") }
            let rows = try self.rows()
            tiles = (try array(parameters["indexes"]).map { rows[try index($0)] }, rows.map(\.id))
            screen.see(tiles.seen.compactMap(\.key))
        case "open_section_row":
            guard case .device(let screen)? = shown, try text(parameters["section"]) == "Cameras" else {
                throw ScenarioError("no cameras of a device are shown")
            }
            let rows = screen.page(context)?.cameras.value ?? []
            screens.openCamera(rows[try index(parameters["index"])], in: tab)
        case "go_back": screens.setPath(screens.path(of: tab).dropLast(), of: tab)
        case "retry":
            let screen = try camera()
            screen.live?.retry()
            screen.recordings?.retry()
        case "open_recordings":
            try camera().show(.recordings)
            zone = try found(TimeZone(identifier: try text(parameters["zone"])), "zone")
            let noon = try time("\(try text(parameters["day"])) 12:00:00")
            try recordings().open(RecordingDay(containing: noon, zone: zone))
        case "jump_to":
            let recordings = try recordings()
            recordings.jump(to: try timeOfDay(parameters["time"], recordings))
        case "step":
            let word = try text(parameters["to"])
            if word == "next" { try recordings().stepForward() } else { try recordings().stepBack() }
        case "play": try recordings().play()
        case "pause": try recordings().pause()
        case "skip": try recordings().skip(seconds: Double(try index(parameters["seconds"])))
        case "scrub":
            let recordings = try recordings()
            if parameters["time"] == .null {
                recordings.thumbnails.hide()
            } else {
                let recorded = try found(recordings.timeline.value, "day")
                recordings.thumbnails.show(try timeOfDay(parameters["time"], recordings), in: recorded)
            }
        default: return false
        }
        return true
    }

    /// Nil for a key that is about something else.
    func cameraValue(of key: String) throws -> JSONValue? {
        if key == "stills" { return try stills() }
        if case .cameras(let screen)? = shown {
            switch key {
            case "sentence": return word(screen.sentence(context))
            case "rows_failure": return word(screen.contents(installation: name, context).failure)
            case "more_not_online": return word(screen.moreNotOnline(context))
            case "states": return texts(try rows().map { CameraState($0.source, context).text })
            default: return nil
            }
        }
        guard case .camera(let screen)? = shown else { return nil }
        switch key {
        case "title": return .string(screen.title)
        case "parts": return .array(screen.parts.map { .string($0.title) })
        case "live": return screen.live.map { .string($0.state.title) } ?? .null
        case "message":
            let (live, recordings) = (screen.live?.state.message, message(of: screen.recordings))
            return word(screen.part == .recordings ? recordings ?? live : live ?? recordings)
        case "actions":
            let canRetry = screen.live?.canRetry == true || screen.recordings?.state == .failed
            return .array(canRetry ? ["Try again"].map(JSONValue.string) : [])
        case "recorded":
            let parts = try recordings().timeline.value?.parts ?? []
            return .array(parts.map { .object(["from": timeOfDay($0.lowerBound), "to": timeOfDay($0.upperBound)]) })
        case "gaps":
            return .array(
                try recordings().gaps.map { gap in
                    .object([
                        "from": timeOfDay(gap.start), "to": gap.isOpen ? .null : timeOfDay(gap.end),
                        "length": .string(gap.length), "reason": word(gap.reason),
                    ])
                })
        case "player":
            let recordings = try recordings()
            return .object([
                "state": .string("\(recordings.state)"), "at": timeOfDay(recordings.position),
                "next": timeOfDay(recordings.nextStart),
            ])
        case "thumbnail":
            let thumbnails = try recordings().thumbnails
            return thumbnails.picture == nil ? thumbnails.message.map(JSONValue.string) ?? .null : .string("picture")
        default: return nil
        }
    }

    private func message(of recordings: Recordings?) -> String? {
        if recordings?.state == .failed { return Recordings.failedText }
        return recordings?.timeline.state == .empty ? Recordings.emptyText : nil
    }

    /// The tiles are out of sight when the list shows other rows.
    func forgetOldTiles() {
        guard case .cameras(let screen)? = shown, !tiles.seen.isEmpty else { return }
        guard let rows = try? self.rows(), rows.map(\.id) != tiles.rows else { return }
        tiles = ([], [])
        screen.see([])
    }

    private func stills() throws -> JSONValue {
        let shown: [(String, CameraStill?)]
        switch self.shown {
        case .cameras(let screen): shown = tiles.seen.map { ($0.row.title, screen.still(of: $0)) }
        case .camera(let screen): shown = [(screen.title, screen.still)]
        default: throw ScenarioError("no cameras are shown")
        }
        let pairs = shown.compactMap { title, still -> (String, JSONValue)? in
            switch still {
            case .picture(_, let time)?:
                (title, object(["captured_at": time.formatted(.iso8601), "age": still?.age(at: context.now)]))
            case .missing(let reason)?: (title, .object(["message": .string(reason)]))
            case nil: nil
            }
        }
        return .object(Dictionary(uniqueKeysWithValues: pairs))
    }

    private func camera() throws -> CameraScreen {
        guard case .camera(let screen)? = shown else { throw ScenarioError("no camera is shown") }
        return screen
    }

    func recordings() throws -> Recordings { try found(try camera().recordings, "recordings") }

    private func index(_ value: JSONValue?) throws -> Int {
        guard case .integer(let index)? = value else { throw ScenarioError("no index") }
        return Int(index)
    }

    private func timeOfDay(_ time: JSONValue?, _ recordings: Recordings) throws -> Date {
        let day = formatter("yyyy-MM-dd").string(from: recordings.day.time.lowerBound)
        return try self.time("\(day) \(try text(time))")
    }

    private func timeOfDay(_ time: Date?) -> JSONValue {
        time.map { .string(formatter("HH:mm:ss").string(from: $0)) } ?? .null
    }

    /// A day and a time of day.
    private func time(_ text: String) throws -> Date {
        try found(formatter("yyyy-MM-dd HH:mm:ss").date(from: text), text)
    }

    private func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter
    }
}
