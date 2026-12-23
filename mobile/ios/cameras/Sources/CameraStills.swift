import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The newest picture of a camera that the installation has, or why there is none.
public enum CameraStill: Equatable, Sendable {
    /// A JPEG file. It is never shown without its time.
    case picture(Data, capturedAt: Date)
    case missing(String)

    /// Of a camera whose server gives no reason.
    private static let noReason = "The camera did not give one."

    static let forbidden = Self.missing("No picture. Your account has no permission for live view.")
    /// Says nothing about the camera.
    static let busy = Self.missing("No picture. The server is busy.")

    init(_ response: HTTPResponse) {
        if response.status == 200, !response.body.isEmpty,
            let time = response.header("x-camera-captured-at").flatMap(Date.init(serverText:))
        {
            self = .picture(response.body, capturedAt: time)
        } else {
            self.init(reason: (try? JSONDecoder().decode(Refusal.self, from: response.body))?.reason)
        }
    }

    init(reason: String?) {
        let sentence =
            switch reason {
            case "pending": "No picture yet. The camera was asked for one."
            case "agent_offline": "No picture. The agent of this camera is offline."
            case "agent_upgrade_required": "No picture. The agent of this camera needs an update."
            case "authentication_failed": "No picture. The camera refused the sign-in of its agent."
            case "camera_missing": "No picture. The camera is no longer found."
            case "snapshot_unsupported": "No picture. This camera has no stills."
            default: "No picture. \(Self.noReason)"
            }
        self = .missing(sentence)
    }

    /// The same above a sentence that says why there is no live picture, which has not to be said twice. Another reason
    /// stays, because it says more.
    public func above(_ sentence: String?) -> Self {
        guard let sentence, case .missing(let text) = self,
            [sentence, Self.noReason].contains(where: { text == "No picture. \($0)" })
        else { return self }
        return .missing("No picture.")
    }

    /// "3 h 10 min ago". Nil without a picture.
    public func age(at now: Date) -> String? {
        guard case .picture(_, let time) = self else { return nil }
        return "\(lengthText(from: time, to: now)) ago"
    }

    private struct Refusal: Decodable { let reason: String? }
}

/// The stills of the cameras that the user sees.
@MainActor @Observable
public final class CameraStills {
    static let mostAtOnce = 4
    /// As old as a picture gets while the user looks at it.
    private static let refreshPause: TimeInterval = 60
    /// Also when the server asks for less.
    private static let shortestPause: TimeInterval = 5
    /// More would fill the memory of the phone while the user scrolls.
    private static let mostKept = 100

    /// The server gives a still only to those who may watch live.
    public var isAllowed = false

    private var stills: [String: CameraStill] = [:]
    @ObservationIgnored private var due: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var asking: Set<String> = []
    /// The cameras in sight, and the screen that shows them.
    @ObservationIgnored private var wanted: (cameras: [String], by: ObjectIdentifier)?
    @ObservationIgnored private let api: CamerasAPI
    @ObservationIgnored private let time: ScreenTime

    public init(api: CamerasAPI, time: ScreenTime = .system) {
        self.api = api
        self.time = time
    }

    /// Nil until the first answer.
    public func still(of camera: String) -> CameraStill? { isAllowed ? stills[camera] : .forbidden }

    /// These cameras are in sight on a screen, and no others. Asks for what is missing or old. To be called again
    /// each second.
    public func want(_ cameras: [String], on screen: AnyObject) {
        wanted = (cameras, ObjectIdentifier(screen))
        ask()
    }

    /// The user no longer sees the screen.
    public func leave(_ screen: AnyObject) {
        if wanted?.by == ObjectIdentifier(screen) { wanted = nil }
    }

    private func ask() {
        guard isAllowed else { return }
        let now = time.now()
        for camera in wanted?.cameras ?? [] where due[camera].map({ $0 <= now }) ?? true {
            guard asking.count < Self.mostAtOnce else { return }
            guard asking.insert(camera).inserted else { continue }
            due[camera] = now + .seconds(Self.refreshPause)
            Task { await load(camera) }
        }
    }

    private func load(_ camera: String) async {
        let answer = await api.still(of: camera)
        asking.remove(camera)
        let (still, retryAfter): (CameraStill, TimeInterval?) =
            switch answer {
            case .response(let response): (CameraStill(response), response.retryAfter)
            case .busy(let retryAfter): (.busy, retryAfter)
            case .failed: (CameraStill(reason: nil), nil)
            }
        if case .missing = still {
            let pause = max(retryAfter ?? Self.refreshPause, Self.shortestPause)
            due[camera] = time.now() + .seconds(pause)
            // An older picture has its time, and says more than none.
            if case .picture? = stills[camera] { return ask() }
        }
        stills[camera] = still
        if stills.count > Self.mostKept { dropPictures(except: (wanted?.cameras ?? []) + [camera]) }
        ask()
    }

    private func dropPictures(except kept: [String]) {
        let kept = Set(kept)
        for (camera, still) in stills where !kept.contains(camera) {
            guard case .picture = still else { continue }
            stills[camera] = nil
            due[camera] = nil
        }
    }
}
