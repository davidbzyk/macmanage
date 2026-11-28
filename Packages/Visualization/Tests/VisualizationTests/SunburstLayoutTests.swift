import Testing
import Foundation
import CoreGraphics
@testable import Scanner
@testable import Visualization

@Suite("SunburstLayout — radial layout invariants")
struct SunburstLayoutTests {

    /// Build a small two-level tree:
    ///   root (1000)
    ///   ├── a (500)
    ///   ├── b (300)
    ///   └── c (200)
    private func twoLevelSnapshot() -> (TreeSnapshot, NodeRef) {
        let store = TreeStore()
        let rN = store.internName("root")
        let aN = store.internName("a")
        let bN = store.internName("b")
        let cN = store.internName("c")
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: rN, allocatedSize: 1000, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let a = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: aN, allocatedSize: 500, mtime: 0, flags: 0
        ))
        let b = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: bN, allocatedSize: 300, mtime: 0, flags: 0
        ))
        let c = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: cN, allocatedSize: 200, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = a }
        store.mutateRecord(at: a) { $0.nextSiblingRef = b }
        store.mutateRecord(at: b) { $0.nextSiblingRef = c }
        return (store.freeze(), root)
    }

    @Test("Children at depth 1 sum to a full 360°")
    func angularSumFullCircle() {
        let (snap, root) = twoLevelSnapshot()
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        let depthOneArcs = arcs.filter { $0.depth == 1 }
        let totalSpan = depthOneArcs.reduce(0.0) { $0 + $1.angularSpan }
        #expect(abs(totalSpan - 2 * .pi) < 1e-9,
                "depth-1 arcs sum to \(totalSpan), expected \(2 * Double.pi)")
    }

    @Test("Arc spans are proportional to allocatedSize")
    func spansProportional() {
        let (snap, root) = twoLevelSnapshot()
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        let byName: [String: Double] = Dictionary(uniqueKeysWithValues: arcs.filter { $0.depth == 1 }.map { ($0.name, $0.angularSpan) })
        // a=500/1000=50% → π;  b=300/1000=30% → 0.6π;  c=200/1000=20% → 0.4π
        #expect(abs(byName["a"]! - .pi) < 1e-9)
        #expect(abs(byName["b"]! - 0.6 * .pi) < 1e-9)
        #expect(abs(byName["c"]! - 0.4 * .pi) < 1e-9)
    }

    @Test("Root itself is not emitted at depth 0")
    func rootNotEmitted() {
        let (snap, root) = twoLevelSnapshot()
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        #expect(!arcs.contains { $0.depth == 0 })
    }

    @Test("Ring 1 starts at the center hole and the last ring ends at maxRadius")
    func ringBoundaries() {
        let (snap, root) = branchingSnapshot()
        let inner: CGFloat = 20
        let outer: CGFloat = 100
        let maxDepth = 2
        let ringWidth = (outer - inner) / CGFloat(maxDepth)
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: inner, maxRadius: outer, maxDepth: maxDepth)
        #expect(arcs.map(\.depth).max() == maxDepth)
        for arc in arcs {
            let expectedInner = inner + CGFloat(arc.depth - 1) * ringWidth
            #expect(abs(arc.innerRadius - expectedInner) < 1e-6)
            #expect(abs(arc.outerRadius - (expectedInner + ringWidth)) < 1e-6)
            #expect(arc.outerRadius <= outer + 1e-6)
        }
    }

    @Test("Children under the minimum span merge into one group arc that keeps their share")
    func thinChildrenGroup() {
        let (snap, root) = bigPlusTiny(tinyCount: 1000, tinySize: 10)
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        #expect(arcs.count == 2, "expected big + one group, got \(arcs.count)")
        let group = arcs.first { $0.isGroup }
        #expect(group?.groupCount == 1000)
        #expect(group?.allocatedSize == 10_000)
        #expect(group?.nodeRef == root)
        #expect(abs((group?.angularSpan ?? 0) - 0.01 * 2 * .pi) < 1e-9)
        #expect(Set(arcs.map(\.id)).count == arcs.count, "a group must not share an id with any arc")
    }

    @Test("Skipping the largest children spreads a first-ring group's members over the full circle")
    func openFirstRingGroup() {
        let (snap, root) = bigPlusTiny(tinyCount: 10, tinySize: 1_000)
        let grouped = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        let group = grouped.first { $0.isGroup && $0.depth == 1 }
        #expect(group?.groupCount == 10)

        let skip = snap.children(of: root).count - (group?.groupCount ?? 0)
        let opened = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100, skippingLargest: skip)
        #expect(opened.map(\.name).sorted() == (0..<10).map { "t\($0)" }.sorted())
        #expect(!opened.contains { $0.isGroup })
        #expect(abs(opened.reduce(0.0) { $0 + $1.angularSpan } - 2 * .pi) < 1e-9)
    }

    @Test("A lone thin child is drawn as itself, and one too thin to see is dropped")
    func loneThinChild() {
        // 4/1000 of a turn is 1.44°: under the 1.5° group limit, over the 0.5° drawing limit.
        let (snap, root) = bigPlusTiny(tinyCount: 1, tinySize: 4_000)
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        #expect(arcs.map(\.name).sorted() == ["big", "t0"])
        #expect(!arcs.contains { $0.isGroup })

        let (tinySnap, tinyRoot) = bigPlusTiny(tinyCount: 1, tinySize: 1_000)
        #expect(SunburstLayout.layout(of: tinyRoot, in: tinySnap, innerRadius: 20, maxRadius: 100).map(\.name) == ["big"])
    }

    @Test("Descendants keep their top-level branch's hue; branches get distinct hues")
    func branchHues() {
        let (snap, root) = branchingSnapshot()
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        let hue = Dictionary(uniqueKeysWithValues: arcs.map { ($0.name, $0.hue) })
        for child in ["a1", "a2"] {
            #expect(abs(hue[child]! - hue["a"]!) <= SunburstLayout.maxHueSpread / 2 + 1e-9)
        }
        #expect(abs(hue["b1"]! - hue["b"]!) <= SunburstLayout.maxHueSpread / 2 + 1e-9)
        #expect(abs(hue["a"]! - hue["b"]!) > 0.3, "two branches should sit far apart on the color wheel")
        #expect(hue["a1"]! != hue["a2"]!, "siblings drift a little so neighbours read apart")
    }

    @Test("A label fits a wide, thick arc and not a thin or short one")
    func labelFitting() {
        let arc = { (span: Double, inner: CGFloat, outer: CGFloat) in
            LaidArc(nodeRef: .invalid, depth: 1, startRadians: 0, endRadians: span, innerRadius: inner,
                    outerRadius: outer, allocatedSize: 1, name: "x", hue: 0, isDirectory: false)
        }
        #expect(SunburstLayout.labelFits(arc(.pi / 2, 100, 130), width: 40, height: 12))
        #expect(!SunburstLayout.labelFits(arc(0.1, 100, 130), width: 40, height: 12), "too short along the ring")
        #expect(!SunburstLayout.labelFits(arc(.pi / 2, 100, 110), width: 40, height: 12), "ring thinner than the text")
        #expect(!SunburstLayout.labelFits(arc(.pi, 20, 32), width: 60, height: 8), "ends bulge past the outer edge")
    }

    @Test("Layout respects maxDepth cap")
    func maxDepthCap() {
        // Build a 10-deep chain; layout with maxDepth=3 should produce arcs only up to depth 3.
        let store = TreeStore()
        let names = (0..<10).map { "level\($0)" }
        var refs: [NodeRef] = []
        var parent = NodeRef.invalid
        for name in names {
            let nameRef = store.internName(name)
            let ref = store.appendRecord(NodeRecord(
                parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: nameRef, allocatedSize: 100, mtime: 0, flags: NodeFlags.isDirectory
            ))
            if parent.isValid {
                store.mutateRecord(at: parent) { $0.firstChildRef = ref }
            }
            refs.append(ref)
            parent = ref
        }
        let snap = store.freeze()
        let arcs = SunburstLayout.layout(of: refs[0], in: snap, innerRadius: 20, maxRadius: 100, maxDepth: 3)
        let maxDepthSeen = arcs.map(\.depth).max() ?? 0
        #expect(maxDepthSeen <= 3, "expected max depth 3, got \(maxDepthSeen)")
    }

    @Test("Zero parent size produces no arcs")
    func zeroParentSize() {
        let store = TreeStore()
        let n = store.internName("root")
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: n, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory
        ))
        let cN = store.internName("c")
        let c = store.appendRecord(NodeRecord(
            parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: cN, allocatedSize: 100, mtime: 0, flags: 0
        ))
        store.mutateRecord(at: root) { $0.firstChildRef = c }
        let snap = store.freeze()
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 20, maxRadius: 100)
        #expect(arcs.isEmpty)
    }

    @Test("Zero or negative ring width returns empty")
    func zeroRingWidth() {
        let (snap, root) = twoLevelSnapshot()
        let arcs = SunburstLayout.layout(of: root, in: snap, innerRadius: 100, maxRadius: 100)
        #expect(arcs.isEmpty)
    }

    /// root (1000) holding folder a (600: a1 400, a2 200) and folder b (400: b1 400).
    private func branchingSnapshot() -> (TreeSnapshot, NodeRef) {
        let store = TreeStore()
        let root = add(store, "root", 1000, parent: .invalid, dir: true)
        let a = add(store, "a", 600, parent: root, dir: true)
        let b = add(store, "b", 400, parent: root, dir: true)
        let a1 = add(store, "a1", 400, parent: a, dir: false)
        let a2 = add(store, "a2", 200, parent: a, dir: false)
        let b1 = add(store, "b1", 400, parent: b, dir: false)
        link(store, root, [a, b])
        link(store, a, [a1, a2])
        link(store, b, [b1])
        return (store.freeze(), root)
    }

    /// A 1,000,000-byte root holding "big" plus `tinyCount` files of `tinySize` bytes named t0, t1…
    private func bigPlusTiny(tinyCount: Int, tinySize: Int64) -> (TreeSnapshot, NodeRef) {
        let store = TreeStore()
        let root = add(store, "root", 1_000_000, parent: .invalid, dir: true)
        let big = add(store, "big", 1_000_000 - Int64(tinyCount) * tinySize, parent: root, dir: false)
        let tiny = (0..<tinyCount).map { add(store, "t\($0)", tinySize, parent: root, dir: false) }
        link(store, root, [big] + tiny)
        return (store.freeze(), root)
    }

    /// Appends one record named `name` and returns its ref.
    private func add(_ store: TreeStore, _ name: String, _ size: Int64, parent: NodeRef, dir: Bool) -> NodeRef {
        store.appendRecord(NodeRecord(
            parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName(name), allocatedSize: size, mtime: 0, flags: dir ? NodeFlags.isDirectory : 0
        ))
    }

    /// Makes `children` the child list of `parent`, in order.
    private func link(_ store: TreeStore, _ parent: NodeRef, _ children: [NodeRef]) {
        store.mutateRecord(at: parent) { $0.firstChildRef = children.first ?? .invalid }
        for (left, right) in zip(children, children.dropFirst()) {
            store.mutateRecord(at: left) { $0.nextSiblingRef = right }
        }
    }
}
