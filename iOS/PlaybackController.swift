import UIKit
import AVKit
import os
import CoreImage

@MainActor
final class PlaybackController: NSObject, @preconcurrency AVPictureInPictureControllerDelegate {
    static let shared = PlaybackController()
    let previewLayer = CALayer()
    private var player = AVQueuePlayer()
    private var layer = AVPlayerLayer()
    private(set) var message = L("Connect power, then start Keep Awake.")
    private(set) var policy = ChargingPolicy()
    var onChange: (() -> Void)?
    var usesStaticPictureInPicture: Bool {
        get { UserDefaults.standard.bool(forKey: "pluglitStaticPictureInPicture") }
        set { UserDefaults.standard.set(newValue, forKey: "pluglitStaticPictureInPicture") }
    }
    private let batteryOverlay = BatteryOverlay()
    private var showsBatteryOverlay = false
    private var preparationID = UUID()
    private var lastBatteryCaption = ""
    private var looper: AVPlayerLooper?
    private var pip: AVPictureInPictureController?
    private var observation: NSKeyValueObservation?
    private var readyObservation: NSKeyValueObservation?
    private var itemObservation: NSKeyValueObservation?
    private var suspensionObservation: NSKeyValueObservation?
    private var batteryTimer: Timer?
    private var stopTask: UIBackgroundTaskIdentifier = .invalid
    private var stopFallback: Task<Void, Never>?
    private var stopReason = L("Stopped. Your usual Auto-Lock settings apply.")
    private var attempt = false
    private let logger = Logger(subsystem: "local.chargeunlock.ios", category: "playback")

    var powered: Bool { [.charging, .full].contains(UIDevice.current.batteryState) }
    private var unplugged: Bool { UIDevice.current.batteryState == .unplugged }
    var batteryText: String { BatteryReading.percentageText(UIDevice.current.batteryLevel) }
    var powerText: String { UIDevice.current.batteryState == .full ? L("Fully charged") : powered ? L("Charging") : L("Not plugged in") }
    var active: Bool { pip?.isPictureInPictureActive == true }
    var isDisplayingInline: Bool { player.rate > 0 && layer.isReadyForDisplay }
    private var hasPictureInPicture: Bool { active || pip?.isPictureInPictureSuspended == true }

    override private init() {
        super.init()
        UIDevice.current.isBatteryMonitoringEnabled = true
        configurePlaybackSource()
        previewLayer.addSublayer(layer)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(powerChanged), name: UIDevice.batteryStateDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(powerChanged), name: UIDevice.batteryLevelDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(didActivate), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(didDeactivate), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(powerChanged), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        center.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(playbackFailed), name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
    }

    private func configurePlaybackSource() {
        layer.player = player
        layer.videoGravity = .resizeAspect
        player.isMuted = true
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.preventsDisplaySleepDuringVideoPlayback = false
        readyObservation = layer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] observedLayer, _ in
            let layerID = ObjectIdentifier(observedLayer)
            Task { @MainActor in
                guard let self, ObjectIdentifier(self.layer) == layerID else { return }
                self.attemptStart()
                self.onChange?()
            }
        }
    }

    func attach() {
        refreshForegroundBattery()
        configurePictureInPicture()
        attemptStart()
    }

    func layoutPreview(in bounds: CGRect) {
        previewLayer.frame = bounds
        layer.frame = previewLayer.bounds
    }

    private func configurePictureInPicture() {
        guard pip == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            status(L("Picture in Picture is unavailable on this device."))
            return
        }
        pip = AVPictureInPictureController(contentSource: .init(playerLayer: layer))
        pip?.delegate = self
        pip?.requiresLinearPlayback = true
        observation = pip?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            let controllerID = ObjectIdentifier(controller)
            Task { @MainActor in
                guard let self, self.pip.map(ObjectIdentifier.init) == controllerID else { return }
                self.attemptStart()
            }
        }
        suspensionObservation = pip?.observe(\.isPictureInPictureSuspended, options: [.new]) { [weak self] controller, _ in
            let controllerID = ObjectIdentifier(controller)
            Task { @MainActor in
                guard let self, self.pip.map(ObjectIdentifier.init) == controllerID else { return }
                if self.policy.stopping, self.active, self.pip?.isPictureInPictureSuspended == false {
                    self.pip?.stopPictureInPicture()
                }
                self.powerChanged()
            }
        }
    }

    func start() async throws {
        Diagnostics.record("start_requested")
        guard !policy.stopping else { throw PlaybackError.stopping }
        guard !policy.requested, !hasPictureInPicture else { return }
        guard powered else { throw PlaybackError.notPowered }
        let staticPicture = usesStaticPictureInPicture
        let resource = staticPicture ? "KeepAwakeStatic" : "KeepAwake"
        guard let url = Bundle.main.url(forResource: resource, withExtension: "mp4") else { throw PlaybackError.missingVideo }
        configurePictureInPicture()
        let requestID = UUID()
        preparationID = requestID
        _ = policy.start(powered: true)
        updateBatteryTimer(inForeground: UIApplication.shared.applicationState == .active)
        status(L("Preparing charging display…"))
        showsBatteryOverlay = !staticPicture
        updateBatteryOverlay()
        do {
            let item = AVPlayerItem(url: url)
            if !staticPicture {
                item.videoComposition = try await batteryComposition(for: item.asset)
            }
            // A stop or unplug during asynchronous preparation must never restart playback.
            guard preparationID == requestID, policy.requested else { return }
            if unplugged { powerChanged(); return }
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try audio.setActive(true)
            attempt = false
            looper = AVPlayerLooper(player: player, templateItem: item)
            itemObservation = player.observe(\.status, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, self.player.status == .failed else { return }
                    self.stop(reason: L("Charging playback failed. Please try again."))
                }
            }
            player.preventsDisplaySleepDuringVideoPlayback = true
            player.play()
            configurePictureInPicture()
            status(L("Starting Picture in Picture… Please wait."))
            attemptStart()
        } catch {
            if preparationID == requestID { stop(reason: L("Unable to prepare charging display. Try again.")) }
            throw error
        }
    }

    private func batteryComposition(for asset: AVAsset) async throws -> AVVideoComposition {
        let overlay = batteryOverlay
        if #available(iOS 16.0, *) {
            return try await AVVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
                request.finish(with: overlay.composite(over: request.sourceImage), context: nil)
            })
        }
        // Preload metadata so the iOS 15 composition initializer does not block on file loading.
        _ = try await asset.load(.duration, .tracks)
        return AVVideoComposition(asset: asset, applyingCIFiltersWithHandler: { request in
            request.finish(with: overlay.composite(over: request.sourceImage), context: nil)
        })
    }

    private func attemptStart() {
        guard policy.requested, powered, looper != nil, !attempt, !hasPictureInPicture,
              UIApplication.shared.applicationState == .active,
              previewLayer.superlayer != nil, layer.superlayer != nil, layer.isReadyForDisplay,
              let pip, pip.isPictureInPicturePossible else { return }
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        attempt = true
        pip.startPictureInPicture()
    }

    func stop(reason: String = L("Stopped. Your usual Auto-Lock settings apply."), resetPlaybackSource: Bool = false) {
        Diagnostics.record("stop_requested")
        preparationID = UUID()
        stopReason = reason
        let beganClosing = policy.stop(pictureInPicturePending: policy.stopping || hasPictureInPicture || attempt)
        pip?.canStartPictureInPictureAutomaticallyFromInline = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        updateBatteryTimer(inForeground: UIApplication.shared.applicationState == .active)
        guard policy.stopping else {
            finishStopping(resetPlaybackSource: resetPlaybackSource)
            return
        }
        if beganClosing {
            stopFallback?.cancel()
            stopFallback = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                self?.detachPictureInPictureSource()
            }
        }
        // PiP dismissal is asynchronous; retain background execution until its delegate confirms closure.
        if stopTask == .invalid {
            stopTask = UIApplication.shared.beginBackgroundTask(withName: "Close Picture in Picture") { [weak self] in
                Task { @MainActor in self?.detachPictureInPictureSource() }
            }
        }
        status(L("Closing Picture in Picture…"))
        pip?.stopPictureInPicture()
    }

    private func detachPictureInPictureSource() {
        guard policy.stopping else { return }
        finishStopping(resetPlaybackSource: true)
        Diagnostics.record("pip_stop_source_detached")
    }

    private func finishStopping(resetPlaybackSource: Bool = false) {
        stopFallback?.cancel()
        stopFallback = nil
        policy.didStopPictureInPicture()
        attempt = false
        showsBatteryOverlay = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.pause()
        looper?.disableLooping()
        looper = nil
        itemObservation = nil
        player.removeAllItems()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if resetPlaybackSource {
            replacePlaybackSource()
        }
        status(stopReason)
        endStopTask()
    }

    private func clearPictureInPicture() {
        observation = nil
        suspensionObservation = nil
        let controller = pip
        pip = nil
        controller?.delegate = nil
        // A forcibly detached PiP session can leave its player layer unavailable to the next session.
        controller?.contentSource = nil
    }

    private func replacePlaybackSource() {
        clearPictureInPicture()
        readyObservation = nil
        let oldLayer = layer
        oldLayer.player = nil
        player = AVQueuePlayer()
        layer = AVPlayerLayer()
        configurePlaybackSource()
        layer.frame = oldLayer.frame
        oldLayer.superlayer?.replaceSublayer(oldLayer, with: layer)
    }

    private func endStopTask() {
        guard stopTask != .invalid else { return }
        let task = stopTask
        stopTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private func status(_ text: String) {
        message = text
        logger.notice("\(text, privacy: .public)")
        Diagnostics.record("playback_status")
        onChange?()
    }

    private func updateBatteryOverlay() {
        guard showsBatteryOverlay else { return }
        let caption = "\(powerText) · \(batteryText)"
        guard caption != lastBatteryCaption else { return }
        lastBatteryCaption = caption
        batteryOverlay.update(caption: caption)
    }

    @objc private func powerChanged() {
        Diagnostics.record("power_or_playback_changed", onlyIfChanged: true)
        updateBatteryOverlay()
        if policy.shouldStopForUnplug(isUnplugged: unplugged, pictureInPicturePending: hasPictureInPicture || attempt) {
            stop(reason: L("Unplugged. Keep Awake stopped."))
        } else if !active && policy.pictureInPictureStartTimedOut() {
            logger.error("PiP start timed out (attempted: \(self.attempt), frame ready: \(self.layer.isReadyForDisplay), possible: \(self.pip?.isPictureInPicturePossible == true))")
            Diagnostics.record("pip_start_timeout")
            stop(reason: L("PiP could not start. Stay on this page and try again."), resetPlaybackSource: true)
        } else {
            attemptStart()
        }
        onChange?()
    }
    @objc private func didActivate() {
        if policy.stopping {
            if !hasPictureInPicture && !attempt { finishStopping() }
            else { stop(reason: stopReason) }
        }
        refreshForegroundBattery()
    }
    func refreshForegroundBattery() {
        powerChanged()
        updateBatteryTimer(inForeground: UIApplication.shared.applicationState == .active)
    }
    private func updateBatteryTimer(inForeground: Bool) {
        guard policy.shouldCheckPower(inForeground: inForeground) else {
            batteryTimer?.invalidate()
            batteryTimer = nil
            return
        }
        // A paused player has no advancing media clock. A suspended app still needs the unplug shortcut.
        guard batteryTimer == nil else { return }
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(powerChanged), userInfo: nil, repeats: true)
        timer.tolerance = 0.2
        batteryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    @objc private func didDeactivate() {
        powerChanged()
        updateBatteryTimer(inForeground: false)
    }
    @objc private func playbackFailed() { stop(reason: L("Video interrupted. Keep Awake stopped.")) }
    @objc private func interrupted(_ note: Notification) {
        if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue == AVAudioSession.InterruptionType.began.rawValue {
            stop(reason: L("System interrupted playback. Keep Awake stopped."))
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        attempt = false
        guard !unplugged, policy.requested else { stop(); return }
        policy.didStartPictureInPicture()
        status(L("PiP is on. Swipe up to go Home or switch apps."))
        Diagnostics.record("pip_started")
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pip else { return }
        attempt = false
        policy.didStopPictureInPicture()
        stop(reason: L("PiP could not start. Stay on this page and try again."), resetPlaybackSource: true)
        Diagnostics.record("pip_error_\((error as NSError).code)")
        logger.error("PiP failed with code \((error as NSError).code)")
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip else { return }
        attempt = false
        if policy.shouldReopenRestoredPictureInPicture(isUnplugged: unplugged) {
            status(L("Starting Picture in Picture… Please wait."))
            attemptStart()
            return
        }
        if policy.requested { stopReason = L("PiP closed. Keep Awake stopped.") }
        policy.stop()
        updateBatteryTimer(inForeground: UIApplication.shared.applicationState == .active)
        pip?.canStartPictureInPictureAutomaticallyFromInline = false
        finishStopping()
        Diagnostics.record("pip_stop_confirmed")
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        if controller === pip {
            policy.willRestorePictureInPicture()
            completionHandler(true)
        } else {
            completionHandler(false)
        }
    }
}

enum PlaybackError: LocalizedError {
    case notPowered, missingVideo, stopping
    var errorDescription: String? {
        switch self {
        case .notPowered: L("Plug in before starting Keep Awake.")
        case .missingVideo: L("Bundled video is missing. Please reinstall the app.")
        case .stopping: L("PiP is closing. Wait before starting again.")
        }
    }
}
