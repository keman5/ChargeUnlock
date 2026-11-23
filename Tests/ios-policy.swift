import Foundation

@main
struct PolicyCheck {
    static func main() {
        assert(BatteryReading.percentageText(-1) == "Battery unknown")
        assert(BatteryReading.percentageText(.nan) == "Battery unknown")
        assert(BatteryReading.percentageText(.infinity) == "Battery unknown")
        assert(BatteryReading.percentageText(1.1) == "Battery unknown")
        assert(BatteryReading.percentageText(0) == "0%")
        assert(BatteryReading.percentageText(0.57) == "57%")
        assert(BatteryReading.percentageText(1) == "100%")
        var policy = ChargingPolicy()
        assert(policy.shouldCheckPower(inForeground: true))
        assert(!policy.shouldCheckPower(inForeground: false))
        assert(!policy.start(powered: false))
        assert(policy.start(powered: true))
        assert(policy.shouldCheckPower(inForeground: false)) // An open session still needs checks while paused.
        assert(policy.start(powered: false)) // Reopening must not cancel an existing session while power is being read.
        assert(!policy.shouldStopForUnplug(isUnplugged: false, pictureInPicturePending: true))
        assert(!policy.shouldReopenRestoredPictureInPicture(isUnplugged: false)) // A normal PiP close stays closed.
        policy.willRestorePictureInPicture()
        assert(policy.shouldReopenRestoredPictureInPicture(isUnplugged: false))
        assert(!policy.shouldReopenRestoredPictureInPicture(isUnplugged: false)) // Restore is consumed once.
        policy.willRestorePictureInPicture()
        assert(policy.shouldStopForUnplug(isUnplugged: true, pictureInPicturePending: true))
        assert(!policy.shouldReopenRestoredPictureInPicture(isUnplugged: true))
        policy.willRestorePictureInPicture()
        assert(!policy.stop()) // No window to close, so no fallback is needed.
        assert(!policy.requested)
        assert(!policy.shouldReopenRestoredPictureInPicture(isUnplugged: false))
        assert(!policy.shouldStopForUnplug(isUnplugged: true, pictureInPicturePending: false))
        assert(policy.shouldStopForUnplug(isUnplugged: true, pictureInPicturePending: true))
        assert(policy.start(powered: true))
        assert(policy.stop(pictureInPicturePending: true)) // Arm one fallback for this dismissal.
        assert(!policy.requested && policy.stopping)
        assert(!policy.shouldStopForUnplug(isUnplugged: true, pictureInPicturePending: true))
        assert(!policy.shouldCheckPower(inForeground: false))
        assert(!policy.start(powered: true)) // A replug cannot restart during asynchronous PiP dismissal.
        assert(!policy.stop(pictureInPicturePending: true)) // The shortcut may repeat a stop already triggered by the battery.
        assert(policy.stopping) // Repeated stop requests must not release the closing session.
        policy.didStopPictureInPicture()
        assert(!policy.requested && !policy.stopping)
        assert(policy.start(powered: true))
        assert(policy.stop(pictureInPicturePending: true)) // A later session can arm its own fallback.
        policy.didStopPictureInPicture()
        policy.stop()
        assert(!policy.stopping && !policy.requested)

        assert(policy.start(powered: true, now: 100))
        assert(!policy.pictureInPictureStartTimedOut(now: 105))
        assert(policy.start(powered: true, now: 105)) // A duplicate start doesn't extend the deadline.
        assert(policy.pictureInPictureStartTimedOut(now: 106))
        policy.stop()
        assert(!policy.pictureInPictureStartTimedOut(now: 107))
        assert(policy.start(powered: true, now: 107))
        policy.didStartPictureInPicture()
        assert(!policy.pictureInPictureStartTimedOut(now: 120))
        policy.willRestorePictureInPicture()
        assert(policy.shouldReopenRestoredPictureInPicture(isUnplugged: false, now: 120))
        assert(policy.pictureInPictureStartTimedOut(now: 126))
        print("PASS: repeat starts, PiP restore, background power checks and unplug or manual stop")
    }
}
