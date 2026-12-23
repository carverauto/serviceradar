import Foundation
import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore
import Testing

/// When the app closes a live camera. The shared scenarios have the usual ways.
@MainActor @Suite struct CameraScreensTests {
    private let device = AppFixture()
    private var live: FakeLive { device.network.live }

    init() { device.network.features = ["cameras", "camera_live_view"] }

    /// Signs in and shows a camera with its live picture. The task is the screen.
    private func watch(on host: String) async throws -> (camera: LiveCamera, screen: Task<Void, Never>) {
        let screen = try await openCamera(on: host)
        let camera = try #require(screen.live)
        let task = Task { await screen.keepOpen() }
        try await device.wait { camera.state == .live }
        #expect(live.open == [host])
        return (camera, task)
    }

    private func openCamera(on host: String) async throws -> CameraScreen {
        try await device.signIn(to: host)
        let screens = try #require(device.app.screens)
        let result = try SRQLResult(document: Data(#"{"results":[{"id":"camera-1","display_name":"Gate"}]}"#.utf8))
        let context = RowContext(formats: Formats(timeZone: .gmt, locale: Locale(identifier: "en_US")), now: .now)
        screens.openCamera(try #require(RowPages.cameras.rows([result], context).first), in: .cameras)
        guard case .camera(let screen)? = screens.path(of: .cameras).last else { throw CancellationError() }
        return screen
    }

    private func lockWhenLeaving() async throws {
        device.app.lock.change(to: .atOnce)
        try await device.wait { device.app.lock.delay == .atOnce }
    }

    /// Delivers one request that waits, or that is about to.
    private func letThrough(_ path: String) async throws {
        try await device.wait { device.network.heldPaths.contains(path) }
        device.network.deliver(try #require(device.network.heldPaths.firstIndex(of: path)))
    }

    @Test func theCameraIsClosedWhileTheAppIsAway() async throws {
        let (camera, screen) = try await watch(on: "host01.example.com")
        device.app.leftScreen()
        await device.app.liveCamerasClosed()
        #expect(live.open == [] && camera.state == .connecting)
        device.app.lock.returned()
        try await device.wait { camera.state == .live }
        screen.cancel()
        await screen.value
        await device.app.liveCamerasClosed()
        #expect(live.open == [])
    }

    /// Nothing is sent while the user watches, so the closing requests are the first that need a new token.
    @Test func theCameraIsClosedWhileTheAppIsLockedAndItsTokenIsOld() async throws {
        let (_, screen) = try await watch(on: "host01.example.com")
        try await lockWhenLeaving()
        device.clock.advance(by: 3_600)
        device.app.leftScreen()
        try await device.wait { live.open == [] }
        #expect(!device.app.lock.isOpen)
        screen.cancel()
    }

    /// The server has opened the relay, and the app waits for a new token to go on.
    @Test func aCameraThatOpensWhileTheUserLeavesIsClosed() async throws {
        let screen = try await openCamera(on: "host01.example.com")
        try await lockWhenLeaving()
        device.network.isHolding = true
        let task = Task { await screen.keepOpen() }
        try await device.wait { device.network.heldPaths.contains("/api/camera-relay-sessions") }
        device.clock.advance(by: 3_600)
        try await letThrough("/api/camera-relay-sessions")
        try await device.wait { device.network.heldPaths.contains("/oauth/token") }
        #expect(live.open.count == 1)
        device.app.leftScreen()
        device.network.isHolding = false
        try await device.wait { live.open == [] }
        #expect(!device.app.lock.isOpen)
        task.cancel()
    }

    @Test func theCameraIsClosedWhenItsPictureOverOtherAppsIs() async throws {
        let (camera, screen) = try await watch(on: "host01.example.com")
        device.app.pictureInPictureChanged(isActive: true)
        device.app.leftScreen()
        try await device.letLateAnswersArrive()
        #expect(live.open.count == 1 && camera.state == .live)
        device.app.pictureInPictureChanged(isActive: false)
        await device.app.liveCamerasClosed()
        #expect(live.open == [])
        screen.cancel()
    }

    @Test func thePictureOverOtherAppsEndsAtALockedApp() async throws {
        live.onOpening = { [device] in #expect(device.app.lock.isOpen) }
        let (camera, screen) = try await watch(on: "host01.example.com")
        try await lockWhenLeaving()
        device.app.pictureInPictureChanged(isActive: true)
        device.app.leftScreen()
        device.app.lock.returned()
        #expect(device.app.lock.isLocked)
        try await device.wait { live.open == [] }
        // More than the app needs to open the camera again.
        for _ in 0..<1000 { await Task.yield() }
        device.app.pictureInPictureChanged(isActive: false)
        device.app.lock.unlock()
        try await device.wait { camera.state == .live }
        screen.cancel()
    }

    @Test func anotherInstallationClosesTheCamerasOfTheLast() async throws {
        let (camera, screen) = try await watch(on: "host01.example.com")
        // The view of the first screen is still there.
        try await device.signIn(to: "host02.example.com")
        await device.app.liveCamerasClosed()
        #expect(live.open == [] && camera.state == .connecting)
        // It must not open the camera again, whatever the phone reports.
        device.app.networkChanged(isMetered: true)
        try await device.letLateAnswersArrive()
        #expect(live.open == [])
        screen.cancel()
    }
}
