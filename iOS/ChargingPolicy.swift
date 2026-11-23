import Foundation

enum BatteryReading {
    static func percentageText(_ level: Float) -> String {
        guard level.isFinite, (0...1).contains(level) else { return L("Battery unknown") }
        return "\(Int((level * 100).rounded()))%"
    }
}

struct ChargingPolicy {
    private static let pictureInPictureStartTimeout: TimeInterval = 6
    private(set) var requested = false
    private(set) var stopping = false
    private var restoringPictureInPicture = false
    private var pictureInPictureStartDeadline: TimeInterval?
    mutating func start(powered: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !stopping else { return false }
        if requested { return true }
        guard powered else { return false }
        requested = true
        pictureInPictureStartDeadline = now + Self.pictureInPictureStartTimeout
        return true
    }
    func shouldStopForUnplug(isUnplugged: Bool, pictureInPicturePending: Bool) -> Bool {
        isUnplugged && !stopping && (requested || pictureInPicturePending)
    }
    mutating func willRestorePictureInPicture() {
        restoringPictureInPicture = requested && !stopping
    }
    mutating func shouldReopenRestoredPictureInPicture(isUnplugged: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        defer { restoringPictureInPicture = false }
        guard restoringPictureInPicture, requested, !isUnplugged else { return false }
        pictureInPictureStartDeadline = now + Self.pictureInPictureStartTimeout
        return true
    }
    func pictureInPictureStartTimedOut(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let pictureInPictureStartDeadline else { return false }
        return now >= pictureInPictureStartDeadline
    }
    mutating func didStartPictureInPicture() { pictureInPictureStartDeadline = nil }
    func shouldCheckPower(inForeground: Bool) -> Bool { inForeground || requested }
    @discardableResult
    mutating func stop(pictureInPicturePending: Bool = false) -> Bool {
        let beganClosing = pictureInPicturePending && !stopping
        pictureInPictureStartDeadline = nil
        restoringPictureInPicture = false
        requested = false
        stopping = pictureInPicturePending
        return beganClosing
    }
    mutating func didStopPictureInPicture() { stopping = false }
}
