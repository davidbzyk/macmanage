import Foundation
import Testing
import Scanner
@testable import MacManage

@Suite("ScanSession.url(for:in:) — absolute URL reconstruction")
struct ScanSessionURLTests {

    @Test("Deep path reconstructs the full absolute URL from rootPath + descendants")
    func deepPathAbsoluteURL() {
        let (snapshot, refs) = TestSupport.linearTree(
            names: ["Downloads", "projects", "report.pdf"],
            rootPath: "/Users/test/Downloads"
        )
        let url = ScanSession.url(for: refs.last!, in: snapshot)
        #expect(url?.path == "/Users/test/Downloads/projects/report.pdf")
    }

    @Test("Non-root scan root yields an absolute path (regression)")
    func nonRootScanRootIsAbsolute() {
        // The root *display* name is "Downloads", NOT the absolute path. Previously the
        // reconstruction used the display name as the path, producing a relative URL.
        let (snapshot, refs) = TestSupport.linearTree(
            names: ["Downloads", "file.txt"],
            rootPath: "/Users/test/Downloads"
        )
        let url = ScanSession.url(for: refs.last!, in: snapshot)
        #expect(url?.path.hasPrefix("/Users/test/Downloads/") == true)
        #expect(url?.path == "/Users/test/Downloads/file.txt")
    }

    @Test("Invalid ref returns nil")
    func invalidRefReturnsNil() {
        let (snapshot, _) = TestSupport.linearTree(
            names: ["Downloads"],
            rootPath: "/Users/test/Downloads"
        )
        #expect(ScanSession.url(for: .invalid, in: snapshot) == nil)
    }

    @Test("Only rows with a real path are deletable, so an aggregate row never is")
    func trashableDropsAggregates() {
        let store = TreeStore()
        store.rootPath = "/Users/test/Downloads"
        func add(_ name: String, parent: NodeRef, flags: UInt8) -> NodeRef {
            store.appendRecord(NodeRecord(
                parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: store.internName(name), allocatedSize: 0, mtime: 0, flags: flags
            ))
        }
        let root = add("Downloads", parent: .invalid, flags: NodeFlags.isDirectory)
        let file = add("movie.mov", parent: root, flags: 0)
        let aggregate = add("12 files under 1 MB", parent: root, flags: NodeFlags.isAggregate)
        let snapshot = store.freeze()

        #expect(ScanSession.trashable([file, aggregate], in: snapshot) == [file])
        #expect(ScanSession.trashable([aggregate], in: snapshot).isEmpty)
    }

    @Test("Rows already deleted this session are not offered again")
    func trashableDropsTrashedRows() {
        let (snapshot, refs) = TestSupport.linearTree(
            names: ["Downloads", "old", "report.pdf"],
            rootPath: "/Users/test/Downloads"
        )
        let (folder, file) = (refs[1], refs[2])
        #expect(ScanSession.trashable([folder, file], in: snapshot, excluding: [file]) == [folder])
        #expect(ScanSession.trashable([file], in: snapshot, excluding: [file]).isEmpty)
    }

    @Test("Root-only snapshot resolves to the root path itself")
    func rootOnlySnapshot() {
        let (snapshot, refs) = TestSupport.linearTree(
            names: ["Downloads"],
            rootPath: "/Users/test/Downloads"
        )
        let url = ScanSession.url(for: refs[0], in: snapshot)
        #expect(url?.path == "/Users/test/Downloads")
    }
}
