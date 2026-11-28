import Foundation

/// Per-filesystem-node record. Designed to be small (~32 bytes) so a 10M-file scan
/// holds in ~320 MB of resident memory. Stored in `Segment`s via `TreeStore`.
///
/// Sibling links use a singly-linked-list convention: `firstChildRef` + `nextSiblingRef`.
/// Tree traversal walks children by descending into `firstChildRef`, then iterating
/// `nextSiblingRef` until hitting `NodeRef.invalid`.
public struct NodeRecord: Sendable, Equatable {
    /// Reference to the parent node. `NodeRef.invalid` for the root.
    public let parentRef: NodeRef

    /// Reference to the first child. `NodeRef.invalid` for leaves.
    public var firstChildRef: NodeRef

    /// Reference to the next sibling. `NodeRef.invalid` for the last sibling.
    public var nextSiblingRef: NodeRef

    /// Interned name for this node.
    public let nameRef: NameRef

    /// Allocated size in bytes (size on disk). For directories, summed over readable descendants
    /// as enumeration proceeds. Hardlink secondaries contribute 0 to parents.
    public var allocatedSize: Int64

    /// Last modification time, seconds since epoch. `0` if unavailable. After a scan a folder holds
    /// the newest time anywhere inside it.
    public var mtime: Int32

    /// Bitfield. See `NodeFlags`.
    public var flags: UInt8

    /// Reserved padding to keep the layout stride at 32 bytes (8 + 8 + 8 + 8 + 8 + 4 + 1 + 3 = 48
    /// without packing; with 8-byte field grouping a real struct will round to 32 if we use
    /// (Int32, Int32) pairs and Int64 carefully. We document the *intent* of 32 bytes; Swift's
    /// `MemoryLayout` will report the actual stride.)
    public init(
        parentRef: NodeRef,
        firstChildRef: NodeRef,
        nextSiblingRef: NodeRef,
        nameRef: NameRef,
        allocatedSize: Int64,
        mtime: Int32,
        flags: UInt8
    ) {
        self.parentRef = parentRef
        self.firstChildRef = firstChildRef
        self.nextSiblingRef = nextSiblingRef
        self.nameRef = nameRef
        self.allocatedSize = allocatedSize
        self.mtime = mtime
        self.flags = flags
    }
}

/// Bitfield flags packed into `NodeRecord.flags`. Stored as a plain `UInt8` (not an `OptionSet`
/// inside the record itself) so `NodeRecord` keeps its `Equatable` synthesis and value-type
/// simplicity. Use these constants when reading or writing.
public enum NodeFlags {
    public static let isDirectory: UInt8         = 1 << 0
    public static let isSymlink: UInt8           = 1 << 1
    public static let isHardlinkSecondary: UInt8 = 1 << 2
    public static let isUnreadable: UInt8        = 1 << 3
    public static let isPackage: UInt8           = 1 << 4
    public static let mayBeAPFSClone: UInt8      = 1 << 5
    /// A synthetic leaf standing for every file in its folder below the scan's fold size.
    /// It has no path of its own: never trash it, open it, or hash it.
    public static let isAggregate: UInt8         = 1 << 6
    /// Another volume's root, a mount point the scan did not enter. It is recorded at size 0 so the
    /// tree still lists it, as a separate volume.
    public static let isOtherVolume: UInt8       = 1 << 7

    public static func has(_ flag: UInt8, in value: UInt8) -> Bool {
        (value & flag) != 0
    }

    public static func setting(_ flag: UInt8, in value: UInt8) -> UInt8 {
        value | flag
    }
}
