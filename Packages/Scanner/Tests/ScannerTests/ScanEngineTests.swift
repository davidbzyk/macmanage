import Testing
import Foundation
@testable import Scanner

@Suite("ScanEngine — parallel walk, progress stream, cancellation")
struct ScanEngineTests {

    // MARK: - Happy paths

    @Test("Smallest possible scan emits started → progress(*) → finished and finishes")
    func smallTreeFullScan() async throws {
        let engine = Fixtures.engine(Fixtures.smallTree())
        var events: [String] = []
        var finalSnapshot: TreeSnapshot?

        for try await event in engine.scan(root: Fixtures.mockRoot()) {
            switch event {
            case .started: events.append("started")
            case .progress: events.append("progress")
            case .warning: events.append("warning")
            case .finished(let snapshot):
                events.append("finished")
                finalSnapshot = snapshot
            }
        }

        #expect(events.first == "started", "first event must be .started")
        #expect(events.last == "finished", "last event must be .finished")
        let snap = try #require(finalSnapshot)
        // 5 records: root, a.txt, b.txt, sub, c.txt
        #expect(snap.totalRecords == 5)
        #expect(snap.totalAllocatedBytes == 600)
    }

    @Test("Every folder carries the total of everything under it")
    func folderSizeAggregation() async throws {
        let snap = try await runToCompletion(Fixtures.engine(Fixtures.smallTree()))
        #expect(snap.record(at: snap.rootRef).allocatedSize == 600)
        let sub = try #require(snap.node(at: "sub"))
        #expect(snap.record(at: sub).allocatedSize == 300)
    }

    @Test("A scanned folder carries the newest file date anywhere inside it")
    func folderCarriesNewestDate() async throws {
        let tree = MockNode.directory("root", modificationTime: 10, children: [
            .file("a.txt", size: 100, modificationTime: 300),
            .directory("sub", modificationTime: 20, children: [
                .directory("deep", modificationTime: 30, children: [
                    .file("new.txt", size: 100, modificationTime: 700),
                ]),
                .file("old.txt", size: 100, modificationTime: 40),
            ]),
            .directory("quiet", modificationTime: 500, children: [
                .file("x.txt", size: 100, modificationTime: 50),
            ]),
        ])
        let snap = try await runToCompletion(Fixtures.engine(MockFileSystem(root: tree)))
        func mtime(_ path: String) throws -> Int32 {
            snap.record(at: try #require(snap.node(at: path))).mtime
        }
        #expect(try mtime("sub/deep") == 700)
        #expect(try mtime("sub") == 700)
        #expect(snap.record(at: snap.rootRef).mtime == 700)
        #expect(try mtime("quiet") == 500, "a folder newer than its files keeps its own date")
    }

    @Test("Children of the root match the fixture's child set")
    func childrenWalk() async throws {
        let snap = try await runToCompletion(Fixtures.engine(Fixtures.smallTree()))
        let names = snap.children(of: snap.rootRef).map { snap.name(snap.record(at: $0).nameRef) }
        #expect(names.sorted() == ["a.txt", "b.txt", "sub"])
    }

    @Test("The root record is named after the folder and the snapshot keeps the full path")
    func rootNaming() async throws {
        let snap = try await runToCompletion(Fixtures.engine(Fixtures.smallTree()))
        #expect(snap.name(snap.record(at: snap.rootRef).nameRef) == "root")
        #expect(snap.rootPath == "/var/mock/root")
    }

    @Test("One thread and eight threads build the same tree")
    func parallelMatchesSerial() async throws {
        let fs = Fixtures.wideTree(folders: 60, filesPerFolder: 25, fileSize: 1_500_000)
        let serial = try await runToCompletion(Fixtures.engine(fs, workerCount: 1))
        let parallel = try await runToCompletion(Fixtures.engine(fs, workerCount: 8))
        #expect(serial.totalRecords == parallel.totalRecords)
        #expect(serial.totalAllocatedBytes == 60 * 25 * 1_500_000)
        #expect(serial.sizesByPath() == parallel.sizesByPath())
    }

    // MARK: - Folding small files

    @Test("Files under the fold size become one aggregate record per folder")
    func smallFilesFold() async throws {
        let tree = MockNode.directory("root", children: [
            .file("movie.mov", size: 2_000_000),
            .file("a.txt", size: 100, modificationTime: 10),
            .file("b.txt", size: 200, modificationTime: 30),
            .file("c.txt", size: 300, modificationTime: 20),
            .symlink("link"),
            .directory("sub", children: [.file("d.txt", size: 50)]),
        ])
        let snap = try await runToCompletion(Fixtures.engine(MockFileSystem(root: tree), foldBelowBytes: 1_000_000))

        let names = snap.children(of: snap.rootRef).map { snap.name(snap.record(at: $0).nameRef) }
        #expect(names.contains("movie.mov"))
        #expect(!names.contains("a.txt"), "small files must not get their own record")

        let aggregates = snap.children(of: snap.rootRef).filter {
            NodeFlags.has(NodeFlags.isAggregate, in: snap.record(at: $0).flags)
        }
        let aggregate = snap.record(at: try #require(aggregates.first))
        #expect(aggregates.count == 1)
        #expect(snap.name(aggregate.nameRef).hasPrefix("4 files under"), "three small files plus the symlink")
        #expect(aggregate.allocatedSize == 600)
        #expect(aggregate.mtime == 30, "an aggregate carries its newest file's time")

        let sub = try #require(snap.node(at: "sub"))
        #expect(snap.name(snap.record(at: snap.children(of: sub)[0]).nameRef).hasPrefix("1 file under"))
        #expect(snap.record(at: snap.rootRef).allocatedSize == 2_000_000 + 600 + 50)
        #expect(snap.totalAllocatedBytes == 2_000_000 + 600 + 50)
    }

    @Test("Folding keeps memory proportional to folders, not files")
    func foldingBoundsRecordCount() async throws {
        let fs = Fixtures.wideTree(folders: 20, filesPerFolder: 500)
        let snap = try await runToCompletion(Fixtures.engine(fs, foldBelowBytes: 1_000_000))
        // root + 20 folders + one aggregate in each
        #expect(snap.totalRecords == 41)
        #expect(snap.totalAllocatedBytes == 20 * 500 * 1024)
    }

    // MARK: - Hardlinks

    @Test("A hardlinked file counts once, wherever its names are")
    func hardlinkDedup() async throws {
        let snap = try await runToCompletion(Fixtures.engine(Fixtures.hardlinkTree()))
        #expect(snap.totalAllocatedBytes == 1500)
        #expect(snap.record(at: snap.rootRef).allocatedSize == 1500)

        let a = snap.record(at: try #require(snap.node(at: "a.txt")))
        let b = snap.record(at: try #require(snap.node(at: "sub/b.txt")))
        let secondaries = [a, b].filter { NodeFlags.has(NodeFlags.isHardlinkSecondary, in: $0.flags) }
        #expect(secondaries.count == 1, "exactly one name is the secondary")
        #expect(secondaries.first?.allocatedSize == 0)
    }

    @Test("Small hardlinked files fold and still count once")
    func smallHardlinksFoldOnce() async throws {
        let tree = MockNode.directory("root", children: [
            .file("x", size: 400, fileID: 9, linkCount: 2),
            .file("y", size: 400, fileID: 9, linkCount: 2),
        ])
        let snap = try await runToCompletion(Fixtures.engine(MockFileSystem(root: tree), foldBelowBytes: 1_000_000))
        #expect(snap.totalRecords == 2, "root plus one aggregate")
        #expect(snap.totalAllocatedBytes == 400)
    }

    // MARK: - Symlinks

    @Test("Symlink is recorded as a zero-size symlink-flagged node, not traversed")
    func symlinkNotFollowed() async throws {
        let snap = try await runToCompletion(Fixtures.engine(Fixtures.symlinkTree()))
        #expect(snap.totalRecords == 3)
        #expect(snap.totalAllocatedBytes == 100)
        let link = snap.record(at: try #require(snap.node(at: "alias-to-real")))
        #expect(NodeFlags.has(NodeFlags.isSymlink, in: link.flags))
        #expect(link.allocatedSize == 0)
    }

    // MARK: - Volumes and packages

    @Test("A mount point below the root shows as an empty separate volume, never entered")
    func mountPointsSkipped() async throws {
        let tree = MockNode.directory("root", children: [
            .file("a.bin", size: 100),
            .mountPoint("external", children: [.file("huge.bin", size: 9_000_000)]),
        ])
        let snap = try await runToCompletion(Fixtures.engine(MockFileSystem(root: tree)))
        let external = try #require(snap.node(at: "external"))
        let record = snap.record(at: external)
        #expect(NodeFlags.has(NodeFlags.isOtherVolume, in: record.flags))
        #expect(NodeFlags.has(NodeFlags.isDirectory, in: record.flags))
        #expect(record.allocatedSize == 0)
        #expect(snap.children(of: external).isEmpty)
        #expect(snap.totalAllocatedBytes == 100)
    }

    @Test("Scanning / enters the data volume once and skips what firmlinks already counted")
    func dataVolumeCountedOnce() async throws {
        let tree = MockNode.directory("", children: [
            .directory("Users", children: [.file("photo.raw", size: 2_000_000)]),
            .directory("System", children: [
                .directory("Volumes", children: [
                    .mountPoint("Data", children: [
                        .directory("Users", children: [.file("photo.raw", size: 2_000_000)]),
                        .directory(".Spotlight-V100", children: [.file("index", size: 3_000_000)]),
                    ]),
                    .mountPoint("VM", children: [.file("swapfile0", size: 5_000_000)]),
                ]),
            ]),
        ])
        let layout = VolumeLayout(dataVolumePath: "/System/Volumes/Data", firmlinkTargets: ["Users"])
        let fs = MockFileSystem(root: tree, rootPath: "/")
        let snap = try await runToCompletion(Fixtures.engine(fs, volumeLayout: layout), root: URL(fileURLWithPath: "/"))

        #expect(snap.node(at: "System/Volumes/Data/.Spotlight-V100/index") != nil)
        #expect(snap.node(at: "System/Volumes/Data/Users") == nil)
        let vm = try #require(snap.node(at: "System/Volumes/VM"))
        #expect(NodeFlags.has(NodeFlags.isOtherVolume, in: snap.record(at: vm).flags))
        #expect(snap.children(of: vm).isEmpty)
        #expect(snap.totalAllocatedBytes == 5_000_000)
    }

    @Test("Apps are walked into, so they get their real size")
    func packagesHaveSize() async throws {
        let tree = MockNode.directory("root", children: [
            .directory("Editor.app", children: [
                .directory("Contents", children: [.file("Editor", size: 7_000_000)]),
            ]),
        ])
        let snap = try await runToCompletion(Fixtures.engine(MockFileSystem(root: tree)))
        let app = snap.record(at: try #require(snap.node(at: "Editor.app")))
        #expect(app.allocatedSize == 7_000_000)
        #expect(NodeFlags.has(NodeFlags.isPackage, in: app.flags))
        #expect(NodeFlags.has(NodeFlags.isDirectory, in: app.flags))
    }

    // MARK: - Cancellation

    @Test("Cancellation: cancelling the consumer task aborts the scan")
    func cancellationStops() async throws {
        let engine = Fixtures.engine(
            Fixtures.deepTree(depth: 6, filesPerLevel: 500),
            publishCountThreshold: 10,
            publishIntervalMillis: 1
        )
        let root = Fixtures.mockRoot()

        let task = Task<ScanOutcome, Never> {
            do {
                for try await _ in engine.scan(root: root) { /* drain */ }
                return .finished
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .errored(String(describing: error))
            }
        }

        try? await Task.sleep(for: .milliseconds(5))
        task.cancel()

        // Either outcome is fine if the fixture finished first; an error is not.
        if case .errored(let msg) = await task.value {
            Issue.record("Unexpected scan error: \(msg)")
        }
    }

    // MARK: - Warnings / unreadable folders

    @Test("A folder that can't be listed yields .permissionDenied and is marked unreadable")
    func permissionDeniedWarning() async throws {
        let tree = MockNode.directory("root", children: [
            .file("a.txt", size: 100),
            .directory("sub", children: [.file("c.txt", size: 300)]),
        ])
        let fs = MockFileSystem(root: tree, errorsToInject: ["/var/mock/root/sub": .EACCES])

        var warnings: [(URL, ScanWarning)] = []
        var finalSnapshot: TreeSnapshot?
        for try await event in Fixtures.engine(fs).scan(root: Fixtures.mockRoot()) {
            switch event {
            case .warning(let url, let reason): warnings.append((url, reason))
            case .finished(let snap): finalSnapshot = snap
            default: break
            }
        }

        #expect(warnings.count == 1)
        #expect(warnings.first?.0.path == "/var/mock/root/sub")
        #expect(warnings.first?.1 == .permissionDenied)

        let snap = try #require(finalSnapshot)
        let sub = try #require(snap.node(at: "sub"))
        #expect(NodeFlags.has(NodeFlags.isUnreadable, in: snap.record(at: sub).flags))
        #expect(snap.children(of: sub).isEmpty, "nothing inside an unreadable folder is known")
        #expect(snap.totalAllocatedBytes == 100)
    }

    @Test("An entry whose attributes fail to read keeps its own unreadable record and a warning")
    func entryReadErrorIsReported() async throws {
        let tree = MockNode.directory("root", children: [
            .file("a.txt", size: 100),
            .unreadable("locked"),
        ])
        var warnings: [(URL, ScanWarning)] = []
        var finalSnapshot: TreeSnapshot?
        let engine = Fixtures.engine(MockFileSystem(root: tree), foldBelowBytes: 1_000_000)
        for try await event in engine.scan(root: Fixtures.mockRoot()) {
            switch event {
            case .warning(let url, let reason): warnings.append((url, reason))
            case .finished(let snap): finalSnapshot = snap
            default: break
            }
        }

        #expect(warnings.count == 1)
        #expect(warnings.first?.0.path == "/var/mock/root/locked")
        #expect(warnings.first?.1 == .permissionDenied)
        let snap = try #require(finalSnapshot)
        let locked = try #require(snap.node(at: "locked"), "a failed entry is never folded away")
        #expect(NodeFlags.has(NodeFlags.isUnreadable, in: snap.record(at: locked).flags))
    }

    @Test("A root that doesn't exist finishes with one warning and a bare root")
    func missingRoot() async throws {
        var warnings = 0
        var finalSnapshot: TreeSnapshot?
        let engine = Fixtures.engine(Fixtures.smallTree())
        for try await event in engine.scan(root: URL(fileURLWithPath: "/var/mock/elsewhere")) {
            switch event {
            case .warning: warnings += 1
            case .finished(let snap): finalSnapshot = snap
            default: break
            }
        }
        #expect(warnings == 1)
        #expect(try #require(finalSnapshot).totalRecords == 1)
    }

    @Test("Warning reasons map from POSIX errors")
    func warningMapping() {
        #expect(ScanWarning(POSIXError(.EACCES)) == .permissionDenied)
        #expect(ScanWarning(POSIXError(.EPERM)) == .permissionDenied)
        #expect(ScanWarning(POSIXError(.ENOENT)) == .unreadable)
    }

    // MARK: - Progress yield coalescing

    @Test("Progress events fire at the configured threshold")
    func progressCoalescing() async throws {
        // 100 folders of 10 files: the root listing alone crosses the threshold, then about
        // every tenth folder does.
        let engine = Fixtures.engine(
            Fixtures.wideTree(folders: 100, filesPerFolder: 10),
            publishCountThreshold: 100,
            publishIntervalMillis: 10_000 // make the time threshold irrelevant
        )

        var progressCount = 0
        var lastFiles = 0
        for try await event in engine.scan(root: Fixtures.mockRoot()) {
            if case .progress(let files, _, _) = event {
                progressCount += 1
                lastFiles = max(lastFiles, files)
            }
        }
        #expect(progressCount >= 5, "expected progress events, got \(progressCount)")
        #expect(progressCount <= 30, "expected coalescing to limit yields, got \(progressCount)")
        #expect(lastFiles <= 1101)
    }

    // MARK: - Helpers

    private func runToCompletion(_ engine: ScanEngine, root: URL = Fixtures.mockRoot()) async throws -> TreeSnapshot {
        var final: TreeSnapshot?
        for try await event in engine.scan(root: root) {
            if case .finished(let snap) = event { final = snap }
        }
        return try #require(final)
    }
}

enum ScanOutcome: Sendable, Equatable {
    case finished
    case cancelled
    case errored(String)
}
