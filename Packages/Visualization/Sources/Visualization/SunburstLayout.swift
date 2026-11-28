import Foundation
import CoreGraphics
import Scanner

/// One ring segment of a sunburst: a file, a folder, or a group of small siblings merged together.
/// Angles are radians clockwise from 12 o'clock; radii are points from the center.
public struct LaidArc: Sendable, Equatable, Identifiable {
    /// Tells arcs apart; a group shares its folder's `nodeRef`, so `isGroup` keeps the two distinct.
    public struct ID: Sendable, Hashable {
        /// The arc's `nodeRef`.
        public let nodeRef: NodeRef
        /// Whether the arc is a group of small siblings.
        public let isGroup: Bool
    }

    /// This arc's identity.
    public var id: ID { ID(nodeRef: nodeRef, isGroup: isGroup) }
    /// The node drawn, or for a group the folder whose small children it merges.
    public let nodeRef: NodeRef
    /// Ring number, 1 for the current folder's children.
    public let depth: Int
    /// Where the arc starts, in radians clockwise from 12 o'clock.
    public let startRadians: Double
    /// Where the arc ends, in radians clockwise from 12 o'clock.
    public let endRadians: Double
    /// The ring's inner edge, in points from the center.
    public let innerRadius: CGFloat
    /// The ring's outer edge, in points from the center.
    public let outerRadius: CGFloat
    /// Bytes on disk the arc stands for.
    public let allocatedSize: Int64
    /// The node's name, or for a group its folder's name.
    public let name: String
    /// Hue (0–1) of the arc's top-level branch, nudged by where the arc sits inside that branch.
    public let hue: Double
    /// Whether the node is a folder; a group is not.
    public let isDirectory: Bool
    /// How many small siblings this arc merges, or 0 when it is a single node.
    public let groupCount: Int

    /// The arc's angle in radians.
    public var angularSpan: Double { endRadians - startRadians }
    /// Whether this arc stands for several small siblings rather than one node.
    public var isGroup: Bool { groupCount > 0 }

    /// An arc with every field given.
    public init(
        nodeRef: NodeRef, depth: Int, startRadians: Double, endRadians: Double, innerRadius: CGFloat,
        outerRadius: CGFloat, allocatedSize: Int64, name: String, hue: Double, isDirectory: Bool, groupCount: Int = 0
    ) {
        self.nodeRef = nodeRef
        self.depth = depth
        self.startRadians = startRadians
        self.endRadians = endRadians
        self.innerRadius = innerRadius
        self.outerRadius = outerRadius
        self.allocatedSize = allocatedSize
        self.name = name
        self.hue = hue
        self.isDirectory = isDirectory
        self.groupCount = groupCount
    }
}

/// Radial sunburst layout: each child's angle is its share of its parent's size, one ring per level.
/// Children too thin to see merge into one group arc per folder; drilling in shows them.
public enum SunburstLayout {
    /// Children narrower than 1.5° merge into their folder's group arc.
    public static let minAngularSpanRadians: Double = .pi / 180 * 1.5
    /// A group (or a lone small child) narrower than 0.5° is not drawn at all.
    public static let minDrawnSpanRadians: Double = .pi / 180 * 0.5
    /// Rings drawn below the current folder.
    public static let defaultMaxDepth: Int = 5
    /// The most a descendant's hue drifts from its branch hue, end to end of the branch.
    static let maxHueSpread = 0.06

    /// Lays out `currentRoot`'s subtree in `maxDepth` rings from `innerRadius` (the center hole) to
    /// `maxRadius`. The root itself is not emitted; the view shows it in the center.
    /// `skippingLargest` leaves out the root's largest children and spreads the rest over the circle,
    /// which is how a first-ring group is opened.
    public static func layout(
        of currentRoot: NodeRef,
        in snapshot: TreeSnapshot,
        innerRadius: CGFloat,
        maxRadius: CGFloat,
        maxDepth: Int = defaultMaxDepth,
        skippingLargest: Int = 0
    ) -> [LaidArc] {
        guard currentRoot.isValid, maxRadius > innerRadius, maxDepth > 0 else { return [] }
        let ring = Ring(inner: innerRadius, width: (maxRadius - innerRadius) / CGFloat(maxDepth), maxDepth: maxDepth)
        var arcs: [LaidArc] = []
        layoutChildren(of: currentRoot, depth: 0, start: 0, end: 2 * .pi, branch: nil, ring: ring,
                       snapshot: snapshot, skip: skippingLargest, into: &arcs)
        return arcs
    }

    /// Hue of the `index`th of `count` top-level branches: evenly spaced from blue, stopping
    /// short of a full turn so the last branch never matches the first.
    static func branchHue(index: Int, count: Int) -> Double {
        let hue = 0.58 + Double(index) * 0.85 / Double(max(count, 1))
        return hue - floor(hue)
    }

    /// Whether a straight `width`×`height` label, centered on `arc` along its tangent, stays inside it
    /// with `padding` to spare on every side.
    public static func labelFits(_ arc: LaidArc, width: CGFloat, height: CGFloat, padding: CGFloat = 2) -> Bool {
        let mid = (arc.innerRadius + arc.outerRadius) / 2
        let near = mid - height / 2
        guard near > 0, near - padding >= arc.innerRadius else { return false }
        let far = ((mid + height / 2) * (mid + height / 2) + width * width / 4).squareRoot()
        guard far + padding <= arc.outerRadius else { return false }
        return 2 * Double(atan2(width / 2 + padding, near)) <= arc.angularSpan
    }

    // MARK: - Recursion

    /// Ring geometry: where ring 1 starts, how wide each ring is, and how many rings there are.
    private struct Ring {
        /// Where ring 1 starts: the center hole's radius.
        let inner: CGFloat
        /// Width of every ring.
        let width: CGFloat
        /// How many rings there are.
        let maxDepth: Int

        /// Inner and outer radius of ring `depth`.
        func radii(at depth: Int) -> (inner: CGFloat, outer: CGFloat) {
            let start = inner + CGFloat(depth - 1) * width
            return (start, start + width)
        }
    }

    /// A top-level branch: its base hue, the angles it covers, and how far hues drift inside it.
    private struct Branch {
        /// The branch's base hue, 0–1.
        let hue: Double
        /// Where the branch starts, in radians.
        let start: Double
        /// Where the branch ends, in radians.
        let end: Double
        /// How far hues drift across the branch, end to end.
        let spread: Double

        /// The hue for an arc whose middle sits at `angle`, drifting up to half the spread either way.
        func hue(at angle: Double) -> Double {
            let t = end > start ? (angle - start) / (end - start) : 0.5
            let hue = self.hue + (t - 0.5) * spread
            return hue - floor(hue)
        }
    }

    /// Emits arcs for the children of `ref`, which covers `start`..<`end` and sits at `depth`, minus its
    /// `skip` largest. Children are laid largest first; the thin ones at the end merge into one group arc.
    private static func layoutChildren(
        of ref: NodeRef, depth: Int, start: Double, end: Double, branch: Branch?,
        ring: Ring, snapshot: TreeSnapshot, skip: Int = 0, into arcs: inout [LaidArc]
    ) {
        guard depth < ring.maxDepth else { return }
        // Ties break by position so the same children are skipped on every layout.
        let children = Array(snapshot.children(of: ref)
            .map { (ref: $0, size: snapshot.record(at: $0).allocatedSize) }
            .sorted { $0.size != $1.size ? $0.size > $1.size
                : ($0.ref.segmentIndex, $0.ref.recordIndex) < ($1.ref.segmentIndex, $1.ref.recordIndex) }
            .dropFirst(skip))
        let total = skip > 0 ? children.reduce(Int64(0)) { $0 + $1.size } : snapshot.record(at: ref).allocatedSize
        guard total > 0 else { return }
        let spans = children.map { (end - start) * Double($0.size) / Double(total) }
        let wide = spans.prefix { $0 >= minAngularSpanRadians }.count
        let smallSpan = spans[wide...].reduce(0, +)
        let drawsSmall = smallSpan >= minDrawnSpanRadians
        let branchCount = wide + (drawsSmall ? 1 : 0)
        let step = 0.85 / Double(max(branchCount, 1))

        // The branch an arc at `index` covering `from`..<`to` belongs to: its own at the top ring.
        func branchFor(_ index: Int, _ from: Double, _ to: Double) -> Branch {
            branch ?? Branch(hue: branchHue(index: index, count: branchCount), start: from, end: to,
                             spread: min(maxHueSpread, step * 0.6))
        }

        var cursor = start
        for index in 0..<wide {
            let childEnd = cursor + spans[index]
            let childBranch = branchFor(index, cursor, childEnd)
            arcs.append(arc(for: children[index].ref, depth: depth + 1, from: cursor, to: childEnd,
                            branch: childBranch, ring: ring, snapshot: snapshot))
            layoutChildren(of: children[index].ref, depth: depth + 1, start: cursor, end: childEnd,
                           branch: childBranch, ring: ring, snapshot: snapshot, into: &arcs)
            cursor = childEnd
        }
        guard drawsSmall else { return }
        let smallEnd = cursor + smallSpan
        let smallBranch = branchFor(wide, cursor, smallEnd)
        if children.count - wide == 1 {
            let only = children[wide].ref
            arcs.append(arc(for: only, depth: depth + 1, from: cursor, to: smallEnd, branch: smallBranch,
                            ring: ring, snapshot: snapshot))
            layoutChildren(of: only, depth: depth + 1, start: cursor, end: smallEnd, branch: smallBranch,
                           ring: ring, snapshot: snapshot, into: &arcs)
        } else {
            let size = children[wide...].reduce(Int64(0)) { $0 + $1.size }
            arcs.append(arc(for: ref, depth: depth + 1, from: cursor, to: smallEnd, branch: smallBranch,
                            ring: ring, snapshot: snapshot, group: (count: children.count - wide, size: size)))
        }
    }

    /// The arc for `ref` at `depth` covering `from`..<`to`, or with `group` set, the arc that
    /// merges `group.count` of `ref`'s small children totalling `group.size` bytes.
    private static func arc(
        for ref: NodeRef, depth: Int, from: Double, to: Double, branch: Branch, ring: Ring,
        snapshot: TreeSnapshot, group: (count: Int, size: Int64)? = nil
    ) -> LaidArc {
        let record = snapshot.record(at: ref)
        let radii = ring.radii(at: depth)
        return LaidArc(
            nodeRef: ref,
            depth: depth,
            startRadians: from,
            endRadians: to,
            innerRadius: radii.inner,
            outerRadius: radii.outer,
            allocatedSize: group?.size ?? record.allocatedSize,
            name: snapshot.name(record.nameRef),
            hue: branch.hue(at: (from + to) / 2),
            isDirectory: group == nil && NodeFlags.has(NodeFlags.isDirectory, in: record.flags),
            groupCount: group?.count ?? 0
        )
    }
}
