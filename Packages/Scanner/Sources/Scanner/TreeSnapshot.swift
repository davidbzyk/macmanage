import Foundation

/// Immutable, `Sendable` snapshot of a `TreeStore` at a moment in time. Visualization layout
/// functions, the Inspector, the breadcrumb, and the Trash flow all consume `TreeSnapshot`
/// values — never `TreeStore` itself. This is the architectural boundary that keeps the
/// scan engine non-isolated and the UI on `@MainActor`.
///
/// Snapshot creation cost is O(active segment), not O(N). See `TreeStore.freeze()` and
/// `docs/Architecture.md` for the rationale.
public struct TreeSnapshot: Sendable {
    /// Frozen segments at snapshot time. Sharing these is free — `Segment` is `Sendable`
    /// and frozen segments never mutate. The engine's subsequent rollovers extend its own
    /// `frozenSegments` list; this snapshot keeps the prefix it captured.
    public let frozenSegments: [Segment]

    /// Defensive copy of the active segment at snapshot time. Engine appends after the
    /// snapshot was taken do not affect this copy — they happen on the engine's separate
    /// `activeSegment` value.
    public let activeCopy: Segment

    /// Root of the tree at snapshot time. `NodeRef.invalid` if the scan has not appended
    /// the root yet (extremely-early snapshot).
    public let rootRef: NodeRef

    /// Aggregate counters at snapshot time.
    public let totalRecords: Int
    public let totalAllocatedBytes: Int64

    /// Absolute filesystem path of the scan root (e.g. "/Users/test/Downloads"). Copied from
    /// `TreeStore.rootPath` at freeze time. Empty when unset (e.g. tests that build snapshots
    /// directly without seeding a root path). `url(for:in:)` uses this to reconstruct absolute
    /// URLs while the root node's display name stays the folder's short name.
    public let rootPath: String

    /// Scan generation copied from the originating `TreeStore`. Distinct per scan, so a cached
    /// set of `NodeRef`s can be checked against the current snapshot before being acted on.
    public let generation: UInt64

    public init(
        frozenSegments: [Segment],
        activeCopy: Segment,
        rootRef: NodeRef,
        totalRecords: Int,
        totalAllocatedBytes: Int64,
        rootPath: String = "",
        generation: UInt64 = 0
    ) {
        self.frozenSegments = frozenSegments
        self.activeCopy = activeCopy
        self.rootRef = rootRef
        self.totalRecords = totalRecords
        self.totalAllocatedBytes = totalAllocatedBytes
        self.rootPath = rootPath
        self.generation = generation
    }

    /// `true` if there are no records yet.
    public var isEmpty: Bool {
        totalRecords == 0
    }

    /// Read a record. Resolves the `NodeRef`'s `segmentIndex` to the right segment
    /// (frozen or active-copy), then indexes into its records.
    public func record(at ref: NodeRef) -> NodeRecord {
        precondition(ref.isValid, "Cannot read an invalid NodeRef from a snapshot")
        let segment = segment(at: ref.segmentIndex)
        precondition(Int(ref.recordIndex) < segment.records.count, "NodeRef \(ref) out of bounds")
        return segment.records[Int(ref.recordIndex)]
    }

    /// Read a name.
    public func name(_ ref: NameRef) -> String {
        precondition(ref.isValid, "Cannot read an invalid NameRef from a snapshot")
        return segment(at: ref.segmentIndex).name(ref)
    }

    /// Return the children of a node as `NodeRef`s by walking the sibling chain from
    /// `firstChildRef`. Empty when the node is a leaf.
    public func children(of ref: NodeRef) -> [NodeRef] {
        guard ref.isValid else { return [] }
        let parent = record(at: ref)
        var result: [NodeRef] = []
        var cursor = parent.firstChildRef
        while cursor.isValid {
            result.append(cursor)
            cursor = record(at: cursor).nextSiblingRef
        }
        return result
    }

    /// Number of children — cheaper than building the array when you only need a count.
    public func childCount(of ref: NodeRef) -> Int {
        guard ref.isValid else { return 0 }
        var count = 0
        var cursor = record(at: ref).firstChildRef
        while cursor.isValid {
            count += 1
            cursor = record(at: cursor).nextSiblingRef
        }
        return count
    }

    /// Total number of segments visible in this snapshot — frozen + 1 active-copy.
    public var segmentCount: Int {
        frozenSegments.count + 1
    }

    /// Resolve a segment index to its `Segment`. The active-copy lives at
    /// `frozenSegments.count`; lower indices are frozen segments.
    private func segment(at segmentIndex: Int32) -> Segment {
        let idx = Int(segmentIndex)
        if idx < frozenSegments.count {
            return frozenSegments[idx]
        } else if idx == frozenSegments.count {
            return activeCopy
        } else {
            preconditionFailure("Segment index \(idx) out of range for snapshot with \(frozenSegments.count) frozen + 1 active")
        }
    }
}
