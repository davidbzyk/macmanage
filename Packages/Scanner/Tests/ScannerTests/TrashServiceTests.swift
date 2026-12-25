import Testing
import Foundation
import os
@testable import Scanner

@Suite("TrashService — batch deletes in order, streaming progress, per-item outcomes")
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

    @Test("trashStream yields itemFinished, progress updates, and final outcomes in order")
    func streamEvents() async {
        let backend = MockTrashBackend()
        backend.programmedResponses[url("/a")] = .success
        backend.programmedResponses[url("/b")] = .failure(reason: .permissionDenied, localizedDescription: "denied")
        backend.programmedResponses[url("/c")] = .success

        var finishedItems: [(Int, Bool)] = []
        var progressUpdates: [TrashProgressUpdate] = []
        var finalOutcomes: [TrashOutcome] = []

        for await event in TrashService(backend: backend).trashStream([url("/a"), url("/b"), url("/c")]) {
            switch event {
            case .itemFinished(let index, let outcome):
                finishedItems.append((index, outcome.isSuccess))
            case .progress(let update):
                progressUpdates.append(update)
            case .finished(let outcomes):
                finalOutcomes = outcomes
            }
        }

        #expect(finishedItems.map(\.0) == [0, 1, 2])
        #expect(finishedItems.map(\.1) == [true, false, true])
        #expect(progressUpdates.count == 3)
        #expect(progressUpdates.allSatisfy { $0.entriesRemoved == nil })
        #expect(progressUpdates.last?.completedTargets == 3)
        #expect(progressUpdates.last?.totalTargets == 3)
        #expect(finalOutcomes.map(\.originalURL) == [url("/a"), url("/b"), url("/c")])
    }

    @Test("trash(_:) returns full outcomes even if the awaiting task is cancelled mid-delete")
    func trashSurvivesTaskCancellation() async {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let backend = GatedCancelBackend(started: started, release: release)
        let service = TrashService(backend: backend)
        let urls = [url("/a"), url("/b")]

        let task = Task { await service.trash(urls) }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                started.wait()
                cont.resume()
            }
        }
        task.cancel()
        release.signal()

        let outcomes = await task.value
        #expect(outcomes.map(\.originalURL) == urls)
        #expect(outcomes.map(\.isSuccess) == [true, true])
        #expect(!backend.observedCancellation.withLock { $0 })
    }

    @Test("Terminating trashStream signals cooperative cancellation and omits finished")
    func trashStreamCancelsCooperatively() async {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let backend = GatedCancelBackend(started: started, release: release)
        let service = TrashService(backend: backend)
        let urls = [url("/a"), url("/b"), url("/c")]

        var finishedItems: [Int] = []
        var sawFinished = false
        for await event in service.trashStream(urls) {
            switch event {
            case .itemFinished(let index, _):
                finishedItems.append(index)
            case .progress:
                continue
            case .finished:
                sawFinished = true
            }
            if !finishedItems.isEmpty { break }
        }
        // Breaking out of `for await` drops the stream iterator and fires `onTermination` before
        // we release the backend thread to check `isCancelled()`.
        release.signal()
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { backend.finished.wait(); cont.resume() }
        }

        #expect(finishedItems == [0])
        #expect(!sawFinished)
        #expect(backend.observedCancellation.withLock { $0 })
        #expect(backend.processedURLs.withLock { $0 } == [url("/a")])
    }

    @Test("Default TrashBackend.trashBatch omits entry counts and stops on cancellation")
    func defaultBatchFallbackHonorsCancellation() {
        let backend = MockTrashBackend()
        backend.programmedResponses[url("/a")] = .failure(reason: .permissionDenied, localizedDescription: "denied")
        backend.programmedResponses[url("/b")] = .success
        backend.programmedResponses[url("/c")] = .success

        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let updates = OSAllocatedUnfairLock(initialState: [TrashProgressUpdate]())
        let outcomes = backend.trashBatch(
            [url("/a"), url("/b"), url("/c")],
            isCancelled: { cancelled.withLock { $0 } },
            onProgress: { update in updates.withLock { $0.append(update) } },
            onItemFinished: { index, _ in
                if index == 0 { cancelled.withLock { $0 = true } }
            }
        )

        let recorded = updates.withLock { $0 }
        #expect(outcomes.count == 1)
        #expect(!outcomes[0].isSuccess)
        #expect(recorded.count == 1)
        #expect(recorded[0].entriesRemoved == nil)
        #expect(recorded[0].completedTargets == 1)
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

    @Test("Skewed deep tree deletes fully across workers and streams exact monotonic entry counts")
    func skewedTreeAndProgressCounts() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("project")
        // 40 top-level files + 1 deep nested subtree (the exact shape that stalled static pre-splitting).
        for i in 0..<40 {
            try write(tree.appendingPathComponent("top_\(i).txt"))
        }
        let subDirs = 10
        let filesPerSub = 25
        for d in 0..<subDirs {
            for f in 0..<filesPerSub {
                try write(tree.appendingPathComponent("node_modules/pkg_\(d)/lib/file_\(f).js"))
            }
        }
        // Expected entries:
        // project(1) + 40 top files + node_modules(1) + 10 pkg dirs + 10 lib dirs + 250 js files = 312
        let expectedEntries = 1 + 40 + 1 + subDirs * 2 + subDirs * filesPerSub

        let updates = OSAllocatedUnfairLock(initialState: [TrashProgressUpdate]())
        let backend = LiveDeleteBackend(progressIntervalMillis: 0)
        let outcomes = backend.trashBatch(
            [tree],
            onProgress: { update in updates.withLock { $0.append(update) } },
            onItemFinished: { _, _ in }
        )

        #expect(outcomes.count == 1 && outcomes[0].isSuccess)
        #expect(!FileManager.default.fileExists(atPath: tree.path))

        let recorded = updates.withLock { $0 }
        #expect(!recorded.isEmpty)
        for pair in zip(recorded, recorded.dropFirst()) {
            let prev = try #require(pair.0.entriesRemoved)
            let next = try #require(pair.1.entriesRemoved)
            #expect(prev <= next)
        }
        #expect(recorded.last?.entriesRemoved == expectedEntries)
        #expect(recorded.last?.completedTargets == 1)
        #expect(recorded.last?.totalTargets == 1)
    }

    @Test("Giant flat directory exceeding chunk threshold deletes cleanly in parallel")
    func giantFlatDirectoryChunking() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let flat = root.appendingPathComponent("flat")
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        let fileCount = LiveDeleteBackend.flatDirChunkThreshold + 250
        for i in 0..<fileCount {
            let fd = open(flat.appendingPathComponent("f_\(i).dat").path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
            #expect(fd >= 0)
            if fd >= 0 { close(fd) }
        }

        let lastUpdate = OSAllocatedUnfairLock(initialState: TrashProgressUpdate?.none)
        let outcomes = LiveDeleteBackend(workerCount: 4, progressIntervalMillis: 0).trashBatch(
            [flat],
            onProgress: { update in lastUpdate.withLock { $0 = update } },
            onItemFinished: { _, _ in }
        )

        #expect(outcomes.count == 1 && outcomes[0].isSuccess)
        #expect(!FileManager.default.fileExists(atPath: flat.path))
        // fileCount files + 1 directory itself.
        #expect(lastUpdate.withLock { $0?.entriesRemoved } == fileCount + 1)
    }

    @Test("Deeply nested path exceeding PATH_MAX deletes cleanly via openat fallback")
    func longPathDeletion() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("deep")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        // Build nested directories past macOS PATH_MAX (1024 bytes) using openat + mkdirat.
        let segment = String(repeating: "a", count: 80)
        var fd = open(target.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        #expect(fd >= 0)
        for _ in 0..<16 { // 16 * 81 = 1296 bytes > PATH_MAX
            #expect(mkdirat(fd, segment, 0o755) == 0)
            let next = openat(fd, segment, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            close(fd)
            #expect(next >= 0)
            fd = next
        }
        let leaf = openat(fd, "leaf.txt", O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        #expect(leaf >= 0)
        if leaf >= 0 { close(leaf) }
        close(fd)

        let outcome = LiveDeleteBackend().trash(target)
        #expect(outcome.isSuccess)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test("Parallel batch preserves input order across folders, files, missing paths and refusals")
    func parallelMixedBatch() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let folder1 = root.appendingPathComponent("folder1")
        try write(folder1.appendingPathComponent("sub/a.txt"))
        let file1 = root.appendingPathComponent("file1.txt")
        try write(file1)
        let missing = root.appendingPathComponent("missing.txt")
        let home = "/Users/no-such-user-\(UUID().uuidString)"
        let refused = URL(fileURLWithPath: home)
        let folder2 = root.appendingPathComponent("folder2")
        try write(folder2.appendingPathComponent("b.txt"))

        let inputs = [folder1, file1, missing, refused, folder2]
        let finishedIndices = OSAllocatedUnfairLock(initialState: Set<Int>())
        let outcomes = LiveDeleteBackend(home: home).trashBatch(
            inputs,
            onProgress: { _ in },
            onItemFinished: { index, _ in finishedIndices.withLock { _ = $0.insert(index) } }
        )

        #expect(outcomes.map(\.originalURL) == inputs)
        #expect(outcomes[0].isSuccess)
        #expect(outcomes[1].isSuccess)
        if case .failure(let r2, _) = outcomes[2].result { #expect(r2 == .noSuchFile) } else { Issue.record("expected noSuchFile") }
        if case .failure(let r3, _) = outcomes[3].result { #expect(r3 == .refused) } else { Issue.record("expected refused") }
        #expect(outcomes[4].isSuccess)
        #expect(finishedIndices.withLock { $0 } == Set(0..<inputs.count))
        #expect(!FileManager.default.fileExists(atPath: folder1.path))
        #expect(!FileManager.default.fileExists(atPath: file1.path))
        #expect(!FileManager.default.fileExists(atPath: folder2.path))
    }

    @Test("Read-only directory containing a file fails with permissionDenied")
    func readOnlyDirectoryFailsWithPermissionDenied() throws {
        let root = try makeTempDir()
        let roDir = root.appendingPathComponent("readonly")
        defer {
            _ = chmod(roDir.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        try write(roDir.appendingPathComponent("inside.txt"))
        #expect(chmod(roDir.path, 0o555) == 0)

        let outcome = LiveDeleteBackend().trash(roDir)
        guard case .failure(let reason, _) = outcome.result else {
            Issue.record("expected permissionDenied failure")
            return
        }
        #expect(reason == .permissionDenied)
        #expect(FileManager.default.fileExists(atPath: roDir.path))
    }

    @Test("Empty batch returns empty outcomes")
    func emptyBatch() {
        let outcomes = LiveDeleteBackend().trashBatch([], onProgress: { _ in }, onItemFinished: { _, _ in })
        #expect(outcomes.isEmpty)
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

    @Test("A symlink pointing to a guarded home is unlinked itself while home stays untouched")
    func symlinkLeafToProtectedHomeDoesNotFollowTarget() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("realhomes/alice")
        let keep = home.appendingPathComponent("keep.txt")
        try write(keep)
        let link = root.appendingPathComponent("link-to-home")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)

        let outcome = LiveDeleteBackend(home: home.path).trash(link)

        #expect(outcome.isSuccess)
        #expect(!FileManager.default.fileExists(atPath: link.path))
        #expect(FileManager.default.fileExists(atPath: keep.path))
    }

    @Test("isMountPoint detects cross-device mounts and root-like self-mounts")
    func isMountPointDetection() {
        #expect(LiveDeleteBackend.isMountPoint(targetDev: 2, targetIno: 100, parentDev: 1, parentIno: 50))
        #expect(LiveDeleteBackend.isMountPoint(targetDev: 1, targetIno: 2, parentDev: 1, parentIno: 2))
        #expect(!LiveDeleteBackend.isMountPoint(targetDev: 1, targetIno: 100, parentDev: 1, parentIno: 50))
    }

    @Test("LiveDeleteBackend honors cooperative cancellation without leaking descriptors")
    func liveDeleteCooperativeCancellation() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        var targets: [URL] = []
        for d in 0..<12 {
            let dir = root.appendingPathComponent("dir_\(d)")
            for f in 0..<25 {
                try write(dir.appendingPathComponent("sub/file_\(f).txt"))
            }
            targets.append(dir)
        }

        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let outcomes = LiveDeleteBackend(workerCount: 4, progressIntervalMillis: 0).trashBatch(
            targets,
            isCancelled: { cancelled.withLock { $0 } },
            onProgress: { _ in cancelled.withLock { $0 = true } },
            onItemFinished: { _, _ in cancelled.withLock { $0 = true } }
        )

        #expect(outcomes.count == targets.count)
        #expect(cancelled.withLock { $0 })
        // Subsequent deletes still work cleanly (no wedged locks or exhausted FDs).
        let followUp = root.appendingPathComponent("followup.txt")
        try write(followUp)
        #expect(LiveDeleteBackend().trash(followUp).isSuccess)
    }

    @Test("Bounded multi-pass readdir deletes giant flat directories completely across passes")
    func boundedMultiPassFlatDirectory() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let flat = root.appendingPathComponent("flat")
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        let fileCount = 1_200
        for i in 0..<fileCount {
            let fd = open(flat.appendingPathComponent("f_\(i).dat").path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
            #expect(fd >= 0)
            if fd >= 0 { close(fd) }
        }

        // Force both chunked parallel passes (maxFilesPerPass > flatDirChunkThreshold) and
        // inline multi-pass (workerCount: 1, maxFilesPerPass: 300).
        let lastUpdate = OSAllocatedUnfairLock(initialState: TrashProgressUpdate?.none)
        let backend = LiveDeleteBackend(
            workerCount: 4,
            progressIntervalMillis: 0,
            maxFilesPerPass: 600,
            maxDirsPerPass: 64
        )
        let outcomes = backend.trashBatch(
            [flat],
            onProgress: { update in lastUpdate.withLock { $0 = update } },
            onItemFinished: { _, _ in }
        )

        #expect(outcomes.count == 1 && outcomes[0].isSuccess)
        #expect(!FileManager.default.fileExists(atPath: flat.path))
        #expect(lastUpdate.withLock { $0?.entriesRemoved } == fileCount + 1)
    }

    @Test("Bounded multi-pass readdir deletes directories exceeding maxDirsPerPass completely")
    func boundedMultiPassSubdirectories() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("manydirs")
        let dirCount = 80
        let filesPerDir = 2
        for d in 0..<dirCount {
            for f in 0..<filesPerDir {
                try write(tree.appendingPathComponent("d_\(d)/f_\(f).txt"))
            }
        }

        let lastUpdate = OSAllocatedUnfairLock(initialState: TrashProgressUpdate?.none)
        let backend = LiveDeleteBackend(
            workerCount: 4,
            progressIntervalMillis: 0,
            maxFilesPerPass: 64,
            maxDirsPerPass: 20
        )
        let outcomes = backend.trashBatch(
            [tree],
            onProgress: { update in lastUpdate.withLock { $0 = update } },
            onItemFinished: { _, _ in }
        )

        #expect(outcomes.count == 1 && outcomes[0].isSuccess)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        #expect(lastUpdate.withLock { $0?.entriesRemoved } == 1 + dirCount + dirCount * filesPerDir)
    }

    @Test("Bounded multi-pass readdir stops cleanly on undeletable read-only directory")
    func boundedMultiPassReadOnlyDoesNotLoop() throws {
        let root = try makeTempDir()
        let roDir = root.appendingPathComponent("readonly_many")
        defer {
            _ = chmod(roDir.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        for i in 0..<30 {
            try write(roDir.appendingPathComponent("f_\(i).txt"))
        }
        #expect(chmod(roDir.path, 0o555) == 0)

        let backend = LiveDeleteBackend(
            workerCount: 2,
            progressIntervalMillis: 0,
            maxFilesPerPass: 10,
            maxDirsPerPass: 10
        )
        let outcome = backend.trash(roDir)
        guard case .failure(let reason, _) = outcome.result else {
            Issue.record("expected permissionDenied failure")
            return
        }
        #expect(reason == .permissionDenied)
        #expect(FileManager.default.fileExists(atPath: roDir.path))
    }

    @Test("Renaming an open target directory mid-delete aborts further unlinks and fails cleanly")
    func renameTargetMidDeleteAborts() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target")
        let moved = root.appendingPathComponent("moved_away")
        for d in 0..<20 {
            for f in 0..<20 {
                try write(target.appendingPathComponent("sub_\(d)/file_\(f).txt"))
            }
        }

        let didMove = OSAllocatedUnfairLock(initialState: false)
        let outcomes = LiveDeleteBackend(workerCount: 1, progressIntervalMillis: 0).trashBatch(
            [target],
            onProgress: { _ in
                let shouldMove = didMove.withLock { movedAlready -> Bool in
                    if movedAlready { return false }
                    movedAlready = true
                    return true
                }
                if shouldMove {
                    _ = rename(target.path, moved.path)
                }
            },
            onItemFinished: { _, _ in }
        )

        #expect(didMove.withLock { $0 })
        #expect(outcomes.count == 1)
        guard case .failure(let reason, _) = outcomes[0].result else {
            Issue.record("expected failure after target was renamed mid-delete")
            return
        }
        #expect(reason == .permissionDenied)
        #expect(FileManager.default.fileExists(atPath: moved.path))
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

/// Backend that finishes item 0, signals `started`, waits on `release`, and checks `isCancelled`.
private final class GatedCancelBackend: TrashBackend, @unchecked Sendable {
    let started: DispatchSemaphore
    let release: DispatchSemaphore
    let finished = DispatchSemaphore(value: 0)
    let observedCancellation = OSAllocatedUnfairLock(initialState: false)
    let processedURLs = OSAllocatedUnfairLock(initialState: [URL]())

    init(started: DispatchSemaphore, release: DispatchSemaphore) {
        self.started = started
        self.release = release
    }

    func trash(_ url: URL) -> TrashOutcome {
        TrashOutcome(originalURL: url, result: .success)
    }

    func trashBatch(
        _ urls: [URL],
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        defer { finished.signal() }
        var outcomes: [TrashOutcome] = []
        for (index, url) in urls.enumerated() {
            if isCancelled() {
                observedCancellation.withLock { $0 = true }
                break
            }
            let outcome = TrashOutcome(originalURL: url, result: .success)
            outcomes.append(outcome)
            processedURLs.withLock { $0.append(url) }
            onItemFinished(index, outcome)
            onProgress(TrashProgressUpdate(
                entriesRemoved: index + 1,
                completedTargets: index + 1,
                totalTargets: urls.count,
                currentPath: url.path
            ))
            if index == 0 {
                started.signal()
                release.wait()
            }
        }
        return outcomes
    }
}
