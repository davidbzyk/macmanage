import Foundation
@testable import Scanner

/// Builders for `MockFileSystem` fixtures used across scan-engine tests.
enum Fixtures {

    /// A tiny tree:
    ///
    ///   root/                 (dir)
    ///   ├── a.txt             100 bytes
    ///   ├── b.txt             200 bytes
    ///   └── sub/              (dir)
    ///       └── c.txt         300 bytes
    ///
    /// Root size after aggregation: 600 bytes (100 + 200 + 300).
    static func smallTree() -> MockFileSystem {
        let tree = MockNode.directory("root", children: [
            .file("a.txt", size: 100),
            .file("b.txt", size: 200),
            .directory("sub", children: [
                .file("c.txt", size: 300),
            ]),
        ])
        return MockFileSystem(root: tree)
    }

    /// `a.txt` and `sub/b.txt` are one file under two names (same device and file ID, 2 links);
    /// the first one the walk meets counts and the other is a zero-size hardlink secondary.
    static func hardlinkTree() -> MockFileSystem {
        let tree = MockNode.directory("root", children: [
            .file("a.txt", size: 1000, fileID: 42, linkCount: 2),
            .directory("sub", children: [
                .file("b.txt", size: 1000, fileID: 42, linkCount: 2),
            ]),
            .file("c.txt", size: 500, fileID: 7),
        ])
        return MockFileSystem(root: tree)
    }

    /// Tree containing a symbolic link. The symlink is a zero-size, non-traversed leaf.
    static func symlinkTree() -> MockFileSystem {
        let tree = MockNode.directory("root", children: [
            .file("real.txt", size: 100),
            .symlink("alias-to-real"),
        ])
        return MockFileSystem(root: tree)
    }

    /// `folders` folders of `filesPerFolder` files each, every file `fileSize` bytes.
    static func wideTree(folders: Int, filesPerFolder: Int, fileSize: Int64 = 1024) -> MockFileSystem {
        let children = (0..<folders).map { folder in
            MockNode.directory("d\(folder)", children: (0..<filesPerFolder).map {
                .file("f\($0).bin", size: fileSize)
            })
        }
        return MockFileSystem(root: .directory("root", children: children))
    }

    /// Deep tree used for cancellation tests — large enough that the scan can't finish
    /// instantly, giving Task.cancel() a chance to land mid-traversal.
    static func deepTree(depth: Int, filesPerLevel: Int) -> MockFileSystem {
        func build(level: Int) -> [MockNode] {
            if level == 0 { return [] }
            var nodes: [MockNode] = []
            for i in 0..<filesPerLevel {
                nodes.append(.file("f\(i).bin", size: 100))
            }
            nodes.append(.directory("level\(level)", children: build(level: level - 1)))
            return nodes
        }
        return MockFileSystem(root: .directory("root", children: build(level: depth)))
    }

    /// The path `MockFileSystem` serves its tree at by default.
    static func mockRoot() -> URL {
        URL(fileURLWithPath: "/var/mock/root")
    }

    /// An engine for exact per-file assertions: nothing is folded, and the volume layout
    /// of the machine running the tests is not used.
    static func engine(
        _ fs: MockFileSystem,
        foldBelowBytes: Int64 = 0,
        workerCount: Int = 4,
        publishCountThreshold: Int = ScanEngine.defaultPublishCountThreshold,
        publishIntervalMillis: Int = ScanEngine.defaultPublishIntervalMillis,
        volumeLayout: VolumeLayout = .none
    ) -> ScanEngine {
        ScanEngine(
            fileSystem: fs,
            publishCountThreshold: publishCountThreshold,
            publishIntervalMillis: publishIntervalMillis,
            foldBelowBytes: foldBelowBytes,
            workerCount: workerCount,
            volumeLayout: volumeLayout
        )
    }
}

extension TreeSnapshot {
    /// The child of `parent` with this name, if any.
    func child(_ name: String, of parent: NodeRef) -> NodeRef? {
        children(of: parent).first { self.name(record(at: $0).nameRef) == name }
    }

    /// The node at a slash-separated path below the root, e.g. `"sub/c.txt"`.
    func node(at path: String) -> NodeRef? {
        var ref = rootRef
        for component in path.split(separator: "/") {
            guard let next = child(String(component), of: ref) else { return nil }
            ref = next
        }
        return ref
    }

    /// Every record's path below the root mapped to its size. Used to compare two scans.
    func sizesByPath() -> [String: Int64] {
        var result: [String: Int64] = [:]
        var stack: [(NodeRef, String)] = [(rootRef, "")]
        while let (ref, path) = stack.popLast() {
            result[path] = record(at: ref).allocatedSize
            for child in children(of: ref) {
                stack.append((child, path + "/" + name(record(at: child).nameRef)))
            }
        }
        return result
    }
}
