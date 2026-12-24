import ServiceRadarAppModel
import UIKit

struct SystemBackgroundTime: BackgroundTime {
    func begin() -> @MainActor () -> Void {
        let task = BackgroundTask()
        return { task.end() }
    }
}

@MainActor private final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        // The system ends an app that keeps a task for longer than its time.
        id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
