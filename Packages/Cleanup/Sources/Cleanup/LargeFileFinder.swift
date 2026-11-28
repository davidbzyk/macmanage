import Foundation
import Scanner

/// Surface files at or above a size threshold from a `TreeSnapshot`. Pure function; no I/O.
/// Operates on the snapshot's in-memory state. Used by `LargeFilesView`.
public struct LargeFileResult: Sendable, Equatable {
    public let nodeRef: NodeRef
    public let name: String
    public let allocatedSize: Int64
    public let mtime: Int32
    public let isDirectory: Bool

    public init(nodeRef: NodeRef, name: String, allocatedSize: Int64, mtime: Int32, isDirectory: Bool) {
        self.nodeRef = nodeRef
        self.name = name
        self.allocatedSize = allocatedSize
        self.mtime = mtime
        self.isDirectory = isDirectory
    }
}

public struct LargeFileFinder: Sendable {
    public init() {}

    /// Files, packages (as one item) and optionally folders of at least `threshold` bytes under
    /// `from`, leaving out hardlink copies, symlinks and unreadable nodes.
    public func find(
        in snapshot: TreeSnapshot,
        from root: NodeRef? = nil,
        threshold: Int64 = 100_000_000,    // 100 MB; a value below the fold size finds nothing more
        includeDirectories: Bool = false
    ) -> [LargeFileResult] {
        let start = root ?? snapshot.rootRef
        guard start.isValid else { return [] }

        var results: [LargeFileResult] = []
        snapshot.walkNodes(from: start) { ref in
            let record = snapshot.record(at: ref)
            let isDir = NodeFlags.has(NodeFlags.isDirectory, in: record.flags)
            let isSymlink = NodeFlags.has(NodeFlags.isSymlink, in: record.flags)
            let isHardlinkSecondary = NodeFlags.has(NodeFlags.isHardlinkSecondary, in: record.flags)
            let isPackage = NodeFlags.has(NodeFlags.isPackage, in: record.flags)

            if !isSymlink && !isHardlinkSecondary && record.allocatedSize >= threshold {
                if !isDir || (isPackage && ref != start) || includeDirectories {
                    results.append(LargeFileResult(
                        nodeRef: ref,
                        name: snapshot.name(record.nameRef),
                        allocatedSize: record.allocatedSize,
                        mtime: record.mtime,
                        isDirectory: isDir
                    ))
                }
            }
        }
        // Sort by size descending by default; callers can re-sort cheaply.
        return results.sorted { $0.allocatedSize > $1.allocatedSize }
    }
}
