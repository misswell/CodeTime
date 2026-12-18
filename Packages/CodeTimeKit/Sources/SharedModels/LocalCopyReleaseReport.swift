import Foundation

public struct LocalCopyReleaseReport: Sendable, Equatable {
    public var scanned = 0
    public var released = 0
    public var releasedBytes: Int64 = 0
    public var alreadyReleased = 0
    public var skippedNotUploaded = 0
    public var skippedInUse = 0
    public var awaitingRelease = 0
    public var failed = 0

    public init() {}

    public var isComplete: Bool { failed == 0 && awaitingRelease == 0 }
}
