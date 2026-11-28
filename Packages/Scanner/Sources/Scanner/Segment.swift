import Foundation

/// A `Segment` holds a fixed-capacity slice of `NodeRecord`s plus its own interned name pool.
/// Segments come in two states:
///
/// - **Active** — owned mutably by `TreeStore`; the engine appends new records here.
/// - **Frozen** — handed off to `TreeStore.frozenSegments` once it reaches capacity. Frozen
///   segments are `Sendable` value types that never mutate again; they can be shared with
///   any number of snapshots and consumers without copy cost.
///
/// `Segment` is a `Sendable` value type. Its `records` and `names` are CoW arrays — sharing
/// a frozen segment between a `TreeStore` and many `TreeSnapshot`s is free until something
/// mutates it (and frozen segments never do).
///
/// The active segment becomes a snapshot via a one-time defensive copy (`Segment.frozen()`),
/// which is the only allocation cost per snapshot regardless of total tree size. This is the
/// architectural answer to the doc-review's O(N²) CoW finding — appends to the engine's
/// active segment cannot CoW any frozen segment, and the snapshot's active-copy is a
/// value-independent struct that the engine never references again.
public struct Segment: Sendable {
    /// 0-based index into `TreeStore.frozenSegments` (or `TreeStore.activeSegmentIndex` while active).
    /// Used to construct `NodeRef`s and `NameRef`s pointing into this segment.
    public let segmentIndex: Int32

    /// Maximum records this segment can hold before being frozen.
    public let capacity: Int32

    /// The records. Append-only while active; immutable once frozen.
    public internal(set) var records: ContiguousArray<NodeRecord>

    /// Interned name pool for this segment.
    public internal(set) var names: [String]

    public init(segmentIndex: Int32, capacity: Int32) {
        self.segmentIndex = segmentIndex
        self.capacity = capacity
        self.records = ContiguousArray<NodeRecord>()
        self.records.reserveCapacity(Int(capacity))
        self.names = []
    }

    /// `true` when the segment cannot accept further appends.
    public var isFull: Bool {
        records.count >= Int(capacity)
    }

    /// Current record count.
    public var count: Int {
        records.count
    }

    /// Approximate memory footprint in bytes — records (stride × count) plus name pool
    /// (utf8 byte sum). Used by `TreeStore.estimatedBytes` for the memory-accounting test.
    public var estimatedBytes: Int {
        let recordBytes = records.count * MemoryLayout<NodeRecord>.stride
        let nameBytes = names.reduce(0) { $0 + $1.utf8.count + 16 } // 16 ≈ String header overhead
        return recordBytes + nameBytes
    }

    /// Append a record to this segment. Caller is responsible for ensuring the segment
    /// isn't full (`isFull == false`) — `TreeStore.appendRecord` handles rollover.
    @discardableResult
    mutating func appendRecord(_ record: NodeRecord) -> NodeRef {
        precondition(!isFull, "Segment is full; TreeStore must roll over")
        let recordIndex = Int32(records.count)
        records.append(record)
        return NodeRef(segmentIndex: segmentIndex, recordIndex: recordIndex)
    }

    /// Append a name the caller has already proven novel. O(1).
    ///
    /// The only production caller is `TreeStore.internName`, whose cross-segment `nameMap`
    /// is the authoritative dedup index: this method is reached *only* on a `nameMap` miss,
    /// which guarantees the name exists in no segment — so scanning `names` for an existing
    /// entry is dead work. (The previous `firstIndex(of:)` scan here was accidentally
    /// quadratic in unique names per segment and measured at ~92% of whole-scan CPU.)
    mutating func appendName(_ name: String) -> NameRef {
        let idx = Int32(names.count)
        names.append(name)
        return NameRef(segmentIndex: segmentIndex, nameIndex: idx)
    }

    /// Resolve a `NameRef` to a String. Caller must ensure the ref points into this segment.
    public func name(_ ref: NameRef) -> String {
        precondition(ref.segmentIndex == segmentIndex, "NameRef \(ref) not in segment \(segmentIndex)")
        precondition(Int(ref.nameIndex) < names.count, "NameRef \(ref) out of bounds")
        return names[Int(ref.nameIndex)]
    }

    /// Mutate an existing record by index. Used by `TreeStore` to update parent aggregation
    /// fields (e.g., `firstChildRef`, `nextSiblingRef`, `allocatedSize`) as descendants
    /// are appended. Only allowed on the active segment in `TreeStore`; frozen segments
    /// are accessed read-only.
    mutating func mutateRecord(at recordIndex: Int32, _ transform: (inout NodeRecord) -> Void) {
        precondition(Int(recordIndex) < records.count, "Record index \(recordIndex) out of bounds")
        transform(&records[Int(recordIndex)])
    }
}
