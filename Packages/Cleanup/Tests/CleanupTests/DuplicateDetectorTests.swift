import Testing
import Foundation
@testable import Scanner
@testable import Cleanup

@Suite("DuplicateDetector — layered pipeline + invariants")
struct DuplicateDetectorTests {

    @Test("HashService.fullHash matches shasum -a 256 byte-for-byte on a known fixture")
    func fullHashAgreesWithReference() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmanage-hash-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("a.bin")
        let data = Data((0..<100_000).map { UInt8($0 & 0xff) })
        try data.write(to: file)

        let ours = try HashService.fullHash(of: file)
        let ref = referenceSHA256(of: data)
        #expect(ours == ref, "ours=\(ours.hex) ref=\(ref.hex)")
    }

    @Test("Two identical files form a duplicate set")
    func twoIdenticalFiles() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        let bigData = Data(repeating: 0x42, count: 2_000_000) // 2 MB > minFileSize default
        try bigData.write(to: a)
        try bigData.write(to: b)

        let (snap, refs) = snapshot(filesAt: [a, b], sizes: [2_000_000, 2_000_000])
        let urlMap: [NodeRef: URL] = [refs[0]: a, refs[1]: b]
        let detector = DuplicateDetector()
        let result = await detector.findDuplicates(
            in: snap,
            criteria: DupeCriteria(minFileSize: 1_000_000)
        ) { ref in urlMap[ref] }
        #expect(result.sets.count == 1)
        #expect(result.sets[0].members.count == 2)
        #expect(result.sets[0].reclaimableBytes == 2_000_000)
    }

    @Test("Same size different content does not form a duplicate set")
    func sameSizeDifferentContent() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        try Data(repeating: 0x00, count: 2_000_000).write(to: a)
        try Data(repeating: 0xff, count: 2_000_000).write(to: b)

        let (snap, refs) = snapshot(filesAt: [a, b], sizes: [2_000_000, 2_000_000])
        let urlMap: [NodeRef: URL] = [refs[0]: a, refs[1]: b]
        let detector = DuplicateDetector()
        let result = await detector.findDuplicates(
            in: snap,
            criteria: DupeCriteria(minFileSize: 1_000_000)
        ) { ref in urlMap[ref] }
        #expect(result.sets.isEmpty)
    }

    @Test("Files below minFileSize are skipped")
    func belowMinSizeSkipped() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        let smallData = Data(repeating: 0x55, count: 5_000) // 5 KB < default 1 MB
        try smallData.write(to: a)
        try smallData.write(to: b)

        let (snap, refs) = snapshot(filesAt: [a, b], sizes: [5_000, 5_000])
        let urlMap: [NodeRef: URL] = [refs[0]: a, refs[1]: b]
        let detector = DuplicateDetector()
        let result = await detector.findDuplicates(in: snap) { ref in urlMap[ref] }
        #expect(result.sets.isEmpty, "files under minFileSize must not appear as duplicates")
    }

    @Test("Hardlink secondaries are excluded from duplicate sets")
    func hardlinkSecondariesExcluded() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        let bigData = Data(repeating: 0x42, count: 2_000_000)
        try bigData.write(to: a)
        try bigData.write(to: b)

        // Build a snapshot where b's record carries the isHardlinkSecondary flag.
        let store = TreeStore()
        let rN = store.internName("root")
        let aN = store.internName("a.bin")
        let bN = store.internName("b.bin")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let aRef = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: aN, allocatedSize: 2_000_000, mtime: 0, flags: 0))
        let bRef = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: bN, allocatedSize: 2_000_000, mtime: 0, flags: NodeFlags.isHardlinkSecondary))
        store.mutateRecord(at: root) { $0.firstChildRef = aRef }
        store.mutateRecord(at: aRef) { $0.nextSiblingRef = bRef }
        let snap = store.freeze()
        let urlMap: [NodeRef: URL] = [aRef: a, bRef: b]

        let detector = DuplicateDetector()
        let result = await detector.findDuplicates(
            in: snap,
            criteria: DupeCriteria(minFileSize: 1_000_000)
        ) { ref in urlMap[ref] }
        #expect(result.sets.isEmpty, "hardlink secondary should not bucket with its primary")
    }

    @Test("APFS clone candidates are excluded by default; included when criteria opts in")
    func cloneCandidatesExcluded() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        let bigData = Data(repeating: 0xcc, count: 2_000_000)
        try bigData.write(to: a)
        try bigData.write(to: b)

        // Snapshot with mayBeAPFSClone flag on both.
        let store = TreeStore()
        let rN = store.internName("root")
        let aN = store.internName("a.bin")
        let bN = store.internName("b.bin")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let aRef = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: aN, allocatedSize: 2_000_000, mtime: 0, flags: NodeFlags.mayBeAPFSClone))
        let bRef = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: bN, allocatedSize: 2_000_000, mtime: 0, flags: NodeFlags.mayBeAPFSClone))
        store.mutateRecord(at: root) { $0.firstChildRef = aRef }
        store.mutateRecord(at: aRef) { $0.nextSiblingRef = bRef }
        let snap = store.freeze()
        let urlMap: [NodeRef: URL] = [aRef: a, bRef: b]

        let detector = DuplicateDetector()
        // Default: excluded.
        let excluded = await detector.findDuplicates(in: snap, criteria: DupeCriteria(minFileSize: 1_000_000)) { ref in urlMap[ref] }
        #expect(excluded.sets.isEmpty, "clone candidates must be excluded by default")
        // Opt-in: included.
        let included = await detector.findDuplicates(in: snap, criteria: DupeCriteria(minFileSize: 1_000_000, includeAPFSCloneCandidates: true)) { ref in urlMap[ref] }
        #expect(included.sets.count == 1, "clone candidates should appear when the toggle is on")
    }

    @Test("Vanishing file produces a hash failure but doesn't abort the pipeline")
    func vanishingFile() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.bin")
        let gone = dir.appendingPathComponent("gone.bin")
        try Data(repeating: 0x77, count: 2_000_000).write(to: real)
        // Note: no file at `gone`.
        let (snap, refs) = snapshot(filesAt: [real, gone], sizes: [2_000_000, 2_000_000])
        let urlMap: [NodeRef: URL] = [refs[0]: real, refs[1]: gone]
        let detector = DuplicateDetector()
        let result = await detector.findDuplicates(in: snap, criteria: DupeCriteria(minFileSize: 1_000_000)) { ref in urlMap[ref] }
        #expect(result.sets.isEmpty, "single hashable file can't form a duplicate")
        #expect(result.hashErrors.contains { $0.url == gone })
    }

    @Test("excludePaths skips candidates under an excluded directory")
    func excludePathsHonored() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keepDir = dir.appendingPathComponent("keep")
        let skipDir = dir.appendingPathComponent("skip")
        try FileManager.default.createDirectory(at: keepDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skipDir, withIntermediateDirectories: true)
        let a = keepDir.appendingPathComponent("a.bin")
        let b = skipDir.appendingPathComponent("b.bin")
        let bigData = Data(repeating: 0x42, count: 2_000_000)
        try bigData.write(to: a)
        try bigData.write(to: b)

        let (snap, refs) = snapshot(filesAt: [a, b], sizes: [2_000_000, 2_000_000])
        let urlMap: [NodeRef: URL] = [refs[0]: a, refs[1]: b]
        let detector = DuplicateDetector()

        // Default (no excludePaths) → the two identical files form one set.
        let baseline = await detector.findDuplicates(
            in: snap, criteria: DupeCriteria(minFileSize: 1_000_000)
        ) { ref in urlMap[ref] }
        #expect(baseline.sets.count == 1, "identical files must form a set when nothing is excluded")

        // Excluding `skip/` drops b, leaving a as a singleton → no duplicate set.
        let excluded = await detector.findDuplicates(
            in: snap,
            criteria: DupeCriteria(minFileSize: 1_000_000, excludePaths: [skipDir])
        ) { ref in urlMap[ref] }
        #expect(excluded.sets.isEmpty, "excluded directory's file must not participate")
    }

    @Test("Subtree root limits detection to descendants; nil root scans everything")
    func subtreeRootScopesDetection() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Two identical pairs: one pair lives under sub/, the other at the root level.
        let insideA = dir.appendingPathComponent("in-a.bin")
        let insideB = dir.appendingPathComponent("in-b.bin")
        let outsideA = dir.appendingPathComponent("out-a.bin")
        let outsideB = dir.appendingPathComponent("out-b.bin")
        try Data(repeating: 0x11, count: 2_000_000).write(to: insideA)
        try Data(repeating: 0x11, count: 2_000_000).write(to: insideB)
        try Data(repeating: 0x22, count: 2_000_000).write(to: outsideA)
        try Data(repeating: 0x22, count: 2_000_000).write(to: outsideB)

        // Tree: root ─ sub(dir) ─ {in-a, in-b}; root ─ {out-a, out-b}.
        let store = TreeStore()
        let rootN = store.internName("root")
        let subN = store.internName("sub")
        let iaN = store.internName("in-a.bin")
        let ibN = store.internName("in-b.bin")
        let oaN = store.internName("out-a.bin")
        let obN = store.internName("out-b.bin")
        let root = store.appendRecord(NodeRecord(parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: rootN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let sub = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: subN, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory))
        let ia = store.appendRecord(NodeRecord(parentRef: sub, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: iaN, allocatedSize: 2_000_000, mtime: 0, flags: 0))
        let ib = store.appendRecord(NodeRecord(parentRef: sub, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: ibN, allocatedSize: 2_000_000, mtime: 0, flags: 0))
        let oa = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: oaN, allocatedSize: 2_000_000, mtime: 0, flags: 0))
        let ob = store.appendRecord(NodeRecord(parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid, nameRef: obN, allocatedSize: 2_000_000, mtime: 0, flags: 0))
        store.mutateRecord(at: root) { $0.firstChildRef = sub }
        store.mutateRecord(at: sub) { $0.firstChildRef = ia }
        store.mutateRecord(at: ia) { $0.nextSiblingRef = ib }
        store.mutateRecord(at: sub) { $0.nextSiblingRef = oa }
        store.mutateRecord(at: oa) { $0.nextSiblingRef = ob }
        let snap = store.freeze()
        let urlMap: [NodeRef: URL] = [ia: insideA, ib: insideB, oa: outsideA, ob: outsideB]
        let detector = DuplicateDetector()

        // Scoped to sub/ → only the inside pair is found.
        let scoped = await detector.findDuplicates(
            in: snap, from: sub, criteria: DupeCriteria(minFileSize: 1_000_000)
        ) { ref in urlMap[ref] }
        #expect(scoped.sets.count == 1, "only the pair under sub/ should be detected")
        #expect(Set(scoped.sets.first?.members ?? []) == Set([ia, ib]))

        // Default (nil root) → both pairs found, unchanged behavior.
        let unscoped = await detector.findDuplicates(
            in: snap, criteria: DupeCriteria(minFileSize: 1_000_000)
        ) { ref in urlMap[ref] }
        #expect(unscoped.sets.count == 2, "nil root must scan the entire snapshot")
    }

    @Test("Original member is the one without a Finder copy suffix, regardless of walk order")
    func originalElectedByName() {
        let ref = { (i: Int32) in NodeRef(segmentIndex: 0, recordIndex: i) }
        // Walk order deliberately puts the copy first; the elected original must still be
        // the un-suffixed name.
        let copy = DuplicateSet.MemberInfo(ref: ref(7), name: "movie (1).mp4", mtime: 100)
        let orig = DuplicateSet.MemberInfo(ref: ref(3), name: "movie.mp4", mtime: 200)
        let ordered = DuplicateSet.orderOriginalFirst([copy, orig])
        #expect(ordered.first == ref(3), "un-suffixed name is the original")
        #expect(ordered == [ref(3), ref(7)])
    }

    @Test("Among copies, lower copy number ranks first; then older mtime; then name")
    func originalTiebreakers() {
        let ref = { (i: Int32) in NodeRef(segmentIndex: 0, recordIndex: i) }
        // All suffixed → order by copy index, so (1) precedes (2).
        let two = DuplicateSet.MemberInfo(ref: ref(1), name: "a (2).bin", mtime: 50)
        let one = DuplicateSet.MemberInfo(ref: ref(2), name: "a (1).bin", mtime: 90)
        #expect(DuplicateSet.orderOriginalFirst([two, one]).first == ref(2))

        // No suffix on either → older mtime wins (created first = original).
        let newer = DuplicateSet.MemberInfo(ref: ref(4), name: "b.bin", mtime: 900)
        let older = DuplicateSet.MemberInfo(ref: ref(5), name: "b.bin", mtime: 100)
        #expect(DuplicateSet.orderOriginalFirst([newer, older]).first == ref(5))
    }

    @Test("Detector elects the un-suffixed file as the kept original (members[0])")
    func detectorElectsOriginal() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Create the copy first so naive walk order would list it at index 0.
        let copy = dir.appendingPathComponent("clip (1).bin")
        let orig = dir.appendingPathComponent("clip.bin")
        let data = Data(repeating: 0x42, count: 2_000_000)
        try data.write(to: copy)
        try data.write(to: orig)
        let (snap, refs) = snapshot(filesAt: [copy, orig], sizes: [2_000_000, 2_000_000])
        let urlMap: [NodeRef: URL] = [refs[0]: copy, refs[1]: orig]
        let detector = DuplicateDetector()
        let result = await detector.findDuplicates(
            in: snap, criteria: DupeCriteria(minFileSize: 1_000_000)
        ) { ref in urlMap[ref] }
        #expect(result.sets.count == 1)
        // refs[1] is "clip.bin" (the original); it must be elected to index 0.
        #expect(result.sets.first?.members.first == refs[1])
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmanage-dupe-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Build a snapshot containing one root + N file children. Returns the snapshot
    /// and the leaf NodeRefs in order.
    private func snapshot(filesAt urls: [URL], sizes: [Int64]) -> (TreeSnapshot, [NodeRef]) {
        let store = TreeStore()
        let rootName = store.internName("root")
        let root = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: rootName, allocatedSize: 0, mtime: 0, flags: NodeFlags.isDirectory
        ))
        var refs: [NodeRef] = []
        for (url, size) in zip(urls, sizes) {
            let nameRef = store.internName(url.lastPathComponent)
            let ref = store.appendRecord(NodeRecord(
                parentRef: root, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: nameRef, allocatedSize: size, mtime: 0, flags: 0
            ))
            refs.append(ref)
        }
        if let first = refs.first {
            store.mutateRecord(at: root) { $0.firstChildRef = first }
            for i in 0..<(refs.count - 1) {
                store.mutateRecord(at: refs[i]) { $0.nextSiblingRef = refs[i + 1] }
            }
        }
        return (store.freeze(), refs)
    }

    private func referenceSHA256(of data: Data) -> Data {
        // CryptoKit reference (not HashService) so the test is independent of our streaming code.
        return Data(CryptoKit.SHA256.hash(data: data))
    }
}

import CryptoKit
private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
