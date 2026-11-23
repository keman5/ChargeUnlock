import Foundation

enum BatteryReading {
    static func percentageText(_ level: Float) -> String {
        guard level.isFinite, (0...1).contains(level) else { return L("Battery unknown") }
        return "\(Int((level * 100).rounded()))%"
    }
}

struct ChargingPolicy {
    private(set) var requested = false
    private(set) var stopping = false
    private var restoringPictureInPicture = false
    mutating func start(powered: Bool) -> Bool {
        guard !stopping else { return false }
        requested = requested || powered
        return requested
    }
    func shouldStopForUnplug(isUnplugged: Bool, pictureInPicturePending: Bool) -> Bool {
        isUnplugged && !stopping && (requested || pictureInPicturePending)
    }
    mutating func willRestorePictureInPicture() {
        restoringPictureInPicture = requested && !stopping
    }
    mutating func shouldReopenRestoredPictureInPicture(isUnplugged: Bool) -> Bool {
        defer { restoringPictureInPicture = false }
        return restoringPictureInPicture && requested && !isUnplugged
    }
    func shouldCheckPower(inForeground: Bool) -> Bool { inForeground || requested }
    @discardableResult
    mutating func stop(pictureInPicturePending: Bool = false) -> Bool {
        let beganClosing = pictureInPicturePending && !stopping
        restoringPictureInPicture = false
        requested = false
        stopping = pictureInPicturePending
        return beganClosing
    }
    mutating func didStopPictureInPicture() { stopping = false }
}
