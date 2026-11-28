import Foundation

/// Identity of a file on disk: its device plus its file ID (inode number).
public struct HardlinkKey: Hashable, Sendable {
    public let deviceID: Int32
    public let fileID: UInt64

    /// The key for the file with `fileID` on device `deviceID`.
    public init(deviceID: Int32, fileID: UInt64) {
        self.deviceID = deviceID
        self.fileID = fileID
    }
}

/// First-seen-wins hardlink dedup, consulted only for files with more than one link. Not
/// thread-safe: the engine calls it under its scan lock.
public final class InodeDedup {
    /// Whether a sighting adds its bytes to the totals.
    public enum Decision: Equatable {
        case count
        case skipForTotals
    }

    private var seen: Set<HardlinkKey> = []

    /// An empty dedup set, one per scan.
    public init() {}

    /// `.count` the first time `key` is seen, `.skipForTotals` every time after.
    public func shouldCount(_ key: HardlinkKey) -> Decision {
        seen.insert(key).inserted ? .count : .skipForTotals
    }

    /// Number of distinct hardlinked files seen.
    public var uniqueCount: Int { seen.count }
}
