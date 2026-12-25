import Foundation
import os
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
        // Yield so MainActor processes both `.itemFinished` and `.progress` queued before the gate.
        for _ in 0..<20 {
            if session.deleteProgress?.completedTargets == 1
                && session.deleteProgress?.entriesRemoved == 10
                && session.trashedRefs.contains(dirA)
            {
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

    @Test("Within-batch ancestor and descendant selection deduplicates work, bytes, and marks both refs")
    func withinBatchOverlapDeduplicates() async {
        let store = TreeStore()
        store.rootPath = "/Users/test/worktrees"
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("worktrees"), allocatedSize: 5_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let parent = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("parent"), allocatedSize: 5_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let child = store.appendRecord(NodeRecord(
            parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("child"), allocatedSize: 3_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let leaf = store.appendRecord(NodeRecord(
            parentRef: child, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("file.bin"), allocatedSize: 3_000, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = parent }
        store.mutateRecord(at: parent) { $0.firstChildRef = child }
        store.mutateRecord(at: child) { $0.firstChildRef = leaf }

        let backend = MockTrashBackend()
        let session = ScanSession(trashService: TrashService(backend: backend))
        session.snapshot = store.freeze()

        // Pass descendant before ancestor + duplicate ref to verify order-independent collapsing.
        await session.trash([leaf, child, parent, child])

        #expect(backend.deleted == [URL(fileURLWithPath: "/Users/test/worktrees/parent")])
        #expect(session.trashedRefs.contains(parent))
        #expect(session.trashedRefs.contains(child))
        #expect(session.trashedRefs.contains(leaf))
        #expect(session.lastTrashSummary?.successCount == 1)
        #expect(session.lastTrashSummary?.freedBytes == 5_000)
    }

    @Test("Concurrent overlapping deletes skip both descendants and ancestors of active targets while allowing siblings")
    func concurrentOverlappingDeletesDeduplicate() async {
        let store = TreeStore()
        store.rootPath = "/Users/test/worktrees"
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("worktrees"), allocatedSize: 15_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let parent = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("parent"), allocatedSize: 10_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let child = store.appendRecord(NodeRecord(
            parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("child"), allocatedSize: 4_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let leaf = store.appendRecord(NodeRecord(
            parentRef: child, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("file.bin"), allocatedSize: 4_000, mtime: 0, flags: 0
        ))
        let sibling = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("sibling"), allocatedSize: 5_000, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = parent }
        store.mutateRecord(at: parent) { $0.firstChildRef = child; $0.nextSiblingRef = sibling }
        store.mutateRecord(at: child) { $0.firstChildRef = leaf }

        let childStarted = DispatchSemaphore(value: 0)
        let childGate = DispatchSemaphore(value: 0)
        let siblingStarted = DispatchSemaphore(value: 0)
        let siblingGate = DispatchSemaphore(value: 0)
        let backend = PerPathGatedBackend(gates: [
            "/Users/test/worktrees/parent/child": (childStarted, childGate),
            "/Users/test/worktrees/sibling": (siblingStarted, siblingGate),
        ])
        let session = ScanSession(trashService: TrashService(backend: backend))
        session.snapshot = store.freeze()

        // Start child delete first.
        let childTask = Task { await session.trash([child]) }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { childStarted.wait(); cont.resume() }
        }

        // Starting an ancestor (`parent`), duplicate (`child`), or descendant (`leaf`) while
        // `child` is active must all be skipped so batches never race on the same subtree.
        await session.trash([parent])
        await session.trash([child])
        await session.trash([leaf])
        let pathsAfterOverlap = backend.requestedPaths.withLock { $0 }
        #expect(pathsAfterOverlap == ["/Users/test/worktrees/parent/child"])

        // A disjoint sibling still runs concurrently and composes cleanly into `deleteProgress`.
        let siblingTask = Task { await session.trash([sibling]) }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { siblingStarted.wait(); cont.resume() }
        }
        for _ in 0..<20 {
            if session.deleteProgress?.totalTargets == 2 && session.deleteProgress?.hasUnreadable == false {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let mid = session.deleteProgress
        #expect(mid?.totalTargets == 2)
        #expect(mid?.totalBytes == 9_000)
        // child(1) + leaf(1) + sibling(1) = 3 entries.
        #expect(mid?.estimatedEntries == 3)

        childGate.signal()
        siblingGate.signal()
        await childTask.value
        await siblingTask.value
        #expect(session.deleteProgress == nil)
    }

    @Test("Cancelling an in-flight trash task clears active state without publishing a 0/0 summary")
    func cancellingTrashDoesNotPublishBogusSummary() async {
        let store = TreeStore()
        store.rootPath = "/Users/test/worktrees"
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("worktrees"), allocatedSize: 2_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let a = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("a.txt"), allocatedSize: 1_000, mtime: 0, flags: 0
        ))
        let b = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("b.txt"), allocatedSize: 1_000, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = a }
        store.mutateRecord(at: a) { $0.nextSiblingRef = b }

        let gate = DispatchSemaphore(value: 0)
        let midPointReached = DispatchSemaphore(value: 0)
        let backend = GatedProgressBackend(
            midpointEntries: 1,
            midPointReached: midPointReached,
            releaseGate: gate
        )
        let session = ScanSession(trashService: TrashService(backend: backend))
        session.snapshot = store.freeze()

        let task = Task { await session.trash([a, b]) }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { midPointReached.wait(); cont.resume() }
        }
        // Let the task drain item 0 so we verify partial completion doesn't trigger a summary.
        for _ in 0..<20 {
            if session.trashedRefs.contains(a) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Cancel and await `task` BEFORE signaling `gate` so `AsyncStream.onTermination` is
        // guaranteed to have flipped `isCancelled` before the backend thread resumes.
        task.cancel()
        await task.value
        gate.signal()
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { backend.finished.wait(); cont.resume() }
        }

        #expect(session.deleteProgress == nil)
        #expect(session.lastTrashSummary == nil)
        #expect(backend.wasCancelled.withLock { $0 })
    }

    @Test("Incremental completion drops refused target estimates and unreadable flags in O(1)")
    func incrementalCompletionDropsRefusedUnreadableTarget() async {
        let store = TreeStore()
        store.rootPath = "/Users/test/worktrees"
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("worktrees"), allocatedSize: 3_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let refusedDir = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("protected"), allocatedSize: 1_000, mtime: 0,
            flags: NodeFlags.isDirectory | NodeFlags.isUnreadable
        ))
        let okDir = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("ok"), allocatedSize: 2_000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let okFile = store.appendRecord(NodeRecord(
            parentRef: okDir, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("a.bin"), allocatedSize: 2_000, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = refusedDir }
        store.mutateRecord(at: refusedDir) { $0.nextSiblingRef = okDir }
        store.mutateRecord(at: okDir) { $0.firstChildRef = okFile }

        let midReached = DispatchSemaphore(value: 0)
        let releaseGate = DispatchSemaphore(value: 0)
        let backend = RefusedFirstGatedBackend(midPointReached: midReached, releaseGate: releaseGate)
        let session = ScanSession(trashService: TrashService(backend: backend))
        session.snapshot = store.freeze()

        let task = Task { await session.trash([refusedDir, okDir]) }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { midReached.wait(); cont.resume() }
        }
        for _ in 0..<20 {
            if session.deleteProgress?.completedTargets == 1 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        // After `refusedDir` fails with `.refused`, its 1 entry and unreadable flag are dropped,
        // leaving only `okDir`'s 2 entries (`ok` + `a.bin`) and determinate progress.
        let mid = session.deleteProgress
        #expect(mid?.completedTargets == 1)
        #expect(mid?.estimatedEntries == 2)
        #expect(mid?.hasUnreadable == false)
        #expect(mid?.freedBytes == 0)

        releaseGate.signal()
        await task.value
        #expect(session.lastTrashSummary?.successCount == 1)
        #expect(session.lastTrashSummary?.failureCount == 1)
        #expect(session.lastTrashSummary?.freedBytes == 2_000)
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
        hasEntryProgress: Bool = true,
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
            hasEntryProgress: hasEntryProgress,
            totalBytes: 1_000_000,
            freedBytes: 0,
            singleTargetName: totalTargets == 1 ? "wt-1" : nil,
            currentPath: currentPath,
            startedAt: start,
            updatedAt: start.addingTimeInterval(elapsed)
        )
    }

    @Test("Fallback backends without entry counts use target-level fraction and omit entry rate")
    func fallbackTargetOnlyProgress() {
        #expect(makeProgress(totalTargets: 1, completedTargets: 0, hasEntryProgress: false).fraction == nil)
        #expect(makeProgress(totalTargets: 4, completedTargets: 1, hasEntryProgress: false).percent == 25)
        #expect(makeProgress(totalTargets: 4, completedTargets: 4, hasEntryProgress: false).percent == 100)
        #expect(makeProgress(totalTargets: 4, completedTargets: 2, entriesRemoved: 50, hasEntryProgress: false).itemsPerSecond == nil)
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
    let finished = DispatchSemaphore(value: 0)
    let wasCancelled = OSAllocatedUnfairLock(initialState: false)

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
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        defer { finished.signal() }
        var outcomes: [TrashOutcome] = []
        for (index, url) in urls.enumerated() {
            if isCancelled() {
                wasCancelled.withLock { $0 = true }
                break
            }
            if index == 1 {
                midPointReached.signal()
                releaseGate.wait()
            } else if urls.count == 1 {
                midPointReached.signal()
                releaseGate.wait()
            }
            if isCancelled() {
                wasCancelled.withLock { $0 = true }
                break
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

/// Test backend that pauses each specific path on its own `(started, release)` semaphore pair.
private final class PerPathGatedBackend: TrashBackend, @unchecked Sendable {
    let gates: [String: (started: DispatchSemaphore, release: DispatchSemaphore)]
    let requestedPaths = OSAllocatedUnfairLock(initialState: [String]())

    init(gates: [String: (started: DispatchSemaphore, release: DispatchSemaphore)]) {
        self.gates = gates
    }

    func trash(_ url: URL) -> TrashOutcome {
        requestedPaths.withLock { $0.append(url.path) }
        if let pair = gates[url.path] {
            pair.started.signal()
            pair.release.wait()
        }
        return TrashOutcome(originalURL: url, result: .success)
    }
}

/// Test backend that refuses target 0, pauses on `releaseGate`, then succeeds on remaining targets.
private final class RefusedFirstGatedBackend: TrashBackend, @unchecked Sendable {
    let midPointReached: DispatchSemaphore
    let releaseGate: DispatchSemaphore

    init(midPointReached: DispatchSemaphore, releaseGate: DispatchSemaphore) {
        self.midPointReached = midPointReached
        self.releaseGate = releaseGate
    }

    func trash(_ url: URL) -> TrashOutcome {
        TrashOutcome(originalURL: url, result: .success)
    }

    func trashBatch(
        _ urls: [URL],
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        var outcomes: [TrashOutcome] = []
        for (index, url) in urls.enumerated() {
            if isCancelled() { break }
            if index == 1 {
                midPointReached.signal()
                releaseGate.wait()
            }
            let outcome: TrashOutcome = index == 0
                ? TrashOutcome(originalURL: url, result: .failure(reason: .refused, localizedDescription: "refused"))
                : TrashOutcome(originalURL: url, result: .success)
            outcomes.append(outcome)
            onItemFinished(index, outcome)
            onProgress(TrashProgressUpdate(
                entriesRemoved: index == 0 ? 0 : 2,
                completedTargets: index + 1,
                totalTargets: urls.count,
                currentPath: url.path
            ))
        }
        return outcomes
    }
}
