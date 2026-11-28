import Testing
import Foundation
@testable import Scanner
@testable import Cleanup

@Suite("LargeFileFinder + StaleFileHeuristic — snapshot-only filters")
struct LargeFileAndStaleTests {

    // MARK: - LargeFileFinder

    @Test("LargeFileFinder returns files at or above threshold, descending by size")
    func largeFilesAboveThreshold() {
        let snap = makeSnapshot(files: [
            ("tiny", 1_000),
            ("medium", 50_000_000),
            ("big", 500_000_000),
            ("huge", 2_000_000_000),
        ])
        let result = LargeFileFinder().find(in: snap, threshold: 100_000_000)
        #expect(result.map(\.name) == ["huge", "big"])
        #expect(result[0].allocatedSize > result[1].allocatedSize)
    }

    @Test("LargeFileFinder excludes hardlink secondaries")
    func largeFilesExcludeHardlinkSecondaries() {
        let store = TreeStore()
        let rN = store.internName("root")
        let aN = store.internName("a")
        let bN = store.internName("b")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let a = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: aN, allocatedSize: 200_000_000, mtime: 0, flags: 0))
        let b = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: bN, allocatedSize: 200_000_000, mtime: 0, flags: NodeFlags.isHardlinkSecondary))
        store.mutateRecord(at: root) { $0.firstChildRef = a }
        store.mutateRecord(at: a) { $0.nextSiblingRef = b }
        let snap = store.freeze()

        let result = LargeFileFinder().find(in: snap, threshold: 100_000_000)
        #expect(result.count == 1)
        #expect(result[0].name == "a")
    }

    @Test("LargeFileFinder optionally includes directories")
    func largeFilesIncludeDirectories() {
        let store = TreeStore()
        let rN = store.internName("root")
        let dirN = store.internName("BigDir")
        let fN = store.internName("f")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let dir = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: dirN, allocatedSize: 500_000_000, mtime: 0, flags: NodeFlags.isDirectory))
        let leaf = store.appendRecord(NodeRecord(parentRef: dir, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: fN, allocatedSize: 500_000_000, mtime: 0, flags: 0))
        store.mutateRecord(at: root) { $0.firstChildRef = dir }
        store.mutateRecord(at: dir) { $0.firstChildRef = leaf }
        let snap = store.freeze()

        let withoutDirs = LargeFileFinder().find(in: snap, threshold: 100_000_000)
        #expect(withoutDirs.count == 1)
        let withDirs = LargeFileFinder().find(in: snap, threshold: 100_000_000, includeDirectories: true)
        #expect(withDirs.count == 2)
    }

    @Test("LargeFileFinder respects subtree root")
    func largeFilesFromSubtreeRoot() {
        let store = TreeStore()
        let rN = store.internName("root")
        let aN = store.internName("aDir")
        let bN = store.internName("bDir")
        let aFN = store.internName("aFile")
        let bFN = store.internName("bFile")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let aDir = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: aN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let aFile = store.appendRecord(NodeRecord(parentRef: aDir, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: aFN, allocatedSize: 200_000_000, mtime: 0, flags: 0))
        let bDir = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: bN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let bFile = store.appendRecord(NodeRecord(parentRef: bDir, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: bFN, allocatedSize: 300_000_000, mtime: 0, flags: 0))
        store.mutateRecord(at: root) { $0.firstChildRef = aDir }
        store.mutateRecord(at: aDir) { $0.nextSiblingRef = bDir; $0.firstChildRef = aFile }
        store.mutateRecord(at: bDir) { $0.firstChildRef = bFile }
        let snap = store.freeze()

        let onlyA = LargeFileFinder().find(in: snap, from: aDir, threshold: 100_000_000)
        #expect(onlyA.map(\.name) == ["aFile"])
    }

    // MARK: - StaleFileHeuristic

    @Test("StaleFileHeuristic returns files older than minAgeDays + larger than minSizeBytes")
    func staleFilesFiltered() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let oldSeconds = Int32(now.timeIntervalSince1970) - (400 * 86_400) // 400 days old
        let newSeconds = Int32(now.timeIntervalSince1970) - (30 * 86_400)  // 30 days old

        let store = TreeStore()
        let rN = store.internName("root")
        let oldBigN = store.internName("old-big")
        let oldSmallN = store.internName("old-small")
        let newBigN = store.internName("new-big")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let oldBig = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: oldBigN, allocatedSize: 10_000_000, mtime: oldSeconds, flags: 0))
        let oldSmall = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: oldSmallN, allocatedSize: 1_000, mtime: oldSeconds, flags: 0))
        let newBig = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: newBigN, allocatedSize: 10_000_000, mtime: newSeconds, flags: 0))
        store.mutateRecord(at: root) { $0.firstChildRef = oldBig }
        store.mutateRecord(at: oldBig) { $0.nextSiblingRef = oldSmall }
        store.mutateRecord(at: oldSmall) { $0.nextSiblingRef = newBig }
        let snap = store.freeze()

        let result = StaleFileHeuristic().filter(
            in: snap,
            criteria: StaleFileCriteria(minAgeDays: 365, minSizeBytes: 5_000_000),
            now: now
        )
        #expect(result.map(\.name) == ["old-big"], "only old-big satisfies both age and size")
        #expect(result[0].ageDays >= 365)
    }

    @Test("Files with mtime=0 are excluded (unknown age)")
    func unknownMtimeExcluded() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let store = TreeStore()
        let rN = store.internName("root")
        let unknownN = store.internName("unknown-age")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let unknown = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: unknownN, allocatedSize: 10_000_000, mtime: 0, flags: 0))
        store.mutateRecord(at: root) { $0.firstChildRef = unknown }
        let snap = store.freeze()

        let result = StaleFileHeuristic().filter(in: snap, now: now)
        #expect(result.isEmpty, "mtime=0 means unknown age; must not be classified as stale")
    }

    // MARK: - Helpers

    private func makeSnapshot(files: [(String, Int64)]) -> TreeSnapshot {
        let store = TreeStore()
        let rootName = store.internName("root")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rootName, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        var prev: NodeRef = .invalid
        for (name, size) in files {
            let nameRef = store.internName(name)
            let ref = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: nameRef, allocatedSize: size, mtime: 0, flags: 0))
            if prev.isValid {
                store.mutateRecord(at: prev) { $0.nextSiblingRef = ref }
            } else {
                store.mutateRecord(at: root) { $0.firstChildRef = ref }
            }
            prev = ref
        }
        return store.freeze()
    }
}
