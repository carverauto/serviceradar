import Foundation
import ServiceRadarCameras
import ServiceRadarDashboards

/// What the camera screens of one installation ask, and which of them the user sees.
@MainActor final class CameraSource {
    let api: CamerasAPI
    let media: CameraMedia
    let live: LiveSessions
    let stills: CameraStills
    let time: ScreenTime
    let now: @Sendable () -> Date

    private var visible: [CameraScreen] = []
    /// The app is off the screen, and no picture is over the other apps.
    private(set) var isSuspended = false

    init(
        api: CamerasAPI, media: CameraMedia, live: LiveSessions, time: ScreenTime, now: @escaping @Sendable () -> Date
    ) {
        self.api = api
        self.media = media
        self.live = live
        self.time = time
        self.now = now
        stills = CameraStills(api: api, time: time)
    }

    func appeared(_ screen: CameraScreen) {
        if !visible.contains(screen) { visible.append(screen) }
    }

    func disappeared(_ screen: CameraScreen) { visible.removeAll { $0 == screen } }

    /// The app is off the screen.
    func suspend() {
        isSuspended = true
        for screen in visible { screen.suspend() }
    }

    /// The app is back.
    func resume() {
        isSuspended = false
        for screen in visible { screen.live?.resume() }
    }

    func networkChanged() { for screen in visible { screen.live?.networkChanged() } }

    /// The user leaves the installation. The screens may be told only later that they are gone.
    func close() {
        for screen in visible { screen.leave() }
    }
}
