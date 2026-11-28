import Foundation

/// In-memory `FileSystem` for tests. Serves listings from a `MockNode` tree mounted at
/// `rootPath`, and can fail chosen directories with a POSIX error to exercise warnings.
public struct MockFileSystem: FileSystem {
    public let root: MockNode
    /// The absolute path the tree's root is served at. Scans must start at or under it.
    public let rootPath: String
    /// Directories (by absolute path) whose listing throws the given error.
    public let errorsToInject: [String: POSIXErrorCode]

    /// A file system serving `root` at `rootPath`, failing the listings in `errorsToInject`.
    public init(
        root: MockNode,
        rootPath: String = "/var/mock/root",
        errorsToInject: [String: POSIXErrorCode] = [:]
    ) {
        self.root = root
        self.rootPath = rootPath
        self.errorsToInject = errorsToInject
    }

    /// A lister over this tree; mock listers hold no state, so any number can share it.
    public func makeLister() -> any DirectoryLister {
        MockLister(fileSystem: self)
    }

    /// The node at an absolute path, or nil when the path is outside the tree.
    func node(at path: String) -> MockNode? {
        guard path == rootPath || path.hasPrefix(rootPath == "/" ? "/" : rootPath + "/") else { return nil }
        let relative = path.dropFirst(rootPath.count)
        var node = root
        for component in relative.split(separator: "/") {
            guard let child = node.children.first(where: { $0.name == component }) else { return nil }
            node = child
        }
        return node
    }
}

/// Answers listings from a `MockFileSystem`, failing the way the live lister does.
final class MockLister: DirectoryLister {
    let fileSystem: MockFileSystem

    /// A lister reading from `fileSystem`.
    init(fileSystem: MockFileSystem) {
        self.fileSystem = fileSystem
    }

    /// The children of the node at `path`, or the injected error, ENOENT or ENOTDIR.
    func list(_ path: String) throws -> [DirEntry] {
        if let code = fileSystem.errorsToInject[path] { throw POSIXError(code) }
        guard let node = fileSystem.node(at: path) else { throw POSIXError(.ENOENT) }
        guard node.kind == .directory else { throw POSIXError(.ENOTDIR) }
        return node.children.map(\.entry)
    }

    /// The entry of the node at `path` itself, or ENOENT.
    func info(_ path: String) throws -> DirEntry {
        guard let node = fileSystem.node(at: path) else { throw POSIXError(.ENOENT) }
        return node.entry
    }
}

/// One node of a mock tree: its listing entry plus children for directories.
public struct MockNode: Sendable {
    public let entry: DirEntry
    public let children: [MockNode]

    public var name: String { entry.name }
    public var kind: DirEntry.Kind { entry.kind }

    /// A node from a ready-made entry, for shapes the builders below don't cover.
    public init(entry: DirEntry, children: [MockNode] = []) {
        self.entry = entry
        self.children = children
    }

    /// A plain directory holding `children`.
    public static func directory(_ name: String, modificationTime: Int32 = 0, children: [MockNode] = []) -> MockNode {
        MockNode(entry: DirEntry(name: name, kind: .directory, modificationTime: modificationTime), children: children)
    }

    /// A directory with another filesystem mounted on it.
    public static func mountPoint(_ name: String, children: [MockNode] = []) -> MockNode {
        MockNode(entry: DirEntry(name: name, kind: .directory, isMountPoint: true), children: children)
    }

    /// A regular file on device 1; hardlinked copies share a `fileID` and have `linkCount` above 1.
    public static func file(
        _ name: String,
        size: Int64,
        modificationTime: Int32 = 0,
        fileID: UInt64 = 0,
        linkCount: UInt32 = 1,
        mayShareBlocks: Bool = false
    ) -> MockNode {
        MockNode(entry: DirEntry(
            name: name, kind: .file, allocatedSize: size, modificationTime: modificationTime,
            deviceID: 1, fileID: fileID, linkCount: linkCount, mayShareBlocks: mayShareBlocks
        ))
    }

    /// A symbolic link. The scan never follows one.
    public static func symlink(_ name: String) -> MockNode {
        MockNode(entry: DirEntry(name: name, kind: .symlink))
    }

    /// An entry whose attributes failed to read, the way getattrlistbulk(2) reports one:
    /// a name and an error, with no type or size.
    public static func unreadable(_ name: String, error: POSIXErrorCode = .EACCES) -> MockNode {
        MockNode(entry: DirEntry(name: name, kind: .other, readError: error.rawValue))
    }
}
