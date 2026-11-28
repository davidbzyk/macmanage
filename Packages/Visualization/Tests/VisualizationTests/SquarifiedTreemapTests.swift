import Testing
import Foundation
import CoreGraphics
@testable import Scanner
@testable import Visualization

@Suite("SquarifiedTreemap — layout invariants")
struct SquarifiedTreemapTests {

    // MARK: - Helpers

    private func snapshot(rootSize: Int64, childSizes: [Int64], directoryFlags: Bool = false) -> (TreeSnapshot, NodeRef) {
        let store = TreeStore()
        let rootName = store.internName("root")
        let rootRef = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: rootName, allocatedSize: rootSize, mtime: 0, flags: NodeFlags.isDirectory
        ))
        var childRefs: [NodeRef] = []
        for (i, size) in childSizes.enumerated() {
            let nameRef = store.internName("c\(i).bin")
            let ref = store.appendRecord(NodeRecord(
                parentRef: rootRef, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: nameRef, allocatedSize: size, mtime: 0,
                flags: directoryFlags ? NodeFlags.isDirectory : 0
            ))
            childRefs.append(ref)
        }
        if let first = childRefs.first {
            store.mutateRecord(at: rootRef) { $0.firstChildRef = first }
            for i in 0..<(childRefs.count - 1) {
                store.mutateRecord(at: childRefs[i]) { $0.nextSiblingRef = childRefs[i + 1] }
            }
        }
        return (store.freeze(), rootRef)
    }

    private let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)

    // MARK: - Basic invariants

    @Test("Five children with descending sizes produce five cells")
    func basicLayout() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [50, 30, 10, 5, 5])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        #expect(cells.count == 5)
    }

    @Test("Total laid area equals bounds area within rounding")
    func areaConservation() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [50, 30, 10, 5, 5])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        let totalArea = cells.reduce(CGFloat(0)) { $0 + $1.rect.width * $1.rect.height }
        let expected = bounds.width * bounds.height
        let delta = abs(totalArea - expected)
        #expect(delta < 1.0, "areas sum to \(totalArea), expected ~\(expected), delta \(delta)")
    }

    @Test("No cell exceeds the bounds")
    func cellsWithinBounds() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [60, 25, 10, 3, 2])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        for cell in cells {
            #expect(bounds.contains(cell.rect), "cell \(cell.name) at \(cell.rect) escapes bounds")
        }
    }

    @Test("No two cells overlap meaningfully")
    func noCellOverlap() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [40, 30, 20, 8, 2])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        for i in 0..<cells.count {
            for j in (i + 1)..<cells.count {
                let a = cells[i].rect.insetBy(dx: 0.01, dy: 0.01)
                let b = cells[j].rect.insetBy(dx: 0.01, dy: 0.01)
                #expect(!a.intersects(b),
                        "cells overlap: \(cells[i].name) at \(a) vs \(cells[j].name) at \(b)")
            }
        }
    }

    @Test("Cell area is proportional to allocatedSize")
    func areaProportionality() {
        let (snap, root) = snapshot(rootSize: 1000, childSizes: [500, 300, 200])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        // Each cell's area should approximate (size/totalSize) × boundsArea.
        let total: Double = 1000
        let boundsArea = Double(bounds.width * bounds.height)
        for cell in cells {
            let expected = Double(cell.allocatedSize) / total * boundsArea
            let actual = Double(cell.rect.width * cell.rect.height)
            let pctErr = abs(actual - expected) / expected
            #expect(pctErr < 0.02, "cell \(cell.name) area \(actual), expected \(expected), err \(pctErr)")
        }
    }

    // MARK: - Aspect ratio

    @Test("Worst aspect ratio stays under 4:1 for typical input")
    func aspectRatioBounded() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [50, 30, 10, 5, 5])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        for cell in cells {
            let ratio = max(cell.rect.width / cell.rect.height, cell.rect.height / cell.rect.width)
            #expect(ratio < 4.0, "cell \(cell.name) has aspect ratio \(ratio)")
        }
    }

    // MARK: - Edge cases

    @Test("Single child fills the entire bounds")
    func singleChildFillsBounds() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [100])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        #expect(cells.count == 1)
        #expect(abs(cells[0].rect.width - bounds.width) < 0.01)
        #expect(abs(cells[0].rect.height - bounds.height) < 0.01)
    }

    @Test("Zero-size children are filtered out")
    func zeroSizeFiltered() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [50, 0, 50])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        #expect(cells.count == 2, "zero-size children should be dropped, got \(cells.count) cells")
    }

    @Test("Sub-pixel cells are culled (high-skew distribution)")
    func subPixelCulling() {
        // Highly skewed: one big, many tiny. The tiny ones should be culled below 2px.
        let childSizes: [Int64] = [99_000] + Array(repeating: 10, count: 100)
        let (snap, root) = snapshot(rootSize: 100_000, childSizes: childSizes)
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        // Big one survives; many tiny ones are culled.
        #expect(cells.count >= 1)
        #expect(cells.count < 101, "expected high-skew culling, got \(cells.count) cells")
        // Surviving cells all >= 2px on each side.
        for cell in cells {
            #expect(cell.rect.width >= SquarifiedTreemap.minCellDimension)
            #expect(cell.rect.height >= SquarifiedTreemap.minCellDimension)
        }
    }

    @Test("Empty children list returns empty layout")
    func emptyChildren() {
        let (snap, root) = snapshot(rootSize: 0, childSizes: [])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
        #expect(cells.isEmpty)
    }

    @Test("Zero-bounds returns empty layout")
    func zeroBounds() {
        let (snap, root) = snapshot(rootSize: 100, childSizes: [50, 50])
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: .zero)
        #expect(cells.isEmpty)
    }

    @Test("Invalid root returns empty layout")
    func invalidRoot() {
        let (snap, _) = snapshot(rootSize: 100, childSizes: [50, 50])
        let cells = SquarifiedTreemap.layout(of: .invalid, in: snap, bounds: bounds)
        #expect(cells.isEmpty)
    }

    // MARK: - Performance smoke

    @Test("Layout of 1000 cells completes quickly")
    func thousandCellsPerf() {
        let sizes: [Int64] = (1...1000).map { Int64(1001 - $0) } // descending sizes
        let totalSize = sizes.reduce(0, +)
        let (snap, root) = snapshot(rootSize: totalSize, childSizes: sizes)
        let start = ContinuousClock.now
        let cells = SquarifiedTreemap.layout(of: root, in: snap, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let elapsed = ContinuousClock.now - start
        let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        #expect(cells.count > 0)
        // Sanity: well under 50ms on any modern Mac. We're really just guarding against algorithmic regression.
        #expect(millis < 200, "1000-cell layout took \(millis)ms")
    }
}

@Suite("ColorPalette — file-category hue")
struct ColorPaletteTests {
    @Test("Documents map to the blue hue")
    func documentsHue() {
        let p = ColorPalette.default
        let docHue = p.hue(forName: "report.pdf", flags: 0)
        #expect(abs(docHue - 0.62) < 0.001)
    }

    @Test("Movies map to the purple hue")
    func moviesHue() {
        let p = ColorPalette.default
        let movieHue = p.hue(forName: "vacation.mp4", flags: 0)
        #expect(abs(movieHue - 0.78) < 0.001)
    }

    @Test("Directories use the neutral directory hue regardless of name")
    func directoryHue() {
        let p = ColorPalette.default
        let dirHue = p.hue(forName: "Movies", flags: NodeFlags.isDirectory)
        #expect(abs(dirHue - 0.58) < 0.001)
    }

    @Test("Unknown extension falls into the 'other' bucket")
    func unknownExtension() {
        let p = ColorPalette.default
        let h = p.hue(forName: "weird.xyz123", flags: 0)
        #expect(h == 0.0)
    }

    @Test("Name-token match catches cache directories")
    func nameTokenMatch() {
        let p = ColorPalette.default
        // node_modules-style: not an extension match, but a name-token match for "cache".
        let h = p.hue(forName: "user_cache_v2", flags: 0)
        #expect(h == 0.0, "name-token 'cache' is in the caches bucket which has hue 0.0 (gray-neutral)")
    }
}
