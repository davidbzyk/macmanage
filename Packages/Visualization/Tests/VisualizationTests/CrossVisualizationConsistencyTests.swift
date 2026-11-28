import Testing
import Foundation
import CoreGraphics
@testable import Scanner
@testable import Visualization

/// Load-bearing invariant: for any node, the three visualizations agree on size
/// shares. Specifically:
///   - HierarchicalListModel row percentages sum to 1.0 (modulo rounding)
///   - SquarifiedTreemap cell areas sum to bounds area
///   - SunburstLayout arc spans sum to 2π
/// AND each child's share in all three derives from the same (child.size / parent.size) ratio.
@Suite("Cross-visualization consistency — list ↔ treemap ↔ sunburst agreement")
struct CrossVisualizationConsistencyTests {

    /// Build a deterministic 4-level fixture so we can assert at depths 1, 2, and 3.
    private func fourLevelSnapshot() -> (TreeSnapshot, NodeRef) {
        let store = TreeStore()
        // root (1000)
        // ├── a (500)
        // │   ├── a1 (300)
        // │   └── a2 (200)
        // ├── b (300)
        // │   └── b1 (300)
        // └── c (200)
        let nR = store.internName("root")
        let nA = store.internName("a")
        let nA1 = store.internName("a1")
        let nA2 = store.internName("a2")
        let nB = store.internName("b")
        let nB1 = store.internName("b1")
        let nC = store.internName("c")

        let root = store.appendRecord(.dir(parent: .invalid, name: nR, size: 1000))
        let a    = store.appendRecord(.dir(parent: root, name: nA, size: 500))
        let a1   = store.appendRecord(.file(parent: a, name: nA1, size: 300))
        let a2   = store.appendRecord(.file(parent: a, name: nA2, size: 200))
        let b    = store.appendRecord(.dir(parent: root, name: nB, size: 300))
        let b1   = store.appendRecord(.file(parent: b, name: nB1, size: 300))
        let c    = store.appendRecord(.file(parent: root, name: nC, size: 200))

        // Wire child chains
        store.mutateRecord(at: root) { $0.firstChildRef = a }
        store.mutateRecord(at: a) { $0.nextSiblingRef = b }
        store.mutateRecord(at: b) { $0.nextSiblingRef = c }
        store.mutateRecord(at: a) { $0.firstChildRef = a1 }
        store.mutateRecord(at: a1) { $0.nextSiblingRef = a2 }
        store.mutateRecord(at: b) { $0.firstChildRef = b1 }

        return (store.freeze(), root)
    }

    @Test("List percentages sum to 1.0 at root")
    func listSumsAtRoot() {
        let (snap, root) = fourLevelSnapshot()
        let rows = HierarchicalListModel.rows(of: root, in: snap)
        let total = rows.reduce(0.0) { $0 + $1.percentageOfParent }
        #expect(abs(total - 1.0) < 1e-9, "list pct sum at root = \(total)")
    }

    @Test("Treemap cell areas sum to bounds area at root")
    func treemapSumsAtRoot() {
        let (snap, root) = fourLevelSnapshot()
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        let total = cells.reduce(CGFloat(0)) { $0 + $1.rect.width * $1.rect.height }
        let expected = bounds.width * bounds.height
        #expect(abs(total - expected) < 1.0, "treemap area sum = \(total), expected ~\(expected)")
    }

    @Test("Sunburst depth-1 arc spans sum to 2π at root")
    func sunburstSumsAtRoot() {
        let (snap, root) = fourLevelSnapshot()
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        let depth1 = arcs.filter { $0.depth == 1 }
        let total = depth1.reduce(0.0) { $0 + $1.angularSpan }
        #expect(abs(total - 2 * .pi) < 1e-9, "sunburst depth-1 span = \(total)")
    }

    /// The load-bearing test: for every child of every internal node at depths 1, 2, 3,
    /// the share-of-parent computed from each visualization equals the size-ratio share.
    @Test("Child shares agree across list, treemap, and sunburst (depths 1, 2, 3)")
    func allThreeAgreeAcrossDepths() {
        let (snap, root) = fourLevelSnapshot()

        // Walk all internal nodes and check shares at each.
        var queue: [(ref: NodeRef, depth: Int)] = [(root, 0)]
        while !queue.isEmpty {
            let (current, depth) = queue.removeFirst()
            guard depth <= 3 else { continue }
            let children = snap.children(of: current)
            guard !children.isEmpty else { continue }

            let parentSize = snap.record(at: current).allocatedSize
            guard parentSize > 0 else { continue }

            // Build per-child expected shares.
            let expectedShares: [(name: String, share: Double)] = children.map { ref in
                let rec = snap.record(at: ref)
                return (snap.name(rec.nameRef), Double(rec.allocatedSize) / Double(parentSize))
            }

            // List rows for this node.
            let rows = HierarchicalListModel.rows(of: current, in: snap, sortedBy: .nameAscending)
            for (name, expectedShare) in expectedShares {
                let row = rows.first { $0.name == name }!
                #expect(abs(row.percentageOfParent - expectedShare) < 1e-9,
                        "list share of \(name) at depth \(depth): got \(row.percentageOfParent), expected \(expectedShare)")
            }

            // Treemap cell areas for this node.
            let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            let cells = SquarifiedTreemap.layout(of: current, in: snap, bounds: bounds)
            let totalArea = Double(bounds.width * bounds.height)
            for (name, expectedShare) in expectedShares {
                let cell = cells.first { $0.name == name }!
                let cellArea = Double(cell.rect.width * cell.rect.height)
                let actualShare = cellArea / totalArea
                #expect(abs(actualShare - expectedShare) < 1e-3,
                        "treemap share of \(name) at depth \(depth): got \(actualShare), expected \(expectedShare)")
            }

            // Sunburst angular shares at this node — layout from the current node, take depth-1 arcs.
            let arcs = SunburstLayout.layout(of: current, in: snap, innerRadius: 10, maxRadius: 200)
            let depthOneArcs = arcs.filter { $0.depth == 1 }
            for (name, expectedShare) in expectedShares {
                let arc = depthOneArcs.first { $0.name == name }!
                let actualShare = arc.angularSpan / (2 * .pi)
                #expect(abs(actualShare - expectedShare) < 1e-9,
                        "sunburst share of \(name) at depth \(depth): got \(actualShare), expected \(expectedShare)")
            }

            for child in children {
                queue.append((child, depth + 1))
            }
        }
    }
}

// MARK: - Helpers

private extension NodeRecord {
    static func dir(parent: NodeRef, name: NameRef, size: Int64) -> NodeRecord {
        NodeRecord(
            parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: name, allocatedSize: size, mtime: 0, flags: NodeFlags.isDirectory
        )
    }
    static func file(parent: NodeRef, name: NameRef, size: Int64) -> NodeRecord {
        NodeRecord(
            parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: name, allocatedSize: size, mtime: 0, flags: 0
        )
    }
}
