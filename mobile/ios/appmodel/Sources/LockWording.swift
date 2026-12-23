extension LockDelay? {
    public var title: String {
        switch self {
        case nil: "Off"
        case .atOnce: "Immediately"
        case .oneMinute: "After 1 minute"
        case .fiveMinutes: "After 5 minutes"
        case .fifteenMinutes: "After 15 minutes"
        }
    }
}

extension LockQuestion {
    public var text: String {
        switch self {
        case .unlock: "Unlock ServiceRadar"
        case .change: "Change the app lock"
        }
    }
}

extension LockProblem {
    public var title: String {
        switch self {
        case .noPasscode: "No device passcode"
        case .notSaved: "App lock not changed"
        }
    }

    public var message: String {
        switch self {
        case .noPasscode:
            "This device has no passcode. Set one up in the settings of the device, then try again."
        case .notSaved: "The setting could not be saved on this device. Try again."
        }
    }
}
