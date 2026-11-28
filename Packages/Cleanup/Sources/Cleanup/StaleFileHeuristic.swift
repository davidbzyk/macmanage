import Foundation
import Scanner

/// Stale-file filter. Pure function over a `TreeSnapshot` using mtime + size only.
public struct StaleFileCriteria: Sendable, Equatable {
    public var minAgeDays: Int
    /// Files under the scan's fold size (`ScanEngine.defaultFoldBelowBytes`) have no records
    /// of their own, so a value below it finds nothing more.
    public var minSizeBytes: Int64

    /// Criteria for files at least `minAgeDays` old and `minSizeBytes` large.
    public init(
        minAgeDays: Int = 365,
        minSizeBytes: Int64 = 1_000_000
    ) {
        self.minAgeDays = minAgeDays
        self.minSizeBytes = minSizeBytes
    }
}

public struct StaleFileResult: Sendable, Equatable {
    public let nodeRef: NodeRef
    public let name: String
    public let allocatedSize: Int64
    public let mtime: Int32
    public let ageDays: Int

    public init(nodeRef: NodeRef, name: String, allocatedSize: Int64, mtime: Int32, ageDays: Int) {
        self.nodeRef = nodeRef
        self.name = name
        self.allocatedSize = allocatedSize
        self.mtime = mtime
        self.ageDays = ageDays
    }
}

public struct StaleFileHeuristic: Sendable {
    public init() {}

    /// Snapshot-only filter (no xattr reads). Files older than `criteria.minAgeDays` AND
    /// larger than `criteria.minSizeBytes`.
    public func filter(
        in snapshot: TreeSnapshot,
        criteria: StaleFileCriteria = StaleFileCriteria(),
        now: Date = Date()
    ) -> [StaleFileResult] {
        let nowSeconds = Int32(now.timeIntervalSince1970)
        let minAgeSeconds = Int32(criteria.minAgeDays) * 86400

        var results: [StaleFileResult] = []
        snapshot.walkNodes { ref in
            let record = snapshot.record(at: ref)
            // A package counts as one stale item. Other folders are skipped.
            let isPackage = NodeFlags.has(NodeFlags.isPackage, in: record.flags) && ref != snapshot.rootRef
            if NodeFlags.has(NodeFlags.isDirectory, in: record.flags) && !isPackage { return }
            if NodeFlags.has(NodeFlags.isSymlink, in: record.flags) { return }
            if NodeFlags.has(NodeFlags.isHardlinkSecondary, in: record.flags) { return }
            if record.allocatedSize < criteria.minSizeBytes { return }
            // A package's date is the newest date anywhere inside it, since editing a file inside
            // leaves the folder's own date alone. The scan's bottom-up pass sets it before freezing
            // the one snapshot it publishes, and no other code builds a snapshot with records.
            // Age check: 0 mtime is "unknown" — exclude.
            if record.mtime == 0 { return }
            let ageSeconds = nowSeconds - record.mtime
            if ageSeconds < minAgeSeconds { return }
            results.append(StaleFileResult(
                nodeRef: ref,
                name: snapshot.name(record.nameRef),
                allocatedSize: record.allocatedSize,
                mtime: record.mtime,
                ageDays: Int(ageSeconds / 86400)
            ))
        }
        return results.sorted { $0.allocatedSize > $1.allocatedSize }
    }
}
