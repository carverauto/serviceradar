import ServiceRadarAppModel
import ServiceRadarMap
import SwiftUI
import UIKit

@main struct ServiceRadarApp: App {
    @State private var model: AppModel
    @State private var cover: LockCover

    init() {
        let model = AppModel(
            storage: DeviceStorage(), transport: URLSessionTransport(), browser: SystemBrowser(),
            digest: CryptoKitDigest(), deviceName: UIDevice.current.name, lock: .ofDevice(),
            backgroundTime: SystemBackgroundTime())
        let lock = model.lock
        routeMapRequests { read in try await lock.reading(read) }
        _model = State(initialValue: model)
        _cover = State(initialValue: LockCover(model: model))
    }

    var body: some Scene {
        WindowGroup {
            LockedRootView(model: model)
        }
    }
}
