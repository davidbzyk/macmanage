import Foundation
import Testing
import Scanner
@testable import MacManage

@MainActor
@Suite("ScanSession — permanent delete orchestration (MockTrashBackend)")
struct ScanSessionTrashTests {

    /// Build a session whose snapshot has one deletable leaf under an absolute root.
    private func makeSession(backend: MockTrashBackend) -> (ScanSession, [NodeRef]) {
        let (snapshot, refs) = TestSupport.linearTree(
            names: ["Downloads", "a.txt"],
            rootPath: "/Users/test/Downloads"
        )
        let session = ScanSession(trashService: TrashService(backend: backend))
        session.snapshot = snapshot
        return (session, refs)
    }

    @Test("A successful delete sends the real path, marks the ref, and clears the in-flight count")
    func deleteSuccessMarksRef() async {
        let backend = MockTrashBackend()
        let (session, refs) = makeSession(backend: backend)
        let leaf = refs.last!
        await session.trash([leaf])
        #expect(backend.deleted == [URL(fileURLWithPath: "/Users/test/Downloads/a.txt")])
        #expect(session.trashedRefs.contains(leaf))
        #expect(session.lastTrashSummary?.headline == "Deleted 1 item")
        #expect(session.deletingCount == 0)
    }

    @Test("A failed delete leaves trashedRefs empty")
    func deleteFailureLeavesEmpty() async {
        let backend = MockTrashBackend(failPaths: ["/Users/test/Downloads/a.txt"])
        let (session, refs) = makeSession(backend: backend)
        await session.trash([refs.last!])
        #expect(session.trashedRefs.isEmpty)
        #expect(session.lastTrashSummary?.successCount == 0)
        #expect(session.lastTrashSummary?.failureCount == 1)
    }
}
