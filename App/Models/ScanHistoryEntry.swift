import Foundation
import Scanner

/// One cached scan in the recent-scans LRU. Caps at `AppSettings.maxCachedScans`.
public struct ScanHistoryEntry: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let rootURL: URL
    public let scannedAt: Date
    public let volumeUUID: String?
    public let snapshot: TreeSnapshot

    public init(
        rootURL: URL,
        scannedAt: Date = Date(),
        volumeUUID: String? = nil,
        snapshot: TreeSnapshot
    ) {
        self.id = UUID()
        self.rootURL = rootURL
        self.scannedAt = scannedAt
        self.volumeUUID = volumeUUID
        self.snapshot = snapshot
    }

    public static func == (lhs: ScanHistoryEntry, rhs: ScanHistoryEntry) -> Bool {
        lhs.id == rhs.id
    }
}
