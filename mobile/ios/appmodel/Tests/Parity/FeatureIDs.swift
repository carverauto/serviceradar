import Foundation
import ServiceRadarAppModel

/// Prints the features this app was compiled with, for the feature list test.
@main struct FeatureIDs {
    static func main() throws {
        let features = [
            "features": Feature.allCases.map(\.rawValue),
            "unreleased": Feature.unreleased.map(\.rawValue),
        ]
        print(String(decoding: try JSONEncoder().encode(features), as: UTF8.self))
    }
}
