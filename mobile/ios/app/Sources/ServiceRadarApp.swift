import ServiceRadarAppModel
import SwiftUI
import UIKit

@main struct ServiceRadarApp: App {
    @State private var model = AppModel(
        storage: DeviceStorage(), transport: URLSessionTransport(), browser: SystemBrowser(),
        digest: CryptoKitDigest(), deviceName: UIDevice.current.name)

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}
