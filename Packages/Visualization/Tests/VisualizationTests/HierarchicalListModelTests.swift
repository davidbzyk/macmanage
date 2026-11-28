import Testing
import Foundation
@testable import Scanner
@testable import Visualization

@Suite("HierarchicalListModel — row builder + breadcrumb + sort")
struct HierarchicalListModelTests {

    /// Build a small tree directly via TreeStore so we don't need to run the full ScanEngine
    /// for unit tests.
    private func smallSnapshot() -> (TreeSnapshot, NodeRef) {
        let store = TreeStore()
        // root (1000 total)
        // ├── a (300)
        // ├── b (500)
        // └── c (200)
        let rootName = store.internName("root")
        let aName = store.internName("a")
        let bName = store.internName("b")
        let cName = store.internName("c")

        let rootRef = store.appendRecord(NodeRecord(
            parentRef: .invalid,
            firstChildRef: .invalid,
            nextSiblingRef: .invalid,
            nameRef: rootName,
            allocatedSize: 1000,
            mtime: 0,
            flags: NodeFlags.isDirectory
        ))
        let aRef = store.appendRecord(NodeRecord(
            parentRef: rootRef, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: aName, allocatedSize: 300, mtime: 0, flags: 0
        ))
        let bRef = store.appendRecord(NodeRecord(
            parentRef: rootRef, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: bName, allocatedSize: 500, mtime: 0, flags: 0
        ))
        let cRef = store.appendRecord(NodeRecord(
            parentRef: rootRef, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: cName, allocatedSize: 200, mtime: 0, flags: 0
        ))

        store.mutateRecord(at: rootRef) { $0.firstChildRef = aRef }
        store.mutateRecord(at: aRef) { $0.nextSiblingRef = bRef }
        store.mutateRecord(at: bRef) { $0.nextSiblingRef = cRef }

        return (store.freeze(), rootRef)
    }

    @Test("Rows default to size-descending order")
    func sizeDescending() {
        let (snap, root) = smallSnapshot()
        let rows = HierarchicalListModel.rows(of: root, in: snap)
        #expect(rows.map(\.name) == ["b", "a", "c"])
    }

    @Test("Percentage of parent computed correctly")
    func percentageOfParent() {
        let (snap, root) = smallSnapshot()
        let rows = HierarchicalListModel.rows(of: root, in: snap)
        let b = rows.first { $0.name == "b" }!
        // b = 500 of 1000 = 50%
        #expect(abs(b.percentageOfParent - 0.5) < 0.001)
        #expect(b.formattedPercentage == "50.0%")
    }

    @Test("Bar fills are proportional to percentage")
    func barFill() {
        let (snap, root) = smallSnapshot()
        let rows = HierarchicalListModel.rows(of: root, in: snap)
        let b = rows.first { $0.name == "b" }! // 50% → 6 full blocks of 12
        let fullCount = b.bar.filter { $0 == "█" }.count
        #expect(fullCount == 6, "expected 6 full blocks, got \(fullCount): '\(b.bar)'")
    }

    @Test("Bar fills round to nearest for fractional percentages")
    func barRounding() {
        let pct04 = ListRow.makeBar(for: 0.04)  // 0.04 * 12 = 0.48 → 0 full
        let pct05 = ListRow.makeBar(for: 0.05)  // 0.05 * 12 = 0.60 → 1 full
        #expect(pct04.filter { $0 == "█" }.count == 0)
        #expect(pct05.filter { $0 == "█" }.count == 1)
    }

    @Test("Name-ascending sort orders alphabetically")
    func nameAscending() {
        let (snap, root) = smallSnapshot()
        let rows = HierarchicalListModel.rows(of: root, in: snap, sortedBy: .nameAscending)
        #expect(rows.map(\.name) == ["a", "b", "c"])
    }

    @Test("Size-ascending sort inverts the default order")
    func sizeAscending() {
        let (snap, root) = smallSnapshot()
        let rows = HierarchicalListModel.rows(of: root, in: snap, sortedBy: .sizeAscending)
        #expect(rows.map(\.name) == ["c", "a", "b"])
    }

    /// root with a (mtime 300), b (mtime 100) and c (mtime 200), all the same size.
    private func datedSnapshot() -> (TreeSnapshot, NodeRef) {
        let store = TreeStore()
        let rootRef = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("root"), allocatedSize: 300, mtime: 300, flags: NodeFlags.isDirectory
        ))
        var previous = NodeRef.invalid
        for (name, mtime) in [("a", Int32(300)), ("b", 100), ("c", 200)] {
            let ref = store.appendRecord(NodeRecord(
                parentRef: rootRef, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: store.internName(name), allocatedSize: 100, mtime: mtime, flags: 0
            ))
            if previous.isValid {
                store.mutateRecord(at: previous) { $0.nextSiblingRef = ref }
            } else {
                store.mutateRecord(at: rootRef) { $0.firstChildRef = ref }
            }
            previous = ref
        }
        return (store.freeze(), rootRef)
    }

    /// Newest-first and oldest-first follow each row's modification time.
    @Test("Modified sorts order rows by modification time")
    func modifiedSorts() {
        let (snap, root) = datedSnapshot()
        #expect(HierarchicalListModel.rows(of: root, in: snap, sortedBy: .modifiedDescending).map(\.name) == ["a", "c", "b"])
        #expect(HierarchicalListModel.rows(of: root, in: snap, sortedBy: .modifiedAscending).map(\.name) == ["b", "c", "a"])
    }

    /// A clicked column header maps to the matching sort order and direction.
    @Test("Table header comparators map to list sort orders")
    func headerComparatorsMapToSortOrders() {
        typealias Order = HierarchicalListModel
        #expect(Order.sortOrder(for: []) == .sizeDescending)
        #expect(Order.sortOrder(for: [KeyPathComparator(\ListRow.modificationTime, order: .reverse)]) == .modifiedDescending)
        #expect(Order.sortOrder(for: [KeyPathComparator(\ListRow.modificationTime)]) == .modifiedAscending)
        #expect(Order.sortOrder(for: [KeyPathComparator(\ListRow.name)]) == .nameAscending)
        #expect(Order.sortOrder(for: [KeyPathComparator(\ListRow.name, order: .reverse)]) == .nameDescending)
        #expect(Order.sortOrder(for: [KeyPathComparator(\ListRow.allocatedSize)]) == .sizeAscending)
        #expect(Order.sortOrder(for: [KeyPathComparator(\ListRow.percentageOfParent, order: .reverse)]) == .sizeDescending)
    }

    @Test("Parent size of 0 produces 0% rows without crashing")
    func zeroParentSize() {
        let store = TreeStore()
        let rootName = store.internName("empty")
        let aName = store.internName("a")
        let rootRef = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: rootName, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let aRef = store.appendRecord(NodeRecord(
            parentRef: rootRef, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: aName, allocatedSize: 0, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: rootRef) { $0.firstChildRef = aRef }
        let snap = store.freeze()
        let rows = HierarchicalListModel.rows(of: rootRef, in: snap)
        #expect(rows.count == 1)
        #expect(rows[0].percentageOfParent == 0.0)
        #expect(rows[0].formattedPercentage == "0.0%")
    }

    @Test("Empty current root returns no rows")
    func emptyRoot() {
        let (snap, _) = smallSnapshot()
        let rows = HierarchicalListModel.rows(of: .invalid, in: snap)
        #expect(rows.isEmpty)
    }

    @Test("Formatted size produces non-empty output for a range of byte counts")
    func sizeFormatting() {
        // We don't pin exact strings — locale and ByteCountFormatter version variants differ
        // ("Zero bytes" vs "Zero KB" vs "0 bytes" across macOS releases). Check the shape.
        let zero = ListRow.formatBytes(0)
        let small = ListRow.formatBytes(500)
        let kb = ListRow.formatBytes(2_500)
        let gb = ListRow.formatBytes(2_500_000_000)
        #expect(!zero.isEmpty)
        #expect(!small.isEmpty)
        // 2.5 KB output should reference KB and have a non-zero numeric prefix.
        #expect(kb.uppercased().contains("KB") || kb.uppercased().contains("BYTES"))
        // 2.5 GB output should reference GB (or fall back to MB on older formatters).
        #expect(gb.uppercased().contains("GB") || gb.uppercased().contains("MB"))
    }

    // MARK: - Modified date

    /// The locale and zone the date tests pin, so the text does not depend on the machine.
    private static let posix = Locale(identifier: "en_US_POSIX")

    @Test("An unknown date (0) formats as an empty string")
    func modifiedUnknownIsEmpty() {
        #expect(ListRow.formatModified(0, locale: Self.posix, timeZone: .gmt) == "")
    }

    @Test("A known timestamp formats as an abbreviated date with no time")
    func modifiedKnownDate() {
        // 2026-10-14 12:00:00 UTC
        #expect(ListRow.formatModified(1_791_979_200, locale: Self.posix, timeZone: .gmt) == "Oct 14, 2026")
    }

    @Test("The time zone decides which calendar day a late-evening timestamp falls on")
    func modifiedHonoursTimeZone() throws {
        // 2026-10-14 23:30:00 UTC is already Oct 15 at +02:00.
        let plusTwo = try #require(TimeZone(secondsFromGMT: 7200))
        #expect(ListRow.formatModified(1_792_020_600, locale: Self.posix, timeZone: .gmt) == "Oct 14, 2026")
        #expect(ListRow.formatModified(1_792_020_600, locale: Self.posix, timeZone: plusTwo) == "Oct 15, 2026")
    }

    @Test("Rows carry the record's date, and a folder shows its newest change")
    func rowsCarryModificationTime() {
        let store = TreeStore()
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("root"), allocatedSize: 0, mtime: 5, flags: NodeFlags.isDirectory
        ))
        let dir = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("dir"), allocatedSize: 0, mtime: 1_000, flags: NodeFlags.isDirectory
        ))
        let file = store.appendRecord(NodeRecord(
            parentRef: dir, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("f.txt"), allocatedSize: 10, mtime: 2_000, flags: 0
        ))
        let unknown = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName("unknown"), allocatedSize: 1, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = dir }
        store.mutateRecord(at: dir) { $0.firstChildRef = file; $0.nextSiblingRef = unknown }
        store.aggregateBottomUp()
        let snap = store.freeze()

        let rootRows = HierarchicalListModel.rows(of: root, in: snap)
        #expect(rootRows.first { $0.name == "dir" }?.modificationTime == 2_000)
        #expect(rootRows.first { $0.name == "unknown" }?.modificationTime == 0)
        #expect(rootRows.first { $0.name == "unknown" }?.formattedModified == "")
        #expect(HierarchicalListModel.rows(of: dir, in: snap).first?.modificationTime == 2_000)
    }

    // MARK: - Breadcrumb

    @Test("Breadcrumb from root has one segment (the root itself)")
    func breadcrumbFromRoot() {
        let (snap, root) = smallSnapshot()
        let segments = HierarchicalListModel.breadcrumb(from: root, in: snap)
        #expect(segments.count == 1)
        #expect(segments[0].name == "root")
    }

    @Test("Breadcrumb from a child node walks back to the scan root")
    func breadcrumbFromChild() {
        let (snap, root) = smallSnapshot()
        let bRef = snap.children(of: root).first { snap.name(snap.record(at: $0).nameRef) == "b" }!
        let segments = HierarchicalListModel.breadcrumb(from: bRef, in: snap)
        #expect(segments.map(\.name) == ["root", "b"])
    }
}
