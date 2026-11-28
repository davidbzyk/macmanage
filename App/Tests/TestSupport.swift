import Foundation
import Scanner
@testable import MacManage

/// Shared helpers for the MacManage app test target.
enum TestSupport {
    /// Build a linear path tree (root → child → grandchild …) inside a `TreeStore` and freeze
    /// it. `names` are the *display* names from the scan root downward (e.g. ["Downloads",
    /// "sub", "file.txt"]). `rootPath` is the absolute path seeded by ScanEngine in production.
    /// Returns the snapshot plus the `NodeRef` of every node in `names` order.
    static func linearTree(names: [String], rootPath: String) -> (TreeSnapshot, [NodeRef]) {
        precondition(!names.isEmpty)
        let store = TreeStore()
        store.rootPath = rootPath

        var refs: [NodeRef] = []
        var parent: NodeRef = .invalid
        for name in names {
            let nameRef = store.internName(name)
            let ref = store.appendRecord(NodeRecord(
                parentRef: parent,
                firstChildRef: .invalid,
                nextSiblingRef: .invalid,
                nameRef: nameRef,
                allocatedSize: 0,
                mtime: 1_716_000_000,
                flags: 0
            ))
            // Link parent → child so the tree is navigable both directions if needed.
            if parent.isValid {
                store.mutateRecord(at: parent) { $0.firstChildRef = ref }
            }
            refs.append(ref)
            parent = ref
        }
        return (store.freeze(), refs)
    }
}

/// In-memory `TrashBackend` for deterministic delete tests; never touches the disk.
/// `failPaths` (by `URL.path`) force a failure for specific URLs to exercise partial failures.
final class MockTrashBackend: TrashBackend, @unchecked Sendable {
    private let lock = NSLock()
    /// Every URL the backend was asked to delete, in call order.
    private(set) var deleted: [URL] = []
    /// Paths that fail with `.permissionDenied` instead of deleting.
    let failPaths: Set<String>

    /// A backend that fails only for `failPaths`.
    init(failPaths: Set<String> = []) {
        self.failPaths = failPaths
    }

    /// Records `url` and reports success, or a failure when its path is in `failPaths`.
    func trash(_ url: URL) -> TrashOutcome {
        lock.lock(); defer { lock.unlock() }
        if failPaths.contains(url.path) {
            return TrashOutcome(originalURL: url,
                                result: .failure(reason: .permissionDenied, localizedDescription: "mock failure"))
        }
        deleted.append(url)
        return TrashOutcome(originalURL: url, result: .success)
    }
}

