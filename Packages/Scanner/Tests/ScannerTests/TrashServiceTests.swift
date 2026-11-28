import Testing
import Foundation
@testable import Scanner

@Suite("TrashService — batch deletes in order, per-item outcomes")
struct TrashServiceTests {

    @Test("Batch delete preserves input order in the outcomes array")
    func batchOrder() async {
        let backend = MockTrashBackend()
        for path in ["/a", "/b", "/c"] { backend.programmedResponses[url(path)] = .success }
        let outcomes = await TrashService(backend: backend).trash([url("/a"), url("/b"), url("/c")])
        #expect(outcomes.map(\.originalURL) == [url("/a"), url("/b"), url("/c")])
        #expect(outcomes.map(\.isSuccess) == [true, true, true])
    }

    @Test("A failure does not stop the rest of the batch")
    func mixedOutcomes() async {
        let backend = MockTrashBackend()
        backend.programmedResponses[url("/a")] = .success
        backend.programmedResponses[url("/b")] = .failure(reason: .noSuchFile, localizedDescription: "gone")
        backend.programmedResponses[url("/c")] = .success
        let outcomes = await TrashService(backend: backend).trash([url("/a"), url("/b"), url("/c")])
        #expect(outcomes.map(\.isSuccess) == [true, false, true])
    }
}

@Suite("LiveDeleteBackend — permanent delete on a real temp tree")
struct LiveDeleteBackendTests {

    @Test("A nested tree with empty folders, a read-only file and symlinks is gone")
    func deletesNestedTree() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree")
        try write(tree.appendingPathComponent("a/b/c/deep.txt"))
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("empty/inner"), withIntermediateDirectories: true)
        let locked = tree.appendingPathComponent("a/locked.txt")
        try write(locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: locked.path)
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("a/link").path, withDestinationPath: "b")

        let outcome = LiveDeleteBackend().trash(tree)

        #expect(outcome.isSuccess)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
    }

    @Test("A symlink pointing outside the target is removed and its target survives")
    func doesNotFollowSymlinks() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let keep = root.appendingPathComponent("keep/precious.txt")
        try write(keep)
        let tree = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: tree.appendingPathComponent("out"), withDestinationURL: keep.deletingLastPathComponent())

        #expect(LiveDeleteBackend().trash(tree).isSuccess)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        #expect(FileManager.default.fileExists(atPath: keep.path))
    }

    @Test("A folder with more children than one split level deletes fully across workers")
    func parallelSplit() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree")
        for folder in 0..<3 {
            for file in 0..<(LiveDeleteBackend.workers * 8) {
                try write(tree.appendingPathComponent("f\(folder)/x\(file)"))
            }
        }
        #expect(LiveDeleteBackend.workItems(under: tree.path).count == 3 * LiveDeleteBackend.workers * 8)

        #expect(LiveDeleteBackend().trash(tree).isSuccess)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
    }

    @Test("A single file deletes, and a missing path is a noSuchFile failure")
    func fileAndMissing() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("one.txt")
        try write(file)
        #expect(LiveDeleteBackend().trash(file).isSuccess)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        let missing = LiveDeleteBackend().trash(file)
        guard case .failure(let reason, _) = missing.result else { Issue.record("expected failure"); return }
        #expect(reason == .noSuchFile)
    }

    @Test("The guard refuses the disk root, top-level folders, disks, homes and the user's Library")
    func guardRefuses() {
        let home = "/Users/dave"
        for path in ["/", "/Users", "/Applications", "/System/Library/Fonts", "/Volumes/Backup",
                     "/Users/dave", "/Users/other", "/Users/dave/Library",
                     "/System/Volumes/Data", "/System/Volumes/Data/Users/dave", "relative/path"] {
            #expect(LiveDeleteBackend.refusal(forPath: path, home: home) != nil, "\(path) must be refused")
        }
        for path in ["/Users/dave/.cache", "/Users/dave/Library/Caches", "/Volumes/Backup/old",
                     "/System/Volumes/Data/Users/dave/.Trash/.cache", "/private/tmp/x"] {
            #expect(LiveDeleteBackend.refusal(forPath: path, home: home) == nil, "\(path) must be allowed")
        }
    }

    @Test("A home folder outside /Users is refused, along with every folder above it")
    func guardRefusesRelocatedHome() {
        let home = "/Volumes/External/homes/alice"
        for path in [home, "/Volumes/External/homes", home + "/Library"] {
            #expect(LiveDeleteBackend.refusal(forPath: path, home: home) != nil, "\(path) must be refused")
        }
        #expect(LiveDeleteBackend.refusal(forPath: home + "/Downloads", home: home) == nil)
    }

    @Test("A home reached through a symlinked parent folder is still refused and left in place")
    func guardResolvesSymlinkedParent() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("realhomes/alice")
        try write(home.appendingPathComponent("keep.txt"))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("realhomes"))

        let outcome = LiveDeleteBackend(home: home.path).trash(link.appendingPathComponent("alice"))

        guard case .failure(let reason, _) = outcome.result else { Issue.record("expected refusal"); return }
        #expect(reason == .refused)
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("keep.txt").path))
    }

    @Test("trash() returns refused for a guarded path before touching the disk")
    func refusedOutcome() {
        // A home folder that does not exist here, so a broken guard could not delete anything.
        let home = "/Users/no-such-user-\(UUID().uuidString)"
        guard case .failure(let reason, _) = LiveDeleteBackend(home: home).trash(URL(fileURLWithPath: home)).result else {
            Issue.record("expected refusal"); return
        }
        #expect(reason == .refused)
    }
}

// MARK: - Helpers

private func url(_ path: String) -> URL {
    URL(fileURLWithPath: path)
}

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macmanage-delete-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func write(_ file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: file)
}

/// In-memory `TrashBackend` for unit tests: returns the programmed result per URL.
final class MockTrashBackend: TrashBackend, @unchecked Sendable {
    /// The result to return for each URL; anything unlisted fails.
    var programmedResponses: [URL: TrashResult] = [:]

    /// Returns the programmed result for `url`, or a failure when none was set.
    func trash(_ url: URL) -> TrashOutcome {
        TrashOutcome(
            originalURL: url,
            result: programmedResponses[url] ?? .failure(reason: .other, localizedDescription: "no programmed response")
        )
    }
}
