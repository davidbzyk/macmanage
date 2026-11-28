import Foundation

/// The scan's record store: frozen `Segment`s plus one active segment, so a snapshot never copies
/// the whole tree (see `docs/Architecture.md`). Not `Sendable` or thread-safe: the engine locks it.
public final class TreeStore {
    /// Records-per-segment cap. 64K records × ~32 bytes ≈ 2 MB per segment, which bounds the
    /// per-snapshot defensive-copy cost. Tunable; see `Segment` for the trade-off.
    public static let defaultSegmentCapacity: Int32 = 65_536

    public let segmentCapacity: Int32
    public private(set) var frozenSegments: [Segment]
    public private(set) var activeSegment: Segment

    /// Cross-segment name intern lookup. Maps the name string to the `NameRef` that first
    /// interned it. Stays alive across segment rollovers — the same `Documents` name can
    /// resolve to a `NameRef` pointing into segment 0 even after the active segment has
    /// rolled over to segment 5.
    private var nameMap: [String: NameRef]

    /// Aggregate counters maintained as appends land. Used by `ScanProgress` and by the
    /// `Snapshot` to avoid having to walk the whole tree for totals.
    public private(set) var totalRecords: Int = 0
    public private(set) var totalAllocatedBytes: Int64 = 0

    /// Set once when the root record is appended; the snapshot needs to know which `NodeRef`
    /// is the root.
    public private(set) var rootRef: NodeRef = .invalid

    /// Absolute filesystem path of the scan root, set by `ScanEngine` when the scan starts.
    /// Carried onto every `TreeSnapshot` so `url(for:in:)` can reconstruct absolute URLs
    /// without storing the absolute path as the root node's *display* name (which must stay
    /// the folder's short name, e.g. "Downloads"). Empty until set.
    public var rootPath: String = ""

    /// Monotonic scan generation. A fresh `TreeStore` (i.e. a new scan) gets a distinct value
    /// so consumers can detect that a cached result (e.g. duplicate-detection NodeRefs) belongs
    /// to a stale snapshot and must not be acted on.
    public let generation: UInt64

    public init(segmentCapacity: Int32 = TreeStore.defaultSegmentCapacity) {
        precondition(segmentCapacity > 0, "Segment capacity must be positive")
        self.segmentCapacity = segmentCapacity
        self.frozenSegments = []
        self.activeSegment = Segment(segmentIndex: 0, capacity: segmentCapacity)
        self.nameMap = [:]
        self.generation = TreeStore.nextGeneration()
    }

    private static let generationLock = NSLock()
    // Access is always guarded by `generationLock`, so the mutable global is safe under Swift 6
    // strict concurrency. `nonisolated(unsafe)` documents that the synchronization is external.
    nonisolated(unsafe) private static var generationCounter: UInt64 = 0
    private static func nextGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        generationCounter &+= 1
        return generationCounter
    }

    /// Append a record. If the active segment is full, it is frozen (moved into
    /// `frozenSegments`) and a new active segment begins before the append lands.
    /// Returns the `NodeRef` of the newly-appended record.
    @discardableResult
    public func appendRecord(_ record: NodeRecord) -> NodeRef {
        if activeSegment.isFull {
            rolloverActiveSegment()
        }
        let ref = activeSegment.appendRecord(record)
        totalRecords += 1
        totalAllocatedBytes += record.allocatedSize
        if !rootRef.isValid {
            rootRef = ref
        }
        return ref
    }

    /// Intern a name. Uses the cross-segment `nameMap` to avoid duplicating names across
    /// segments; if a name was first seen in a now-frozen segment, the `NameRef` returned
    /// here will point into that frozen segment. This is intentional — `TreeSnapshot.name(_:)`
    /// resolves names by following the `NameRef`'s `segmentIndex` to the right segment.
    @discardableResult
    public func internName(_ name: String) -> NameRef {
        if let existing = nameMap[name] {
            return existing
        }
        let ref = activeSegment.appendName(name)
        nameMap[name] = ref
        return ref
    }

    /// Mutate a record that may live in the active segment OR a frozen segment.
    ///
    /// Mutating a frozen segment is **only** allowed during scan-time aggregation (e.g.,
    /// rolling up `allocatedSize` from a child into its parent). It does **not** invalidate
    /// any `TreeSnapshot` that was frozen before the mutation, because frozen `Segment`s are
    /// value types — each snapshot already holds its own snapshot-time copy of the segment's
    /// records (via Swift's CoW). Mutating the engine's view of the frozen segment triggers
    /// a one-time copy on the engine side, leaving every published snapshot untouched.
    ///
    /// This is the load-bearing reason the design works: the engine sees its own evolving
    /// view; published snapshots see the moment they were frozen.
    public func mutateRecord(at ref: NodeRef, _ transform: (inout NodeRecord) -> Void) {
        precondition(ref.isValid, "Cannot mutate an invalid NodeRef")
        if ref.segmentIndex == activeSegment.segmentIndex {
            activeSegment.mutateRecord(at: ref.recordIndex, transform)
        } else {
            let frozenIdx = Int(ref.segmentIndex)
            precondition(frozenIdx < frozenSegments.count, "Frozen segment \(frozenIdx) does not exist")
            frozenSegments[frozenIdx].mutateRecord(at: ref.recordIndex, transform)
        }
    }

    /// Read a record from the appropriate segment.
    public func record(at ref: NodeRef) -> NodeRecord {
        precondition(ref.isValid, "Cannot read an invalid NodeRef")
        if ref.segmentIndex == activeSegment.segmentIndex {
            return activeSegment.records[Int(ref.recordIndex)]
        } else {
            return frozenSegments[Int(ref.segmentIndex)].records[Int(ref.recordIndex)]
        }
    }

    /// Resolve a name reference, regardless of which segment originated it.
    public func name(_ ref: NameRef) -> String {
        precondition(ref.isValid, "Cannot read an invalid NameRef")
        if ref.segmentIndex == activeSegment.segmentIndex {
            return activeSegment.name(ref)
        } else {
            return frozenSegments[Int(ref.segmentIndex)].name(ref)
        }
    }

    /// Publish a snapshot. Frozen segments are shared by value-reference (immutable, so
    /// Swift's CoW makes this free); the active segment is defensively copied (~2 MB max,
    /// bounded by capacity, independent of total tree size).
    public func freeze() -> TreeSnapshot {
        TreeSnapshot(
            frozenSegments: frozenSegments,
            activeCopy: activeSegment,
            rootRef: rootRef,
            totalRecords: totalRecords,
            totalAllocatedBytes: totalAllocatedBytes,
            rootPath: rootPath,
            generation: generation
        )
    }

    /// Set each folder's size to the total under it and its date to the newest date inside it.
    /// Sizes are zeroed first and a folder's own date is the floor, so a rerun changes nothing.
    public func aggregateBottomUp() {
        forEachRef(reversed: false) { ref in
            if NodeFlags.has(NodeFlags.isDirectory, in: record(at: ref).flags) {
                mutateRecord(at: ref) { $0.allocatedSize = 0 }
            }
        }
        // Children are appended after their parents, so walking backwards finishes every folder's
        // contents before the folder itself is added to its own parent.
        forEachRef(reversed: true) { ref in
            let child = record(at: ref)
            // Symlinks and hardlink copies count toward the folder's date too: a new symlink has
            // already moved its folder's own date, and a hardlink copy carries the date of the
            // file it shares, which did change in this folder.
            guard child.parentRef.isValid else { return }
            mutateRecord(at: child.parentRef) {
                $0.allocatedSize += child.allocatedSize
                $0.mtime = max($0.mtime, child.mtime)
            }
        }
    }

    /// Visit every record's ref in append order, or last record first when `reversed`.
    private func forEachRef(reversed: Bool, _ body: (NodeRef) -> Void) {
        let lastSegment = frozenSegments.count
        for s in 0...lastSegment {
            let segmentIndex = reversed ? lastSegment - s : s
            let count = segmentIndex == lastSegment ? activeSegment.count : frozenSegments[segmentIndex].count
            for r in 0..<count {
                let recordIndex = reversed ? count - 1 - r : r
                body(NodeRef(segmentIndex: Int32(segmentIndex), recordIndex: Int32(recordIndex)))
            }
        }
    }

    /// Approximate resident memory footprint across all segments.
    public var estimatedBytes: Int {
        let frozen = frozenSegments.reduce(0) { $0 + $1.estimatedBytes }
        return frozen + activeSegment.estimatedBytes
    }

    /// Move the current active segment into `frozenSegments` and start a new active segment.
    /// Internal — called by `appendRecord` when the active segment fills.
    private func rolloverActiveSegment() {
        frozenSegments.append(activeSegment)
        activeSegment = Segment(
            segmentIndex: Int32(frozenSegments.count),
            capacity: segmentCapacity
        )
    }
}
