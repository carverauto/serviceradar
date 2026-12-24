/// Which ports the page with all of them has, in the order of the control.
public enum PortChoice: String, CaseIterable, Sendable {
    /// Every port with a link, also one with errors.
    case up = "Up"
    /// Every other one, also one that nobody uses.
    case down = "Down"
    case all = "All"

    func has(_ port: DevicePort) -> Bool {
        switch self {
        case .up: port.isUp
        case .down: !port.isUp
        case .all: true
        }
    }

    /// Asks the server for them. It finds no port that never reported a state with either of the first two.
    var filter: String {
        switch self {
        case .up: " if_oper_status:1"
        case .down: " !if_oper_status:1"
        case .all: ""
        }
    }
}
