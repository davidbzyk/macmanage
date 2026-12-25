import Testing
import Foundation
@testable import Scanner

@Suite("TreeSnapshot — Sendable snapshot semantics + CoW boundedness")
struct TreeSnapshotTests {

    // MARK: - Basic snapshot semantics

    @Test("Empty store freezes to an empty snapshot")
    func emptySnapshot() {
        let snapshot = TreeStore().freeze()
        #expect(snapshot.isEmpty)
        #expect(snapshot.rootRef == .invalid)
        #expect(snapshot.frozenSegments.isEmpty)
        #expect(snapshot.activeCopy.count == 0)
    }

    @Test("Snapshot reads return the same record values as the store")
    func basicReadback() {
        let store = TreeStore()
        let nameRef = store.internName("docs")
        let ref = store.appendRecord(NodeRecord(
            parentRef: .invalid,
            firstChildRef: .invalid,
            nextSiblingRef: .invalid,
            nameRef: nameRef,
            allocatedSize: 8192,
            mtime: 1_716_000_000,
            flags: NodeFlags.isDirectory
        ))

        let snapshot = store.freeze()
        let read = snapshot.record(at: ref)
        #expect(read.allocatedSize == 8192)
        #expect(snapshot.name(read.nameRef) == "docs")
        #expect(snapshot.rootRef == ref)
        #expect(snapshot.totalRecords == 1)
        #expect(snapshot.totalAllocatedBytes == 8192)
    }

    @Test("Snapshot resolves cross-segment NodeRefs (frozen + active-copy)")
    func crossSegmentResolution() {
        let cap: Int32 = 2
        let store = TreeStore(segmentCapacity: cap)
        let nameRef = store.internName("n")

        let firstRef = store.appendRecord(makeRecord(nameRef: nameRef, size: 10))
        _ = store.appendRecord(makeRecord(nameRef: nameRef, size: 20))
        // Rollover happens here on the 3rd append.
        let thirdRef = store.appendRecord(makeRecord(nameRef: nameRef, size: 30))

        let snapshot = store.freeze()
        #expect(snapshot.frozenSegments.count == 1)
        #expect(snapshot.record(at: firstRef).allocatedSize == 10)
        #expect(snapshot.record(at: thirdRef).allocatedSize == 30)
        #expect(snapshot.segmentCount == 2) // 1 frozen + 1 active-copy
    }

    @Test("Children walk follows firstChildRef → nextSiblingRef → invalid")
    func childrenWalk() {
        let store = TreeStore()
        let n = store.internName("x")
        let root = store.appendRecord(makeRecord(nameRef: n, size: 0))
        let c1 = store.appendRecord(makeRecord(nameRef: n, size: 1))
        let c2 = store.appendRecord(makeRecord(nameRef: n, size: 2))
        let c3 = store.appendRecord(makeRecord(nameRef: n, size: 3))

        // Wire root.firstChild -> c1 -> c2 -> c3
        store.mutateRecord(at: root) { $0.firstChildRef = c1 }
        store.mutateRecord(at: c1) { $0.nextSiblingRef = c2 }
        store.mutateRecord(at: c2) { $0.nextSiblingRef = c3 }

        let snapshot = store.freeze()
        let children = snapshot.children(of: root)
        #expect(children == [c1, c2, c3])
        #expect(snapshot.childCount(of: root) == 3)
        #expect(snapshot.children(of: c3).isEmpty)
    }

    // MARK: - CoW boundedness (the load-bearing test)

    /// The architectural answer to the doc-review's O(N²) CoW finding. This test asserts
    /// that publishing many snapshots during a growing scan does NOT clone the full record
    /// store on each subsequent mutation. With the segment-based design, the per-publish
    /// allocation cost is bounded by `segmentCapacity × stride(NodeRecord)` regardless of
    /// total record count.
    ///
    /// The test mechanism: take a snapshot, append many records into the active segment, take
    /// another snapshot, repeat. The number of segments visible in the snapshot grows linearly
    /// with the scan, but each individual snapshot's `activeCopy` should be bounded.
    @Test("Snapshot publishing is bounded: activeCopy is capped at segmentCapacity")
    func snapshotPublishingBounded() {
        let cap: Int32 = 1024
        let store = TreeStore(segmentCapacity: cap)
        let nameRef = store.internName("test")

        // Append 10 segments' worth of records, taking snapshots along the way.
        var snapshots: [TreeSnapshot] = []
        let target = Int(cap) * 10
        for i in 0..<target {
            _ = store.appendRecord(makeRecord(nameRef: nameRef, size: Int64(i)))
            if i % Int(cap) == Int(cap) - 1 {
                // Just before each rollover, take a snapshot.
                snapshots.append(store.freeze())
            }
        }
        // Final snapshot after the last append.
        snapshots.append(store.freeze())

        // Every snapshot's active-copy must be at-or-below segment capacity.
        for (i, snap) in snapshots.enumerated() {
            #expect(
                snap.activeCopy.count <= Int(cap),
                "Snapshot \(i) activeCopy has \(snap.activeCopy.count) records (cap is \(cap))"
            )
        }

        // The latest snapshot must contain all records across its frozen segments + active-copy.
        let latest = snapshots.last!
        let totalReachable = latest.frozenSegments.reduce(0) { $0 + $1.count } + latest.activeCopy.count
        #expect(totalReachable == target)
    }

    /// Asserts that mutating the store after publishing a snapshot does NOT mutate the
    /// snapshot — the value-type defensive-copy semantics hold. This is what makes the
    /// engine's continued aggregation safe under Swift 6 strict concurrency: the snapshot
    /// already published to `@MainActor` keeps its frozen-at-publish-time view.
    @Test("Mutating the store after freeze does not affect a previously-frozen snapshot")
    func snapshotIsIndependentAfterMutation() {
        let store = TreeStore()
        let nameRef = store.internName("file")
        let ref = store.appendRecord(makeRecord(nameRef: nameRef, size: 100))

        let snapshotA = store.freeze()
        #expect(snapshotA.record(at: ref).allocatedSize == 100)

        // Mutate the store after the snapshot was taken.
        store.mutateRecord(at: ref) { $0.allocatedSize = 999 }

        // snapshotA must still see the pre-mutation value.
        #expect(snapshotA.record(at: ref).allocatedSize == 100)

        // A new snapshot taken now sees the post-mutation value.
        let snapshotB = store.freeze()
        #expect(snapshotB.record(at: ref).allocatedSize == 999)
    }

    /// Asserts that a frozen segment in the store remains independent of any earlier snapshot.
    /// (We can't easily measure allocations from Swift Testing, but we can verify the
    /// behavioral consequence: snapshots stay stable.)
    @Test("Mutating a frozen-segment record after publishing a snapshot does not affect that snapshot")
    func frozenSegmentMutationIsolation() {
        let cap: Int32 = 2
        let store = TreeStore(segmentCapacity: cap)
        let nameRef = store.internName("a")
        let firstRef = store.appendRecord(makeRecord(nameRef: nameRef, size: 5))
        _ = store.appendRecord(makeRecord(nameRef: nameRef, size: 5))
        // Rollover: firstRef now lives in frozen segment 0.
        _ = store.appendRecord(makeRecord(nameRef: nameRef, size: 5))

        let snapshotA = store.freeze()
        #expect(snapshotA.record(at: firstRef).allocatedSize == 5)

        // Mutate the previously-frozen record (parent aggregation pattern).
        store.mutateRecord(at: firstRef) { $0.allocatedSize = 100 }

        // snapshotA is independent of the engine's view of the frozen segment.
        #expect(snapshotA.record(at: firstRef).allocatedSize == 5)
    }

    // MARK: - Subtree entry estimation (delete progress bar)

    @Test("estimatedEntries counts folders, files, and folded aggregates accurately")
    func estimatedEntriesCountsSubtree() {
        let store = TreeStore()
        func add(_ name: String, parent: NodeRef, flags: UInt8) -> NodeRef {
            let ref = store.appendRecord(NodeRecord(
                parentRef: parent,
                firstChildRef: .invalid,
                nextSiblingRef: .invalid,
                nameRef: store.internName(name),
                allocatedSize: 0,
                mtime: 0,
                flags: flags
            ))
            if parent.isValid {
                let first = store.record(at: parent).firstChildRef
                if !first.isValid {
                    store.mutateRecord(at: parent) { $0.firstChildRef = ref }
                } else {
                    var tail = first
                    while store.record(at: tail).nextSiblingRef.isValid {
                        tail = store.record(at: tail).nextSiblingRef
                    }
                    store.mutateRecord(at: tail) { $0.nextSiblingRef = ref }
                }
            }
            return ref
        }

        let root = add("project", parent: .invalid, flags: NodeFlags.isDirectory)
        let sub = add("src", parent: root, flags: NodeFlags.isDirectory)
        let big = add("bundle.bin", parent: sub, flags: 0)
        _ = add("42 files under 1 MB", parent: sub, flags: NodeFlags.isAggregate)
        _ = add("1 file under 1 MB", parent: root, flags: NodeFlags.isAggregate)
        let mount = add("External", parent: root, flags: NodeFlags.isDirectory | NodeFlags.isOtherVolume)
        _ = add("ignored.dat", parent: mount, flags: 0)

        let snap = store.freeze()
        // project(1) + src(1) + bundle.bin(1) + 42 + 1 + External(1, not entered) = 47
        #expect(snap.estimatedEntries(under: root) == SubtreeEntryEstimate(entryCount: 47, hasUnreadable: false))
        #expect(snap.estimatedEntries(under: sub) == SubtreeEntryEstimate(entryCount: 44, hasUnreadable: false))
        #expect(snap.estimatedEntries(under: big) == SubtreeEntryEstimate(entryCount: 1, hasUnreadable: false))
        #expect(snap.estimatedEntries(under: .invalid) == SubtreeEntryEstimate(entryCount: 0, hasUnreadable: false))
    }

    @Test("estimatedEntries flags hasUnreadable when any descendant directory is unreadable")
    func estimatedEntriesDetectsUnreadable() {
        let store = TreeStore()
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("root"), allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let locked = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("locked"), allocatedSize: 0, mtime: 0,
            flags: NodeFlags.isDirectory | NodeFlags.isUnreadable
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = locked }

        let snap = store.freeze()
        let est = snap.estimatedEntries(under: root)
        #expect(est.entryCount == 2)
        #expect(est.hasUnreadable == true)
    }

    // MARK: - Helpers

    private func makeRecord(nameRef: NameRef, size: Int64) -> NodeRecord {
        NodeRecord(
            parentRef: .invalid,
            firstChildRef: .invalid,
            nextSiblingRef: .invalid,
            nameRef: nameRef,
            allocatedSize: size,
            mtime: 1_716_000_000,
            flags: 0
        )
    }
}
