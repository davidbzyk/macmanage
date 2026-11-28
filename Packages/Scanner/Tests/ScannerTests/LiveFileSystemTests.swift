import Testing
import Foundation
import Darwin
@testable import Scanner

/// Runs the real `getattrlistbulk` lister against files made in a temp folder, and checks
/// every value it decodes against `lstat`.
@Suite("LiveFileSystem — bulk listing on a real disk")
struct LiveFileSystemTests {

    /// A temp folder with a 2 MB file hardlinked into sub/, a 100-byte file and a symlink to it,
    /// a 1.2 MB file inside Tool.app, and sub/inner.bin at 1.5 MB.
    private func makeTree() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmanage-live-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Tool.app/Contents"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2_000_000).write(to: root.appendingPathComponent("big.bin"))
        try Data(repeating: 2, count: 100).write(to: root.appendingPathComponent("small.txt"))
        try Data(repeating: 3, count: 1_200_000).write(to: root.appendingPathComponent("Tool.app/Contents/tool"))
        try Data(repeating: 4, count: 1_500_000).write(to: root.appendingPathComponent("sub/inner.bin"))
        try fm.linkItem(at: root.appendingPathComponent("big.bin"), to: root.appendingPathComponent("sub/big-link.bin"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("alias").path, withDestinationPath: "small.txt")
        return root
    }

    private func lstatInfo(_ path: String) -> stat {
        var st = stat()
        lstat(path, &st)
        return st
    }

    @Test("Each entry's kind, size, link count and IDs match lstat")
    func listingMatchesLstat() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }

        let entries = try LiveFileSystem().makeLister().list(root.path)
        #expect(Set(entries.map(\.name)) == ["big.bin", "small.txt", "alias", "Tool.app", "sub"])

        for entry in entries {
            let st = lstatInfo(root.appendingPathComponent(entry.name).path)
            #expect(entry.fileID == st.st_ino, "\(entry.name) file ID")
            #expect(entry.deviceID == st.st_dev, "\(entry.name) device")
            #expect(entry.modificationTime == Int32(clamping: st.st_mtimespec.tv_sec), "\(entry.name) mtime")
            #expect(!entry.isMountPoint)
            switch entry.name {
            case "Tool.app", "sub":
                #expect(entry.kind == .directory)
            case "alias":
                #expect(entry.kind == .symlink)
            default:
                #expect(entry.kind == .file)
                #expect(entry.allocatedSize == Int64(st.st_blocks) * 512, "\(entry.name) allocated size")
                #expect(entry.linkCount == UInt32(st.st_nlink), "\(entry.name) link count")
            }
        }
        #expect(entries.first { $0.name == "big.bin" }?.linkCount == 2)
    }

    @Test("A folder that doesn't exist throws ENOENT")
    func missingFolderThrows() {
        #expect(throws: POSIXError(.ENOENT)) {
            try LiveFileSystem().makeLister().list("/nonexistent-\(UUID().uuidString)")
        }
    }

    @Test("A full scan counts the hardlink once, sizes the app, and folds the small file")
    func scanRealTree() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        func alloc(_ relative: String) -> Int64 {
            Int64(lstatInfo(root.appendingPathComponent(relative).path).st_blocks) * 512
        }

        let engine = ScanEngine(fileSystem: LiveFileSystem(), volumeLayout: .none)
        var final: TreeSnapshot?
        for try await event in engine.scan(root: root) {
            if case .finished(let snap) = event { final = snap }
        }
        let snap = try #require(final)

        let expected = alloc("big.bin") + alloc("small.txt") + alloc("alias")
            + alloc("Tool.app/Contents/tool") + alloc("sub/inner.bin")
        #expect(snap.record(at: snap.rootRef).allocatedSize == expected)

        let app = snap.record(at: try #require(snap.node(at: "Tool.app")))
        #expect(NodeFlags.has(NodeFlags.isPackage, in: app.flags))
        #expect(app.allocatedSize == alloc("Tool.app/Contents/tool"))

        let links = [snap.node(at: "big.bin"), snap.node(at: "sub/big-link.bin")].compactMap { $0 }
        #expect(links.count == 2)
        #expect(links.filter { NodeFlags.has(NodeFlags.isHardlinkSecondary, in: snap.record(at: $0).flags) }.count == 1)

        #expect(snap.node(at: "small.txt") == nil, "small files fold into the folder's aggregate")
    }

    /// A failed entry packed the way getattrlistbulk(2) documents it: returned set, then the
    /// error, then the name reference, with no type or size.
    @Test("A failed entry decodes with its error and name, and no type")
    func parsesEntryError() {
        var bytes: [UInt8] = []
        func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        let name = Array("locked".utf8) + [0]
        put(44)                                                 // entry length
        // returned common attrs
        put(0x8000_0000 | UInt32(ATTR_CMN_ERROR) | UInt32(ATTR_CMN_NAME))
        put(0); put(0); put(0); put(0)                          // volume, dir, file, fork
        put(UInt32(EACCES))                                     // ATTR_CMN_ERROR
        put(8); put(UInt32(name.count))                         // name ref: offset from itself, length
        bytes += name + [0]                                     // name, padded to 44

        let entry = bytes.withUnsafeBytes { BulkLister.parse($0.baseAddress!) }
        #expect(entry.readError == EACCES)
        #expect(entry.name == "locked")
        #expect(entry.kind == .other)
    }
}
