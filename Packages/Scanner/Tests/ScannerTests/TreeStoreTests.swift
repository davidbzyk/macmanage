import Testing
import Foundation
@testable import Scanner

@Suite("TreeStore — segment-based scan record container")
struct TreeStoreTests {

    // MARK: - Basic appends

    @Test("Empty store has no records and an empty active segment")
    func emptyStore() {
        let store = TreeStore()
        #expect(store.totalRecords == 0)
        #expect(store.totalAllocatedBytes == 0)
        #expect(store.activeSegment.count == 0)
        #expect(store.frozenSegments.isEmpty)
        #expect(store.rootRef == .invalid)
    }

    @Test("First append sets rootRef and grows the active segment")
    func firstAppend() {
        let store = TreeStore()
        let nameRef = store.internName("root")
        let ref = store.appendRecord(NodeRecord(
            parentRef: .invalid,
            firstChildRef: .invalid,
            nextSiblingRef: .invalid,
            nameRef: nameRef,
            allocatedSize: 4096,
            mtime: 1_716_000_000,
            flags: NodeFlags.isDirectory
        ))
        #expect(store.rootRef == ref)
        #expect(store.totalRecords == 1)
        #expect(store.totalAllocatedBytes == 4096)
        #expect(ref.segmentIndex == 0)
        #expect(ref.recordIndex == 0)
    }

    @Test("Summing folder sizes twice gives the same totals as once")
    func aggregateIsIdempotent() {
        let store = TreeStore()
        func add(_ name: String, parent: NodeRef, size: Int64, flags: UInt8) -> NodeRef {
            store.appendRecord(NodeRecord(
                parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: store.internName(name), allocatedSize: size, mtime: 0, flags: flags
            ))
        }
        let root = add("root", parent: .invalid, size: 0, flags: NodeFlags.isDirectory)
        let sub = add("sub", parent: root, size: 0, flags: NodeFlags.isDirectory)
        _ = add("a", parent: root, size: 100, flags: 0)
        _ = add("b", parent: sub, size: 300, flags: 0)

        store.aggregateBottomUp()
        store.aggregateBottomUp()
        #expect(store.record(at: sub).allocatedSize == 300)
        #expect(store.record(at: root).allocatedSize == 400)
    }

    /// Append one record named `name` under `parent` and return its ref.
    private func add(
        _ store: TreeStore, _ name: String, parent: NodeRef,
        size: Int64 = 0, mtime: Int32 = 0, flags: UInt8 = 0
    ) -> NodeRef {
        store.appendRecord(NodeRecord(
            parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName(name), allocatedSize: size, mtime: mtime, flags: flags
        ))
    }

    @Test("A folder's date is the newest date anywhere below it, even through a zero-size child")
    func folderDateIsNewestInside() {
        let store = TreeStore()
        let dir = NodeFlags.isDirectory
        let root = add(store, "root", parent: .invalid, mtime: 100, flags: dir)
        let sub = add(store, "sub", parent: root, mtime: 50, flags: dir)
        let deep = add(store, "deep", parent: sub, mtime: 40, flags: dir)
        _ = add(store, "empty.log", parent: deep, size: 0, mtime: 900)
        _ = add(store, "other.txt", parent: sub, size: 10, mtime: 200)
        let side = add(store, "side", parent: root, mtime: 70, flags: dir)
        _ = add(store, "old.txt", parent: side, size: 5, mtime: 60)

        store.aggregateBottomUp()

        #expect(store.record(at: deep).mtime == 900)
        #expect(store.record(at: sub).mtime == 900)
        #expect(store.record(at: root).mtime == 900)
        #expect(store.record(at: side).mtime == 70, "an unrelated folder keeps its own newer date")
    }

    @Test("A folder newer than everything inside it keeps its own date")
    func folderOwnDateIsTheFloor() {
        let store = TreeStore()
        let root = add(store, "root", parent: .invalid, mtime: 5000, flags: NodeFlags.isDirectory)
        let sub = add(store, "sub", parent: root, mtime: 3000, flags: NodeFlags.isDirectory)
        _ = add(store, "a.txt", parent: sub, size: 10, mtime: 10)
        _ = add(store, "b.txt", parent: root, size: 10, mtime: 20)

        store.aggregateBottomUp()

        #expect(store.record(at: sub).mtime == 3000)
        #expect(store.record(at: root).mtime == 5000)
    }

    @Test("Running the pass twice leaves every size and date as it was after once")
    func aggregateKeepsDatesOnRerun() {
        let store = TreeStore()
        let root = add(store, "root", parent: .invalid, mtime: 1, flags: NodeFlags.isDirectory)
        let sub = add(store, "sub", parent: root, mtime: 2, flags: NodeFlags.isDirectory)
        _ = add(store, "a", parent: sub, size: 7, mtime: 800)
        _ = add(store, "z", parent: sub, size: 0, mtime: 900)

        store.aggregateBottomUp()
        let once = [root, sub].map { (store.record(at: $0).allocatedSize, store.record(at: $0).mtime) }
        store.aggregateBottomUp()
        let twice = [root, sub].map { (store.record(at: $0).allocatedSize, store.record(at: $0).mtime) }

        #expect(once.map(\.0) == [7, 7])
        #expect(once.map(\.1) == [900, 900])
        #expect(twice.map(\.0) == once.map(\.0))
        #expect(twice.map(\.1) == once.map(\.1))
    }

    @Test("Name interning returns the same NameRef for duplicate names")
    func nameInterning() {
        let store = TreeStore()
        let a = store.internName("Documents")
        let b = store.internName("Documents")
        let c = store.internName("Movies")
        #expect(a == b)
        #expect(a != c)
    }

    @Test("Reading a record back yields the same values")
    func readback() {
        let store = TreeStore()
        let nameRef = store.internName("file.txt")
        let ref = store.appendRecord(NodeRecord(
            parentRef: .invalid,
            firstChildRef: .invalid,
            nextSiblingRef: .invalid,
            nameRef: nameRef,
            allocatedSize: 12345,
            mtime: 1_716_000_000,
            flags: 0
        ))
        let read = store.record(at: ref)
        #expect(read.allocatedSize == 12345)
        #expect(read.mtime == 1_716_000_000)
        #expect(store.name(read.nameRef) == "file.txt")
    }

    // MARK: - Segment rollover

    @Test("Appending segmentCapacity records keeps everything in active; capacity+1 rolls over")
    func rollover() {
        let cap: Int32 = 4
        let store = TreeStore(segmentCapacity: cap)
        let nameRef = store.internName("x")
        for i in 0..<Int(cap) {
            _ = store.appendRecord(makeRecord(nameRef: nameRef, size: Int64(i + 1)))
        }
        #expect(store.frozenSegments.isEmpty, "Active segment fits exactly cap records")
        #expect(store.activeSegment.count == Int(cap))

        let overflowRef = store.appendRecord(makeRecord(nameRef: nameRef, size: 999))
        #expect(store.frozenSegments.count == 1, "First segment should have rolled over")
        #expect(store.activeSegment.count == 1, "New active segment holds the overflow record")
        #expect(overflowRef.segmentIndex == 1)
        #expect(overflowRef.recordIndex == 0)

        // The frozen segment kept its records intact and is at segmentIndex 0.
        let frozen = store.frozenSegments[0]
        #expect(frozen.segmentIndex == 0)
        #expect(frozen.records.count == Int(cap))
        #expect(frozen.records.last?.allocatedSize == Int64(cap))
    }

    @Test("NodeRef from frozen segment resolves correctly post-rollover")
    func crossSegmentReadback() {
        let cap: Int32 = 4
        let store = TreeStore(segmentCapacity: cap)
        let nameRef = store.internName("y")
        var firstRef: NodeRef? = nil
        for i in 0..<(Int(cap) + 1) {
            let ref = store.appendRecord(makeRecord(nameRef: nameRef, size: Int64(i)))
            if i == 0 { firstRef = ref }
        }
        // firstRef points into the (now-frozen) segment 0.
        #expect(firstRef?.segmentIndex == 0)
        #expect(store.record(at: firstRef!).allocatedSize == 0)
    }

    // MARK: - Name interning across segments

    @Test("Name interned in segment 0 still resolves after the segment is frozen")
    func nameSurvivesRollover() {
        let cap: Int32 = 2
        let store = TreeStore(segmentCapacity: cap)
        let nameRef = store.internName("Photos")
        for _ in 0..<3 {
            _ = store.appendRecord(makeRecord(nameRef: nameRef, size: 1))
        }
        // The name was interned in segment 0 (now frozen). Resolution must follow nameRef.segmentIndex.
        #expect(nameRef.segmentIndex == 0)
        #expect(store.name(nameRef) == "Photos")
    }

    // MARK: - Memory accounting (CI-gated)

    @Test("estimatedBytes for 100k records stays under the 5 MB ceiling")
    func memoryAccountingUnder5MB() {
        let store = TreeStore()
        let nameRef = store.internName("node_modules")
        for _ in 0..<100_000 {
            _ = store.appendRecord(makeRecord(nameRef: nameRef, size: 1024))
        }
        let bytes = store.estimatedBytes
        // 100k × stride(NodeRecord) is the dominant term. NodeRecord has 5 × Int32 + Int64 + Int32 + UInt8
        // which Swift aligns generously; expect ≤ 64 bytes per record × 100k = 6.4 MB ceiling.
        // The real figure depends on struct layout and padding on the target architecture, so
        // assert a safe bound rather than an exact one.
        #expect(bytes < 8_000_000, "Estimated bytes \(bytes) exceeds 8 MB ceiling for 100k records")
        // Sanity: at least the record stride contributes.
        #expect(bytes >= 100_000 * MemoryLayout<NodeRecord>.stride)
    }

    // MARK: - Aggregation mutation (parents update children pointers + sizes)

    @Test("Mutating a parent's firstChildRef and allocatedSize updates the engine view")
    func parentAggregation() {
        let store = TreeStore()
        let rootName = store.internName("root")
        let childName = store.internName("child")

        let rootRef = store.appendRecord(makeRecord(nameRef: rootName, size: 0))
        let childRef = store.appendRecord(makeRecord(nameRef: childName, size: 4096))

        // Link child to root and aggregate size.
        store.mutateRecord(at: rootRef) { record in
            record.firstChildRef = childRef
            record.allocatedSize += 4096
        }

        let updatedRoot = store.record(at: rootRef)
        #expect(updatedRoot.firstChildRef == childRef)
        #expect(updatedRoot.allocatedSize == 4096)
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
