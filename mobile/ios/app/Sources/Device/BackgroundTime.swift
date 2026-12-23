import ServiceRadarAppModel
import UIKit

/// Lets the app run in the background until the installations know that the user no longer watches, and which alerts
/// the user acknowledged last.
@MainActor func finishRequests(of model: AppModel) {
    let time = BackgroundTime()
    time.id = UIApplication.shared.beginBackgroundTask(withName: "finish-requests") { time.end() }
    Task {
        await model.acknowledgementsSent()
        await model.liveCamerasClosed()
        time.end()
    }
}

/// Time in the background. The system ends an app that does not give it back.
@MainActor private final class BackgroundTime {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
