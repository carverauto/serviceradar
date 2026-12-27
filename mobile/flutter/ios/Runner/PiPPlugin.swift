import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
@preconcurrency import Flutter
@preconcurrency import flutter_webrtc
import UIKit
@preconcurrency import WebRTC

/// Swift 6 Flutter plugin bridging `com.serviceradar.mobile/pip` to native iOS
/// Picture-in-Picture:
/// - WebRTC live streams via `AVSampleBufferDisplayLayer` +
///   `AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:playbackDelegate:)`
/// - Muted HLS recorded playback via native `AVPlayer` + `AVPlayerLayer`
public final class PiPPlugin: NSObject, FlutterPlugin, @unchecked Sendable {
    public static let channelName = "com.serviceradar.mobile/pip"

    private let coordinator: PiPCoordinator

    init(coordinator: PiPCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    public nonisolated static func register(with registrar: FlutterPluginRegistrar) {
        let messenger = registrar.messenger()
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: messenger
        )
        let coordinator = PiPCoordinator(channel: channel, messenger: messenger)
        let instance = PiPPlugin(coordinator: coordinator)
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    public nonisolated func handle(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        let method = call.method
        let argsBox = SendableArgsBox(call.arguments as? [String: Any])
        let resultBox = SendableResultBox(result)
        Task { @MainActor [coordinator] in
            coordinator.handle(
                method: method,
                arguments: argsBox.value,
                result: resultBox.resolve
            )
        }
    }
}

private final class SendableResultBox: @unchecked Sendable {
    let resolve: FlutterResult
    init(_ resolve: @escaping FlutterResult) {
        self.resolve = resolve
    }
}

private final class SendableArgsBox: @unchecked Sendable {
    let value: [String: Any]?
    init(_ value: [String: Any]?) {
        self.value = value
    }
}

@MainActor
final class PiPCoordinator: NSObject, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate
{
    private nonisolated(unsafe) let channel: FlutterMethodChannel
    private nonisolated(unsafe) weak var messenger: FlutterBinaryMessenger?

    private var pipController: AVPictureInPictureController?
    private var hostView: UIView?
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var webrtcSink: PipWebRtcSampleSink?
    private var hlsPlayer: AVPlayer?
    private var hlsPlayerLayer: AVPlayerLayer?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var startTimeoutTask: Task<Void, Never>?
    private var hlsTimeObserver: Any?
    private var hlsEndObserver: NSObjectProtocol?
    private var hlsFailObserver: NSObjectProtocol?
    private var hlsFailureReportedItem: ObjectIdentifier?
    private var hlsEndedItem: ObjectIdentifier?
    private var hlsEventBeforeStart: (event: String, extra: [String: Any])?
    private var hlsItemStatusObservation: NSKeyValueObservation?
    private var hlsResumeOnReplace = false
    private var hlsPlayIntent = false
    private var hlsRateObserver: NSObjectProtocol?

    private var pendingStartResult: FlutterResult?
    private var restoringFromPiP = false
    private var isPiPActive = false
    private var hasNotifiedStartSuccess = false
    private var currentMode: String?
    private var currentHlsPlaylistUrl: String?

    nonisolated init(channel: FlutterMethodChannel, messenger: FlutterBinaryMessenger) {
        self.channel = channel
        self.messenger = messenger
        super.init()
    }

    func handle(
        method: String,
        arguments: [String: Any]?,
        result: @escaping FlutterResult
    ) {
        switch method {
        case "isSupported":
            result(AVPictureInPictureController.isPictureInPictureSupported())

        case "enterPiP":
            startPiP(arguments: arguments, result: result)

        case "updatePiPState":
            updatePiPState(arguments: arguments)
            result(nil)

        case "exitPiP":
            stopPiP()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func startPiP(
        arguments: [String: Any]?,
        result: @escaping FlutterResult
    ) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            result(false)
            return
        }
        guard let args = arguments, let mode = args["mode"] as? String else {
            result(false)
            return
        }
        guard let containerParent = activeRootView() else {
            result(false)
            return
        }

        cleanupSession(emitStoppedIfActive: false)
        configureAudioSession()

        let hostHeight = 90.0
        let hostWidth = hostHeight * 16.0 / 9.0
        let container = UIView(
            frame: CGRect(x: 0, y: 0, width: hostWidth, height: hostHeight)
        )
        container.alpha = 0.01
        container.isUserInteractionEnabled = false
        containerParent.addSubview(container)
        hostView = container
        currentMode = mode

        switch mode {
        case "webrtc":
            guard
                let textureNum = args["textureId"] as? NSNumber,
                let track = resolveWebRtcTrack(textureId: textureNum)
            else {
                cleanupSession(emitStoppedIfActive: false)
                result(false)
                return
            }
            let layer = AVSampleBufferDisplayLayer()
            layer.frame = container.bounds
            layer.videoGravity = .resizeAspect
            container.layer.addSublayer(layer)

            let sink = PipWebRtcSampleSink(
                track: track,
                sampleBufferRenderer: layer.sampleBufferRenderer
            )
            track.add(sink)

            let contentSource = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer,
                playbackDelegate: self
            )
            let pip = AVPictureInPictureController(contentSource: contentSource)
            pip.delegate = self
            pip.requiresLinearPlayback = true

            displayLayer = layer
            webrtcSink = sink
            pipController = pip
            beginStart(pip: pip, result: result)

        case "hls":
            guard
                let rawUrl = args["playlistUrl"] as? String,
                let url = URL(string: rawUrl),
                url.scheme?.lowercased() == "https"
            else {
                cleanupSession(emitStoppedIfActive: false)
                result(false)
                return
            }
            let positionMs = (args["positionMs"] as? NSNumber)?.int64Value ?? 0
            let shouldPlay = (args["isPlaying"] as? Bool) ?? true

            let player = AVPlayer(url: url)
            player.isMuted = true
            player.allowsExternalPlayback = false

            let playerLayer = AVPlayerLayer(player: player)
            playerLayer.frame = container.bounds
            playerLayer.videoGravity = .resizeAspect
            container.layer.addSublayer(playerLayer)

            if positionMs > 0 {
                let target = CMTime(value: positionMs, timescale: 1000)
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if shouldPlay {
                player.play()
            }

            guard let pip = AVPictureInPictureController(playerLayer: playerLayer) else {
                cleanupSession(emitStoppedIfActive: false)
                result(false)
                return
            }
            pip.delegate = self

            currentHlsPlaylistUrl = rawUrl
            hlsPlayer = player
            hlsPlayIntent = shouldPlay
            hlsPlayerLayer = playerLayer
            pipController = pip
            observeHlsPlayback(player)
            beginStart(pip: pip, result: result)

        default:
            cleanupSession(emitStoppedIfActive: false)
            result(false)
        }
    }

    private func updatePiPState(arguments: [String: Any]?) {
        // iOS PiP is entered only explicitly via `enterPiP`; this keeps an
        // existing native HLS session on the current recording window.
        guard
            pipController != nil,
            currentMode == "hls",
            let rawUrl = arguments?["playlistUrl"] as? String,
            rawUrl != currentHlsPlaylistUrl,
            let url = URL(string: rawUrl),
            url.scheme?.lowercased() == "https",
            let player = hlsPlayer
        else {
            return
        }
        let shouldPlay = hlsResumeOnReplace ? hlsPlayIntent : player.rate > 0
        hlsResumeOnReplace = false
        currentHlsPlaylistUrl = rawUrl
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        observeHlsItem(item)
        let positionMs = (arguments?["positionMs"] as? NSNumber)?.int64Value ?? 0
        if positionMs > 0 {
            let target = CMTime(value: positionMs, timescale: 1000)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if shouldPlay {
            player.play()
        } else {
            player.pause()
        }
    }

    private func beginStart(
        pip: AVPictureInPictureController,
        result: @escaping FlutterResult
    ) {
        pendingStartResult = result
        let controllerId = ObjectIdentifier(pip)
        if pip.isPictureInPicturePossible {
            completePendingStart(controllerId)
            return
        }

        pipPossibleObservation = pip.observe(
            \.isPictureInPicturePossible,
            options: [.new]
        ) { [weak self] controller, change in
            let possible = change.newValue ?? controller.isPictureInPicturePossible
            guard possible else { return }
            Task { @MainActor [weak self] in
                self?.completePendingStart(controllerId)
            }
        }

        startTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.isCurrentController(controllerId) else {
                return
            }
            self.failPendingStart()
        }
    }

    private func completePendingStart(_ controllerId: ObjectIdentifier) {
        guard let pip = pipController, ObjectIdentifier(pip) == controllerId else { return }
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        startTimeoutTask?.cancel()
        startTimeoutTask = nil

        hasNotifiedStartSuccess = true
        pip.startPictureInPicture()
        if let pending = pendingStartResult {
            pendingStartResult = nil
            pending(true)
        }
    }

    private func failPendingStart() {
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        startTimeoutTask?.cancel()
        startTimeoutTask = nil

        if let pending = pendingStartResult {
            pendingStartResult = nil
            pending(false)
        }
        if !isPiPActive {
            cleanupSession(emitStoppedIfActive: hasNotifiedStartSuccess)
        }
    }

    private func stopPiP() {
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            cleanupSession(emitStoppedIfActive: true)
        }
    }

    private func cleanupSession(emitStoppedIfActive: Bool) {
        let wasActiveOrStarted = isPiPActive || hasNotifiedStartSuccess
        let playbackPayload = currentHlsPlaybackPayload()

        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        if let pending = pendingStartResult {
            pendingStartResult = nil
            pending(false)
        }

        webrtcSink?.detach()
        webrtcSink = nil
        displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true)
        displayLayer?.removeFromSuperlayer()
        displayLayer = nil

        observeHlsItem(nil)
        if let token = hlsTimeObserver {
            hlsPlayer?.removeTimeObserver(token)
        }
        hlsTimeObserver = nil
        if let observer = hlsRateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        hlsRateObserver = nil
        hlsResumeOnReplace = false
        hlsPlayIntent = false
        hlsPlayer?.pause()
        hlsPlayer?.replaceCurrentItem(with: nil)
        hlsPlayer = nil
        hlsPlayerLayer?.removeFromSuperlayer()
        hlsPlayerLayer = nil

        pipController?.delegate = nil
        pipController = nil
        hostView?.removeFromSuperview()
        hostView = nil
        currentMode = nil
        currentHlsPlaylistUrl = nil
        isPiPActive = false
        hasNotifiedStartSuccess = false
        restoringFromPiP = false

        if emitStoppedIfActive && wasActiveOrStarted {
            var payload: [String: Any] = ["event": "stopped", "inPipWindow": false]
            for (k, v) in playbackPayload {
                payload[k] = v
            }
            channel.invokeMethod("onPipEvent", arguments: payload)
        }
    }

    private func observeHlsPlayback(_ player: AVPlayer) {
        let playerId = ObjectIdentifier(player)
        hlsTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 1),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentHlsPlayer(playerId) else { return }
                self.clearEndedItemIfRewound()
                self.emitHlsPlaybackEvent("progress")
            }
        }
        hlsRateObserver = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification,
            object: player,
            queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[AVPlayer.rateDidChangeReasonKey]
                as? AVPlayer.RateDidChangeReason
            guard reason == .setRateCalled else { return }
            let playing = ((notification.object as? AVPlayer)?.rate ?? 0) > 0
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentHlsPlayer(playerId) else { return }
                self.hlsPlayIntent = playing
            }
        }
        observeHlsItem(player.currentItem)
    }

    private func clearEndedItemIfRewound() {
        guard
            let item = hlsPlayer?.currentItem,
            hlsEndedItem == ObjectIdentifier(item),
            item.duration.isNumeric,
            CMTimeCompare(item.currentTime(), item.duration) < 0
        else {
            return
        }
        hlsEndedItem = nil
        if hlsFailureReportedItem != ObjectIdentifier(item) {
            hlsResumeOnReplace = false
        }
    }

    private func observeHlsItem(_ item: AVPlayerItem?) {
        if let observer = hlsEndObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        hlsEndObserver = nil
        if let observer = hlsFailObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        hlsFailObserver = nil
        hlsItemStatusObservation?.invalidate()
        hlsItemStatusObservation = nil
        hlsFailureReportedItem = nil
        hlsEndedItem = nil
        hlsEventBeforeStart = nil
        guard let item else { return }
        let itemId = ObjectIdentifier(item)

        hlsEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentHlsItem(itemId) else { return }
                self.hlsEndedItem = itemId
                self.hlsResumeOnReplace = true
                self.emitHlsPlaybackEvent("ended")
            }
        }
        hlsFailObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let authError = (notification.object as? AVPlayerItem)
                .map { Self.isAuthFailure($0, error: error) } ?? false
            Task { @MainActor [weak self] in
                self?.reportHlsFailure(itemId, authError: authError)
            }
        }
        hlsItemStatusObservation = item.observe(\.status, options: [.new]) {
            [weak self] observed, _ in
            guard observed.status == .failed else { return }
            let authError = Self.isAuthFailure(observed, error: observed.error as NSError?)
            Task { @MainActor [weak self] in
                self?.reportHlsFailure(itemId, authError: authError)
            }
        }
    }

    private func isCurrentHlsPlayer(_ playerId: ObjectIdentifier) -> Bool {
        hlsPlayer.map(ObjectIdentifier.init) == playerId
    }

    private func isCurrentController(_ controllerId: ObjectIdentifier) -> Bool {
        pipController.map(ObjectIdentifier.init) == controllerId
    }

    private func isCurrentHlsItem(_ itemId: ObjectIdentifier) -> Bool {
        hlsPlayer?.currentItem.map(ObjectIdentifier.init) == itemId
    }

    private func reportHlsFailure(_ itemId: ObjectIdentifier, authError: Bool) {
        guard isCurrentHlsItem(itemId), hlsFailureReportedItem != itemId else { return }
        hlsFailureReportedItem = itemId
        hlsResumeOnReplace = authError
        emitHlsPlaybackEvent("failed", extra: ["authError": authError])
    }

    private nonisolated static func isAuthFailure(_ item: AVPlayerItem, error: NSError?) -> Bool {
        let authStatusCodes = [401, 403, -12660]
        if let events = item.errorLog()?.events,
            events.contains(where: { authStatusCodes.contains($0.errorStatusCode) })
        {
            return true
        }
        var error = error
        while let current = error {
            if authStatusCodes.contains(current.code) { return true }
            error = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func emitHlsPlaybackEvent(_ event: String, extra: [String: Any] = [:]) {
        guard currentMode == "hls", hlsPlayer != nil else { return }
        guard isPiPActive else {
            if event != "progress" { hlsEventBeforeStart = (event, extra) }
            return
        }
        var payload: [String: Any] = ["event": event, "inPipWindow": false]
        for (k, v) in extra {
            payload[k] = v
        }
        for (k, v) in currentHlsPlaybackPayload(reportPlayIntent: false) {
            payload[k] = v
        }
        channel.invokeMethod("onPipEvent", arguments: payload)
    }

    private func currentHlsPlaybackPayload(reportPlayIntent: Bool = true) -> [String: Any] {
        guard currentMode == "hls", let player = hlsPlayer else {
            return [:]
        }
        let seconds = CMTimeGetSeconds(player.currentTime())
        let positionMs = seconds.isFinite && seconds >= 0 ? Int(seconds * 1000.0) : 0
        let currentItem = player.currentItem.map(ObjectIdentifier.init)
        let awaitingRenewal =
            reportPlayIntent
            && hlsResumeOnReplace
            && currentItem != nil
            && (currentItem == hlsFailureReportedItem || currentItem == hlsEndedItem)
        let isPlaying =
            awaitingRenewal ? hlsPlayIntent : player.timeControlStatus != .paused && player.rate > 0
        var payload: [String: Any] = [
            "positionMs": positionMs,
            "isPlaying": isPlaying,
            "playIntent": hlsPlayIntent,
        ]
        if let playlistUrl = currentHlsPlaylistUrl {
            payload["playlistUrl"] = playlistUrl
        }
        return payload
    }

    private func resolveWebRtcTrack(textureId: NSNumber) -> RTCVideoTrack? {
        let plugin = messenger.flatMap { FlutterWebRTCPlugin.instance(for: $0) }
        guard let renders = plugin?.renders,
            let renderer = renders[textureId] as? FlutterRTCVideoRenderer
        else {
            return nil
        }
        return renderer.videoTrack
    }

    private func activeRootView() -> UIView? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        return keyWindow?.rootViewController?.view
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(
            .playback,
            mode: .moviePlayback,
            options: [.mixWithOthers]
        )
        try? session.setActive(true)
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let controllerId = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentController(controllerId) else { return }
            self.isPiPActive = true
            self.channel.invokeMethod(
                "onPipEvent",
                arguments: ["event": "active", "inPipWindow": false]
            )
            if let pending = self.hlsEventBeforeStart {
                self.hlsEventBeforeStart = nil
                self.emitHlsPlaybackEvent(pending.event, extra: pending.extra)
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        let controllerId = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentController(controllerId) else { return }
            self.cleanupSession(emitStoppedIfActive: true)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
            @escaping @Sendable (Bool) -> Void
    ) {
        let controllerId = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentController(controllerId) else {
                completionHandler(true)
                return
            }
            self.restoringFromPiP = true
            var payload: [String: Any] = ["event": "restored", "inPipWindow": false]
            for (k, v) in self.currentHlsPlaybackPayload() {
                payload[k] = v
            }
            self.channel.invokeMethod("onPipEvent", arguments: payload)
            completionHandler(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let controllerId = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentController(controllerId) else { return }
            let wasRestoring = self.restoringFromPiP
            self.cleanupSession(emitStoppedIfActive: !wasRestoring)
        }
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping @Sendable () -> Void
    ) {
        completionHandler()
    }
}

/// Bridges decoded `RTCVideoFrame`s from a live `RTCVideoTrack` into an
/// `AVSampleBufferVideoRenderer` for native iOS Picture-in-Picture.
final class PipWebRtcSampleSink: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private weak var track: RTCVideoTrack?
    private nonisolated(unsafe) weak var sampleBufferRenderer: AVSampleBufferVideoRenderer?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int32 = 0
    private var poolHeight: Int32 = 0
    private var detached = false

    init(
        track: RTCVideoTrack,
        sampleBufferRenderer: AVSampleBufferVideoRenderer
    ) {
        self.track = track
        self.sampleBufferRenderer = sampleBufferRenderer
        super.init()
    }

    func detach() {
        let trackToDetach: RTCVideoTrack?
        lock.lock()
        detached = true
        trackToDetach = track
        track = nil
        sampleBufferRenderer = nil
        pixelBufferPool = nil
        lock.unlock()
        trackToDetach?.remove(self)
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.lock()
        let isDetached = detached
        let renderer = sampleBufferRenderer
        lock.unlock()
        guard !isDetached, let renderer else { return }

        guard let pixelBuffer = makePixelBuffer(from: frame) else { return }
        var formatDesc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard status == noErr, let formatDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ) {
            let dict = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if renderer.status == .failed {
            renderer.flush()
        }
        renderer.enqueue(sampleBuffer)
    }

    private func makePixelBuffer(from frame: RTCVideoFrame) -> CVPixelBuffer? {
        if frame.rotation == ._0, let cvBuffer = frame.buffer as? RTCCVPixelBuffer {
            return cvBuffer.pixelBuffer
        }

        let srcI420 = frame.buffer.toI420()
        let rotated: any RTCI420BufferProtocol
        if frame.rotation == ._0 {
            rotated = srcI420
        } else {
            let outWidth =
                (frame.rotation == ._90 || frame.rotation == ._270)
                ? srcI420.height
                : srcI420.width
            let outHeight =
                (frame.rotation == ._90 || frame.rotation == ._270)
                ? srcI420.width
                : srcI420.height
            let dst = RTCI420Buffer(width: outWidth, height: outHeight)
            RTCYUVHelper.i420Rotate(
                srcI420.dataY,
                srcStrideY: srcI420.strideY,
                srcU: srcI420.dataU,
                srcStrideU: srcI420.strideU,
                srcV: srcI420.dataV,
                srcStrideV: srcI420.strideV,
                dstY: UnsafeMutablePointer(mutating: dst.dataY),
                dstStrideY: dst.strideY,
                dstU: UnsafeMutablePointer(mutating: dst.dataU),
                dstStrideU: dst.strideU,
                dstV: UnsafeMutablePointer(mutating: dst.dataV),
                dstStrideV: dst.strideV,
                width: srcI420.width,
                height: srcI420.height,
                mode: frame.rotation
            )
            rotated = dst
        }

        guard let output = acquireNv12PixelBuffer(
            width: rotated.width,
            height: rotated.height
        ) else {
            return nil
        }

        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard
            let dstY = CVPixelBufferGetBaseAddressOfPlane(output, 0)?.assumingMemoryBound(to: UInt8.self),
            let dstUV = CVPixelBufferGetBaseAddressOfPlane(output, 1)?.assumingMemoryBound(to: UInt8.self)
        else {
            return nil
        }
        let dstYStride = Int32(CVPixelBufferGetBytesPerRowOfPlane(output, 0))
        let dstUVStride = Int32(CVPixelBufferGetBytesPerRowOfPlane(output, 1))
        RTCYUVHelper.i420(
            toNV12: rotated.dataY,
            srcStrideY: rotated.strideY,
            srcU: rotated.dataU,
            srcStrideU: rotated.strideU,
            srcV: rotated.dataV,
            srcStrideV: rotated.strideV,
            dstY: dstY,
            dstStrideY: dstYStride,
            dstUV: dstUV,
            dstStrideUV: dstUVStride,
            width: rotated.width,
            height: rotated.height
        )
        return output
    }

    private func acquireNv12PixelBuffer(
        width: Int32,
        height: Int32
    ) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if pixelBufferPool == nil || poolWidth != width || poolHeight != height {
            var newPool: CVPixelBufferPool?
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey as String: Int(width),
                kCVPixelBufferHeightKey as String: Int(height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                nil,
                attributes as CFDictionary,
                &newPool
            )
            pixelBufferPool = newPool
            poolWidth = width
            poolHeight = height
        }
        guard let pool = pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }
}
