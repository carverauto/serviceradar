import notify

/// The face or the finger of the simulator. The menu of the simulator sends the same notifications, and everything
/// in the simulator gets them, also from a test.
enum FaceID {
    /// Returns whether the simulator knows a face or a finger now.
    static func enroll() -> Bool {
        let name = "com.apple.BiometricKit.enrollmentChanged"
        var token: Int32 = 0
        return notify_register_check(name, &token) == 0 && notify_set_state(token, 1) == 0 && notify_post(name) == 0
    }

    /// Does nothing while the system does not look for one.
    static func match() {
        // Face ID of the phone, and Touch ID of the tablet.
        for sensor in ["pearl", "fingerTouch"] { _ = notify_post("com.apple.BiometricKit_Sim.\(sensor).match") }
    }
}
