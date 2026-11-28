import Foundation

/// Opaque indirection into a `TreeSnapshot`. A `NodeRef` is a (segmentIndex, recordIndex) pair
/// — small (8 bytes), `Sendable`, value-typed, and `Hashable`. The UI receives `NodeRef`s
/// from layout algorithms and passes them back to the snapshot for record lookup; it never
/// dereferences the internal indices itself.
///
/// A `NodeRef.invalid` represents "no such node" — used for the parent of the root, the
/// `firstChild` of a leaf, and the `nextSibling` of the last sibling.
public struct NodeRef: Sendable, Hashable {
    public let segmentIndex: Int32
    public let recordIndex: Int32

    public init(segmentIndex: Int32, recordIndex: Int32) {
        self.segmentIndex = segmentIndex
        self.recordIndex = recordIndex
    }

    public static let invalid = NodeRef(segmentIndex: -1, recordIndex: -1)

    public var isValid: Bool {
        segmentIndex >= 0 && recordIndex >= 0
    }
}

/// A reference into a `Segment`'s name pool. Like `NodeRef`, it's a (segmentIndex, nameIndex)
/// pair so names can live in the segment that introduced them — segments are independently
/// shippable, and a `TreeSnapshot` composed of frozen segments + an active copy never needs
/// to mutate a global name table.
public struct NameRef: Sendable, Hashable {
    public let segmentIndex: Int32
    public let nameIndex: Int32

    public init(segmentIndex: Int32, nameIndex: Int32) {
        self.segmentIndex = segmentIndex
        self.nameIndex = nameIndex
    }

    public static let invalid = NameRef(segmentIndex: -1, nameIndex: -1)

    public var isValid: Bool {
        segmentIndex >= 0 && nameIndex >= 0
    }
}
