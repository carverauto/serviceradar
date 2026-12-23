import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarCameras

/// The place of the user is two hours ahead of UTC.
@Suite struct StillCaptionTests {
    private static let zone = TimeZone(identifier: "Europe/Berlin")!
    private static let locale = Locale(identifier: "de_DE")
    private static let formats = Formats(timeZone: zone, locale: locale)

    private static func caption(_ captured: Date, _ now: String) -> String? {
        CameraStill.picture(Data(), capturedAt: captured)
            .caption(now: Date(serverText: now)!, timeZone: zone, locale: locale)
    }

    @Test(arguments: [
        ("2026-06-12T09:10:00Z", "2026-06-12T09:11:00Z"),
        // Ten minutes after midnight, on the same day only for the user.
        ("2026-06-12T22:10:00Z", "2026-06-13T10:00:00Z"),
        ("2026-06-12T22:00:00Z", "2026-06-12T22:00:00Z"),
    ])
    func aPictureOfTodayHasOnlyItsTime(captured: String, now: String) {
        let captured = Date(serverText: captured)!
        #expect(Self.caption(captured, now) == "Picture from \(Self.formats.time(captured))")
    }

    @Test(arguments: [
        ("2026-06-11T09:10:00Z", "2026-06-12T09:11:00Z"),
        // Ten minutes before midnight, on the same day only in UTC.
        ("2026-06-12T21:50:00Z", "2026-06-12T22:05:00Z"),
        ("2026-06-12T21:59:59Z", "2026-06-12T22:00:00Z"),
    ])
    func anOlderPictureHasItsDateToo(captured: String, now: String) {
        let captured = Date(serverText: captured)!
        let caption = Self.caption(captured, now)
        #expect(caption == "Picture from \(Self.formats.dateTime(captured))")
        #expect(caption?.contains("2026") == true)
    }

    @Test func withoutAPictureThereIsNothingToSay() {
        #expect(CameraStill.forbidden.caption(now: Date(), timeZone: Self.zone, locale: Self.locale) == nil)
    }
}
