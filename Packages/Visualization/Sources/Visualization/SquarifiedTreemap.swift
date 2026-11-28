import Foundation
import CoreGraphics
import Scanner

/// One laid-out cell in a treemap rendering. Pure value type — consumed by SwiftUI Canvas
/// and by the accessibility overlay.
public struct LaidCell: Sendable, Equatable, Identifiable {
    public var id: NodeRef { nodeRef }
    public let nodeRef: NodeRef
    public let rect: CGRect
    public let depth: Int
    public let allocatedSize: Int64
    public let name: String
    public let categoryHue: Double          // 0–1 for HSB color derivation
    public let isDirectory: Bool

    public init(
        nodeRef: NodeRef,
        rect: CGRect,
        depth: Int,
        allocatedSize: Int64,
        name: String,
        categoryHue: Double,
        isDirectory: Bool
    ) {
        self.nodeRef = nodeRef
        self.rect = rect
        self.depth = depth
        self.allocatedSize = allocatedSize
        self.name = name
        self.categoryHue = categoryHue
        self.isDirectory = isDirectory
    }
}

/// Squarified treemap layout — Bruls, Huijsen, van Wijk (2000). Greedy bin packing
/// along the short side, switching strips when the worst aspect ratio would worsen.
/// Pure function with no view dependencies; output is a flat array of `LaidCell` per
/// visible level (children of `currentRoot` only — drill-in re-roots and re-lays out).
///
/// Sub-pixel culling: cells whose rect.width < 2 or rect.height < 2 are dropped from
/// the output. Their area is **not** redistributed to siblings (matches GrandPerspective
/// behavior).
public enum SquarifiedTreemap {
    public static let minCellDimension: CGFloat = 2.0

    /// Lay out the children of `currentRoot` into the given bounds.
    public static func layout(
        of currentRoot: NodeRef,
        in snapshot: TreeSnapshot,
        bounds: CGRect,
        palette: ColorPalette = .default
    ) -> [LaidCell] {
        guard currentRoot.isValid, bounds.width > 0, bounds.height > 0 else { return [] }

        // Gather children + sort by size descending.
        let childRefs = snapshot.children(of: currentRoot)
        let parentRecord = snapshot.record(at: currentRoot)
        let parentSize = parentRecord.allocatedSize

        guard parentSize > 0, !childRefs.isEmpty else { return [] }

        // Build (ref, size, name) tuples; filter zero-size children up front.
        let items: [LayoutItem] = childRefs
            .map { ref -> LayoutItem in
                let record = snapshot.record(at: ref)
                return LayoutItem(
                    ref: ref,
                    size: record.allocatedSize,
                    name: snapshot.name(record.nameRef),
                    flags: record.flags
                )
            }
            .filter { $0.size > 0 }
            .sorted { $0.size > $1.size }

        guard !items.isEmpty else { return [] }

        // Allocate the bounds proportionally to sum-of-item-sizes. If parent.size > sum-of-children
        // (e.g., when hardlink secondaries contribute 0), we use sum-of-children as the divisor —
        // children visually fill the bounds.
        let sumOfSizes = items.reduce(Int64(0)) { $0 + $1.size }

        var laid: [LaidCell] = []
        squarify(
            items: items,
            sumOfSizes: sumOfSizes,
            remaining: bounds,
            depth: 0,
            palette: palette,
            into: &laid
        )

        // Cull sub-pixel rects.
        return laid.filter { cell in
            cell.rect.width >= minCellDimension && cell.rect.height >= minCellDimension
        }
    }

    // MARK: - Squarify algorithm

    private static func squarify(
        items: [LayoutItem],
        sumOfSizes: Int64,
        remaining: CGRect,
        depth: Int,
        palette: ColorPalette,
        into laid: inout [LaidCell]
    ) {
        var remainingRect = remaining
        var remainingSum = sumOfSizes

        // Index cursor over the sorted `items` instead of mutating a queue. The current row is
        // the half-open index range `[rowStart, cursor)`; extending it is an O(1) cursor bump
        // plus an O(1) running-sum update — no `row + [item]` reallocation and no
        // `queue.removeFirst()` element shifting (formerly O(R²) over a strip of R items).
        var cursor = 0
        while cursor < items.count {
            let shortSide = min(remainingRect.width, remainingRect.height)
            let totalArea = remainingRect.width * remainingRect.height
            let rowStart = cursor
            var rowSum: Int64 = 0
            var bestWorst: Double = .infinity

            // Greedy: keep adding items to the row while the worst aspect ratio doesn't worsen.
            // Items are sorted descending, so the candidate row's min/max sizes are tracked
            // incrementally (max = first item, min = the newest/smallest item).
            while cursor < items.count {
                let candidateSum = rowSum + items[cursor].size
                let candidateMax = items[rowStart].size          // largest (sorted desc)
                let candidateMin = items[cursor].size            // smallest in the candidate
                let worst = worstAspectRatio(
                    rowSum: candidateSum,
                    rowMin: candidateMin,
                    rowMax: candidateMax,
                    shortSide: shortSide,
                    totalArea: totalArea,
                    totalSum: remainingSum
                )
                if worst <= bestWorst {
                    rowSum = candidateSum
                    bestWorst = worst
                    cursor += 1
                } else {
                    break
                }
            }

            let rowSlice = items[rowStart..<cursor]
            // Emit the row along the short side; subtract its strip from remainingRect.
            let (rects, consumedRect) = layOutRow(
                rowSlice,
                rowSum: rowSum,
                in: remainingRect,
                totalSum: remainingSum
            )
            for (item, rect) in zip(rowSlice, rects) {
                laid.append(LaidCell(
                    nodeRef: item.ref,
                    rect: rect,
                    depth: depth,
                    allocatedSize: item.size,
                    name: item.name,
                    categoryHue: palette.hue(forName: item.name, flags: item.flags),
                    isDirectory: NodeFlags.has(NodeFlags.isDirectory, in: item.flags)
                ))
            }
            // Subtract the consumed strip from the remaining rectangle.
            remainingRect = remainingRect.subtracting(consumedRect)
            remainingSum -= rowSum
        }
    }

    /// Worst aspect ratio if we lay a row (summing to `rowSum`, with smallest item `rowMin`
    /// and largest item `rowMax`) along the strip of width `shortSide`, whose proportional
    /// area is `(rowSum / totalSum) × totalArea`. Only the smallest and largest cells can
    /// produce the worst ratio, so passing min/max avoids iterating the whole row — preserving
    /// the original arithmetic exactly.
    private static func worstAspectRatio(
        rowSum: Int64,
        rowMin: Int64,
        rowMax: Int64,
        shortSide: CGFloat,
        totalArea: CGFloat,
        totalSum: Int64
    ) -> Double {
        guard rowSum > 0, totalSum > 0, shortSide > 0 else { return .infinity }
        let rowArea = Double(rowSum) / Double(totalSum) * Double(totalArea)
        // Strip width along the long axis: rowArea / shortSide.
        let strip = rowArea / Double(shortSide)
        guard strip > 0 else { return .infinity }
        var worst: Double = 0
        for size in [rowMax, rowMin] {
            // Each cell's extent along the short axis: proportional to its share of rowSum.
            let cellShort = Double(shortSide) * Double(size) / Double(rowSum)
            guard cellShort > 0 else { return .infinity }
            let ratio = max(strip / cellShort, cellShort / strip)
            if ratio > worst { worst = ratio }
        }
        return worst
    }

    /// Lay out one row along the short side of `rect`. Returns the per-item rects and the
    /// consumed strip subrect. Operates over an `ArraySlice` to avoid copying the row.
    private static func layOutRow(
        _ row: ArraySlice<LayoutItem>,
        rowSum: Int64,
        in rect: CGRect,
        totalSum: Int64
    ) -> ([CGRect], CGRect) {
        guard !row.isEmpty, totalSum > 0, rowSum > 0 else { return ([], .zero) }
        let rowArea = Double(rowSum) / Double(totalSum) * Double(rect.width * rect.height)
        let horizontal = rect.width <= rect.height
        let shortSide = horizontal ? rect.width : rect.height
        let strip = CGFloat(rowArea / Double(shortSide))

        var rects: [CGRect] = []
        rects.reserveCapacity(row.count)
        var offset: CGFloat = 0

        for item in row {
            let cellShort = shortSide * CGFloat(Double(item.size) / Double(rowSum))
            if horizontal {
                rects.append(CGRect(x: rect.minX + offset, y: rect.minY, width: cellShort, height: strip))
            } else {
                rects.append(CGRect(x: rect.minX, y: rect.minY + offset, width: strip, height: cellShort))
            }
            offset += cellShort
        }

        let consumed: CGRect
        if horizontal {
            consumed = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: strip)
        } else {
            consumed = CGRect(x: rect.minX, y: rect.minY, width: strip, height: rect.height)
        }
        return (rects, consumed)
    }
}

/// Internal layout item (NodeRef + cached size/name/flags).
private struct LayoutItem {
    let ref: NodeRef
    let size: Int64
    let name: String
    let flags: UInt8
}

private extension CGRect {
    /// Subtract the strip rect from `self`, returning the remaining rectangle. Assumes the
    /// strip was laid along one edge of `self` (which is how `layOutRow` produces it).
    func subtracting(_ strip: CGRect) -> CGRect {
        // The strip touches one full edge — figure out which.
        if strip.minY == minY && strip.height < height && strip.width == width {
            // Strip along the top edge → remaining is below.
            return CGRect(x: minX, y: minY + strip.height, width: width, height: height - strip.height)
        }
        if strip.minX == minX && strip.width < width && strip.height == height {
            // Strip along the left edge → remaining is to the right.
            return CGRect(x: minX + strip.width, y: minY, width: width - strip.width, height: height)
        }
        // Strip filled the whole remaining rect; nothing left.
        return .zero
    }
}
