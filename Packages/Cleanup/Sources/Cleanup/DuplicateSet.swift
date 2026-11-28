import Foundation
import Scanner

/// One detected group of byte-identical files. `members[0]` is the elected **original** —
/// the member the UI marks "Original" and keeps; `members[1...]` are the trashable copies.
/// The detector elects the original via `orderOriginalFirst(_:)` rather than leaving it to
/// traversal order (which made the badge effectively random). Reclaimable bytes =
/// singleFileSize × (count - 1).
public struct DuplicateSet: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let members: [NodeRef]
    public let allocatedSizeEach: Int64

    public init(members: [NodeRef], allocatedSizeEach: Int64) {
        self.id = UUID()
        self.members = members
        self.allocatedSizeEach = allocatedSizeEach
    }

    public var reclaimableBytes: Int64 {
        allocatedSizeEach * Int64(max(0, members.count - 1))
    }

    public var memberCount: Int { members.count }

    /// Per-member facts needed to elect the original. Kept snapshot-free (just the name and
    /// mtime) so the election logic is a pure function, unit-testable without a `TreeSnapshot`.
    public struct MemberInfo: Sendable, Equatable {
        public let ref: NodeRef
        public let name: String
        public let mtime: Int32
        public init(ref: NodeRef, name: String, mtime: Int32) {
            self.ref = ref
            self.name = name
            self.mtime = mtime
        }
    }

    /// Order members so the most-likely original is first. Signals, in priority order:
    ///   1. **No Finder copy suffix.** `"movie.mp4"` outranks `"movie (1).mp4"` — macOS
    ///      appends ` (N)` to *copies*, so the un-suffixed name is the original.
    ///   2. **Lower copy number.** Among suffixed names, `(1)` precedes `(2)`.
    ///   3. **Older mtime.** Created earlier ⇒ more likely the source.
    ///   4. **Name, then ref.** Total, deterministic tiebreak (sort isn't stable).
    public static func orderOriginalFirst(_ members: [MemberInfo]) -> [NodeRef] {
        members.sorted { lhs, rhs in
            let lc = copyNumber(of: lhs.name)
            let rc = copyNumber(of: rhs.name)
            if (lc == nil) != (rc == nil) { return lc == nil }        // 1
            if let lc, let rc, lc != rc { return lc < rc }            // 2
            if lhs.mtime != rhs.mtime { return lhs.mtime < rhs.mtime } // 3
            if lhs.name != rhs.name { return lhs.name < rhs.name }     // 4a
            if lhs.ref.segmentIndex != rhs.ref.segmentIndex {
                return lhs.ref.segmentIndex < rhs.ref.segmentIndex
            }
            return lhs.ref.recordIndex < rhs.ref.recordIndex           // 4b
        }.map(\.ref)
    }

    /// Parses a Finder-style copy suffix ` (N)` sitting just before the extension.
    /// `"movie (1).mp4"` → 1; `"movie.mp4"` → nil; `"a (2).bin"` → 2.
    static func copyNumber(of name: String) -> Int? {
        // Strip a single trailing extension so "movie (1).mp4" reduces to stem "movie (1)".
        let stem: Substring
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            stem = name[name.startIndex..<dot]
        } else {
            stem = name[...]
        }
        guard stem.hasSuffix(")"),
              let open = stem.range(of: " (", options: .backwards) else { return nil }
        let inner = stem[open.upperBound..<stem.index(before: stem.endIndex)]
        guard !inner.isEmpty, inner.allSatisfy(\.isNumber) else { return nil }
        return Int(inner)
    }
}

/// Knobs for `DuplicateDetector`. The `includeAPFSCloneCandidates` default is `false`
/// because clones are already deduplicated by APFS — surfacing them as "duplicates"
/// confuses users (deleting a clone frees nothing until the last one goes).
public struct DupeCriteria: Sendable, Equatable {
    /// Files under the scan's fold size (`ScanEngine.defaultFoldBelowBytes`) have no records
    /// of their own, so a value below it finds nothing more.
    public var minFileSize: Int64
    public var excludePaths: [URL]
    public var includeAPFSCloneCandidates: Bool
    public var firstBlockHashBytes: Int

    public init(
        minFileSize: Int64 = 1_048_576,                 // 1 MB
        excludePaths: [URL] = [],
        includeAPFSCloneCandidates: Bool = false,
        firstBlockHashBytes: Int = HashService.defaultFirstBlockBytes
    ) {
        self.minFileSize = minFileSize
        self.excludePaths = excludePaths
        self.includeAPFSCloneCandidates = includeAPFSCloneCandidates
        self.firstBlockHashBytes = firstBlockHashBytes
    }
}
