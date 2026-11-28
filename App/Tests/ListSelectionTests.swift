import Foundation
import Testing
import Scanner
@testable import MacManage

/// The list's multi-row selection: what it shares with other views, opens, trashes and labels.
@Suite("List selection — shared selection, Return, Delete and date label")
struct ListSelectionTests {
    /// Three nodes in a line, so the tests have real refs to select.
    private func refs() -> [NodeRef] {
        TestSupport.linearTree(names: ["Downloads", "a", "b"], rootPath: "/Users/test/Downloads").1
    }

    @Test("No rows selected means no shared selection")
    func emptyIsNil() {
        #expect(ScanSession.sharedSelection(for: []) == nil)
    }

    @Test("Exactly one row selected becomes the shared selection")
    func singleIsThatRef() {
        let all = refs()
        #expect(ScanSession.sharedSelection(for: [all[1]]) == all[1])
    }

    @Test("Several rows selected means no single shared selection")
    func severalIsNil() {
        let all = refs()
        #expect(ScanSession.sharedSelection(for: [all[1], all[2]]) == nil)
        #expect(ScanSession.sharedSelection(for: Set(all)) == nil)
    }

    /// A Downloads root holding a folder, a file and a folded-files row, plus a file inside the
    /// folder that the root's rows do not show.
    private func tree() -> (snapshot: TreeSnapshot, folder: NodeRef, file: NodeRef, aggregate: NodeRef, inner: NodeRef) {
        let store = TreeStore()
        store.rootPath = "/Users/test/Downloads"
        func add(_ name: String, under parent: NodeRef, flags: UInt8 = 0) -> NodeRef {
            store.appendRecord(NodeRecord(
                parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: store.internName(name), allocatedSize: 0, mtime: 0, flags: flags
            ))
        }
        let root = add("Downloads", under: .invalid, flags: NodeFlags.isDirectory)
        let folder = add("old", under: root, flags: NodeFlags.isDirectory)
        let file = add("movie.mov", under: root)
        let aggregate = add("12 files under 1 MB", under: root, flags: NodeFlags.isAggregate)
        let inner = add("report.pdf", under: folder)
        return (store.freeze(), folder, file, aggregate, inner)
    }

    @Test("Return or a double-click opens a folder only when it is the one row chosen")
    func drillTargetNeedsOneFolder() {
        let t = tree()
        #expect(ScanSession.drillTarget(for: [t.folder], in: t.snapshot) == t.folder)
        #expect(ScanSession.drillTarget(for: [t.file], in: t.snapshot) == nil)
        #expect(ScanSession.drillTarget(for: [t.folder, t.file], in: t.snapshot) == nil)
    }

    @Test("Delete removes only selected rows the list shows, in the list's order")
    func listTrashTargetsKeepShownRows() {
        let t = tree()
        let shown = [t.file, t.folder, t.aggregate]
        let selected: Set<NodeRef> = [t.folder, t.file, t.aggregate, t.inner]
        let all = ScanSession.listTrashTargets(selected: selected, shown: shown, in: t.snapshot, excluding: [])
        #expect(all == [t.file, t.folder])
        let rest = ScanSession.listTrashTargets(selected: selected, shown: shown, in: t.snapshot, excluding: [t.file])
        #expect(rest == [t.folder])
    }

    @Test("Folders and folded-file rows label their date as the newest change, a file as its own")
    func inspectorDateLabel() {
        #expect(InspectorView.modifiedLabel(forFlags: NodeFlags.isDirectory) == "Newest change")
        #expect(InspectorView.modifiedLabel(forFlags: NodeFlags.isAggregate) == "Newest change")
        #expect(InspectorView.modifiedLabel(forFlags: 0) == "Modified")
    }
}
