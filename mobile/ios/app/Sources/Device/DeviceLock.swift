import Darwin
import Foundation
import LocalAuthentication
import ServiceRadarAppModel

extension AppLock {
    /// The lock of this device.
    static func ofDevice() -> AppLock {
        let boot = bootID()
        return AppLock(
            storage: DeviceLockStorage(),
            // This clock goes on while the device sleeps, and no change of the date moves it.
            now: { DeviceTime(boot: boot, millis: Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)) },
            authentication: OwnerAuthentication())
    }

    /// Without an ID from the system, each start of the app counts as one of the device, and locks.
    private static func bootID() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0, size > 1 else {
            return UUID().uuidString
        }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// Face ID or Touch ID, or the passcode of the device.
private struct OwnerAuthentication: DeviceAuthentication {
    func ask(_ question: LockQuestion) async -> AuthenticationAnswer {
        do {
            // It throws unless the user passed.
            _ = try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: question.text)
            return .passed
        } catch LAError.passcodeNotSet {
            return .noPasscode
        } catch {
            return .refused
        }
    }
}

/// In a directory of its own, which stays when the installations are deleted.
private struct DeviceLockStorage: LockStorage {
    private let directory = URL.applicationSupportDirectory.appending(path: "Lock")
    private var file: URL { directory.appending(path: "lock.json") }

    func loadLock() throws -> Data? {
        do { return try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func saveLock(_ document: Data?) throws {
        guard let document else {
            do { return try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile { return }
        }
        var directory = self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Covers the file inside, which is replaced on every save.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try document.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
