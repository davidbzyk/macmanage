import Foundation
import Testing
import Scanner
@testable import MacManage

@MainActor
@Suite("ScanSession — permanent delete orchestration & live progress")
struct ScanSessionTrashTests {

    /// Build a session whose snapshot has one deletable leaf under an absolute root.
    private func makeSession(backend: any TrashBackend) -> (ScanSession, [NodeRef]) {
        let (snapshot, refs) = TestSupport.linearTree(
            names: ["Downloads", "a.txt"],
            rootPath: "/Users/test/Downloads"
        )
        let session = ScanSession(trashService: TrashService(backend: backend))
        session.snapshot = snapshot
        return (session, refs)
    }

    @Test("A successful delete sends the real path, marks the ref, and clears the in-flight state")
    func deleteSuccessMarksRef() async {
        let backend = MockTrashBackend()
        let (session, refs) = makeSession(backend: backend)
        let leaf = refs.last!
        await session.trash([leaf])
        #expect(backend.deleted == [URL(fileURLWithPath: "/Users/test/Downloads/a.txt")])
        #expect(session.trashedRefs.contains(leaf))
        #expect(session.lastTrashSummary?.headline == "Deleted 1 item")
        #expect(session.deletingCount == 0)
        #expect(session.deleteProgress == nil)
    }

    @Test("A failed delete leaves trashedRefs empty")
    func deleteFailureLeavesEmpty() async {
        let backend = MockTrashBackend(failPaths: ["/Users/test/Downloads/a.txt"])
        let (session, refs) = makeSession(backend: backend)
        await session.trash([refs.last!])
        #expect(session.trashedRefs.isEmpty)
        #expect(session.lastTrashSummary?.successCount == 0)
        #expect(session.lastTrashSummary?.failureCount == 1)
        #expect(session.lastTrashSummary?.freedBytes == 0)
    }

    @Test("Live progress streams mid-flight and marks each completed ref incrementally")
    func liveProgressAndIncrementalMarking() async {
        let store = TreeStore()
        store.rootPath = "/Users/test/worktrees"
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("worktrees"), allocatedSize: 3_000_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let dirA = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("wt-a"), allocatedSize: 1_000_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let aggA = store.appendRecord(NodeRecord(
            parentRef: dirA, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("9 files under 1 MB"), allocatedSize: 1_000_000, mtime: 0, flags: NodeFlags.isAggregate
        ))
        let dirB = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("wt-b"), allocatedSize: 2_000_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let aggB = store.appendRecord(NodeRecord(
            parentRef: dirB, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("19 files under 1 MB"), allocatedSize: 2_000_000, mtime: 0, flags: NodeFlags.isAggregate
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = dirA }
        store.mutateRecord(at: dirA) { $0.firstChildRef = aggA; $0.nextSiblingRef = dirB }
        store.mutateRecord(at: dirB) { $0.firstChildRef = aggB }

        let gate = DispatchSemaphore(value: 0)
        let midPointReached = DispatchSemaphore(value: 0)
        let backend = GatedProgressBackend(
            midpointEntries: 10,
            midPointReached: midPointReached,
            releaseGate: gate
        )
        let session = ScanSession(trashService: TrashService(backend: backend))
        session.snapshot = store.freeze()

        let task = Task { await session.trash([dirA, dirB]) }

        // Wait until target 0 finishes and backend blocks before target 1.
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                midPointReached.wait()
                cont.resume()
            }
        }
        // Yield so MainActor processes the streamed events queued before the gate.
        for _ in 0..<20 {
            if session.deleteProgress?.completedTargets == 1 && session.trashedRefs.contains(dirA) {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }

        let mid = session.deleteProgress
        #expect(mid != nil)
        #expect(mid?.totalTargets == 2)
        #expect(mid?.completedTargets == 1)
        // dirA = 1 + 9 = 10, dirB = 1 + 19 = 20 -> total 30
        #expect(mid?.estimatedEntries == 30)
        #expect(mid?.entriesRemoved == 10)
        #expect(mid?.percent == 33)
        #expect(mid?.totalBytes == 3_000_000)
        #expect(mid?.freedBytes == 1_000_000)
        #expect(session.trashedRefs.contains(dirA))
        #expect(!session.trashedRefs.contains(dirB))

        gate.signal()
        await task.value

        #expect(session.deleteProgress == nil)
        #expect(session.deletingCount == 0)
        #expect(session.trashedRefs.contains(dirA))
        #expect(session.trashedRefs.contains(dirB))
        #expect(session.lastTrashSummary?.successCount == 2)
        #expect(session.lastTrashSummary?.freedBytes == 3_000_000)
    }

    @Test("Swapping snapshots mid-delete does not mark stale refs on the new snapshot")
    func snapshotSwapGuard() async {
        let gate = DispatchSemaphore(value: 0)
        let midPointReached = DispatchSemaphore(value: 0)
        let backend = GatedProgressBackend(
            midpointEntries: 1,
            midPointReached: midPointReached,
            releaseGate: gate
        )
        let (session, refs) = makeSession(backend: backend)
        let task = Task { await session.trash([refs.last!]) }

        // Wait until the delete backend has actually started on the original snapshot.
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                midPointReached.wait()
                cont.resume()
            }
        }

        // Replace snapshot with a brand-new scan generation before releasing the backend.
        let (otherSnapshot, _) = TestSupport.linearTree(
            names: ["Other", "b.txt"],
            rootPath: "/Users/test/Other"
        )
        session.snapshot = otherSnapshot
        session.trashedRefs = []

        gate.signal()
        await task.value

        #expect(session.trashedRefs.isEmpty, "refs from the prior scan must not pollute the new scan")
    }
}

@Suite("DeleteProgress — fraction, percent, rate, and display path")
struct DeleteProgressTests {

    private func makeProgress(
        totalTargets: Int = 1,
        completedTargets: Int = 0,
        estimatedEntries: Int = 100,
        entriesRemoved: Int = 0,
        hasUnreadable: Bool = false,
        currentPath: String = "/Users/test/worktrees/wt-1/node_modules",
        elapsed: TimeInterval = 2.0
    ) -> DeleteProgress {
        let start = Date(timeIntervalSince1970: 1_000)
        return DeleteProgress(
            totalTargets: totalTargets,
            completedTargets: completedTargets,
            estimatedEntries: estimatedEntries,
            entriesRemoved: entriesRemoved,
            hasUnreadable: hasUnreadable,
            totalBytes: 1_000_000,
            freedBytes: 0,
            singleTargetName: totalTargets == 1 ? "wt-1" : nil,
            currentPath: currentPath,
            startedAt: start,
            updatedAt: start.addingTimeInterval(elapsed)
        )
    }

    @Test("Determinate fraction scales smoothly, caps at 99% while running, and hits 100% when finished")
    func determinateBounds() {
        #expect(makeProgress(entriesRemoved: 0).percent == 0)
        #expect(makeProgress(entriesRemoved: 50).percent == 50)
        #expect(makeProgress(completedTargets: 0, entriesRemoved: 100).percent == 99)
        #expect(makeProgress(totalTargets: 2, completedTargets: 2, entriesRemoved: 100).percent == 100)
    }

    @Test("Indeterminate when unreadable, zero estimate, or disk exceeds scanned count")
    func indeterminateCases() {
        #expect(makeProgress(entriesRemoved: 10, hasUnreadable: true).fraction == nil)
        #expect(makeProgress(estimatedEntries: 0, entriesRemoved: 10).fraction == nil)
        #expect(makeProgress(estimatedEntries: 100, entriesRemoved: 105).fraction == nil)
    }

    @Test("itemsPerSecond suppresses early jitter and reports rate once 0.25s elapsed")
    func rateCalculation() {
        #expect(makeProgress(entriesRemoved: 500, elapsed: 0.1).itemsPerSecond == nil)
        #expect(makeProgress(entriesRemoved: 0, elapsed: 2.0).itemsPerSecond == nil)
        #expect(makeProgress(entriesRemoved: 50_000, elapsed: 2.0).itemsPerSecond == 25_000)
    }

    @Test("displayPath trims the scan root prefix cleanly")
    func relativeDisplayPath() {
        let p = makeProgress(currentPath: "/Users/test/worktrees/wt-1/node_modules")
        #expect(p.displayPath(relativeTo: "/Users/test/worktrees") == "wt-1/node_modules")
        #expect(p.displayPath(relativeTo: "/Users/test/worktrees/") == "wt-1/node_modules")
        #expect(p.displayPath(relativeTo: "/") == "/Users/test/worktrees/wt-1/node_modules")
        #expect(p.displayPath(relativeTo: "/Other") == "/Users/test/worktrees/wt-1/node_modules")
    }
}

/// Test backend that finishes the first target, emits progress, pauses on `releaseGate`, then finishes the rest.
private final class GatedProgressBackend: TrashBackend, @unchecked Sendable {
    let midpointEntries: Int
    let midPointReached: DispatchSemaphore
    let releaseGate: DispatchSemaphore

    init(midpointEntries: Int, midPointReached: DispatchSemaphore, releaseGate: DispatchSemaphore) {
        self.midpointEntries = midpointEntries
        self.midPointReached = midPointReached
        self.releaseGate = releaseGate
    }

    func trash(_ url: URL) -> TrashOutcome {
        TrashOutcome(originalURL: url, result: .success)
    }

    func trashBatch(
        _ urls: [URL],
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        var outcomes: [TrashOutcome] = []
        for (index, url) in urls.enumerated() {
            if index == 1 {
                midPointReached.signal()
                releaseGate.wait()
            } else if urls.count == 1 {
                midPointReached.signal()
                releaseGate.wait()
            }
            let outcome = TrashOutcome(originalURL: url, result: .success)
            outcomes.append(outcome)
            onItemFinished(index, outcome)
            let entries = index == 0 ? midpointEntries : midpointEntries + 20
            onProgress(TrashProgressUpdate(
                entriesRemoved: entries,
                completedTargets: index + 1,
                totalTargets: urls.count,
                currentPath: url.path
            ))
        }
        return outcomes
    }
}
