import Foundation

/// Walks a folder tree on several threads and streams `ScanProgress`. Files below
/// `foldBelowBytes` fold into one record per folder, so memory tracks folders, not files.
public final class ScanEngine: Sendable {
    /// Publish a progress event after this many entries or this much time, whichever first.
    public static let defaultPublishCountThreshold: Int = 2500
    public static let defaultPublishIntervalMillis: Int = 200

    /// Files smaller than this are folded into their folder's aggregate record. It matches the
    /// smallest size any cleanup feature considers (stale files, 1 MB).
    public static let defaultFoldBelowBytes: Int64 = 1_000_000

    /// Measured 2026-11-20, 18-core Mac: ~/Library took 20.4 s at 8 threads and 21.3 s at 18;
    /// /System/Library was 8% faster at 18 for twice the CPU. More than 8 buys nothing on disk.
    public static let defaultWorkerCount: Int = min(ProcessInfo.processInfo.activeProcessorCount, 8)

    public let fileSystem: any FileSystem
    public let segmentCapacity: Int32
    public let publishCountThreshold: Int
    public let publishIntervalMillis: Int
    public let foldBelowBytes: Int64
    public let workerCount: Int
    public let volumeLayout: VolumeLayout

    public init(
        fileSystem: any FileSystem,
        segmentCapacity: Int32 = TreeStore.defaultSegmentCapacity,
        publishCountThreshold: Int = ScanEngine.defaultPublishCountThreshold,
        publishIntervalMillis: Int = ScanEngine.defaultPublishIntervalMillis,
        foldBelowBytes: Int64 = ScanEngine.defaultFoldBelowBytes,
        workerCount: Int = ScanEngine.defaultWorkerCount,
        volumeLayout: VolumeLayout = .current
    ) {
        self.fileSystem = fileSystem
        self.segmentCapacity = segmentCapacity
        self.publishCountThreshold = publishCountThreshold
        self.publishIntervalMillis = publishIntervalMillis
        self.foldBelowBytes = foldBelowBytes
        self.workerCount = max(1, workerCount)
        self.volumeLayout = volumeLayout
    }

    /// Start a scan rooted at `root`. Dropping the stream or cancelling its consumer task
    /// stops the workers.
    public func scan(root: URL) -> AsyncThrowingStream<ScanProgress, any Error> {
        let scan = ParallelScan(engine: self, rootPath: root.path)
        return AsyncThrowingStream { continuation in
            scan.continuation = continuation
            continuation.onTermination = { @Sendable _ in scan.cancel() }
            // A plain thread, not a Task: the walk blocks on disk reads for minutes, which
            // would starve Swift's small cooperative thread pool.
            let thread = Thread { scan.run() }
            thread.name = "MacManage scan"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }
}

/// One scan's state. Immutable configuration is read freely; everything else is guarded by
/// `condition`, which is why the class can be shared across worker threads.
final class ParallelScan: @unchecked Sendable {
    /// A folder waiting to be listed, and the record its children are added under.
    private struct Job {
        let path: String
        let ref: NodeRef
    }

    /// An entry that gets its own record. `path` is set for folders the walk will enter;
    /// `isSecondary` marks a later sighting of a hardlinked file, recorded but sized zero.
    private struct Kept {
        var entry: DirEntry
        var path: String? = nil
        var isSecondary = false
        var isUnreadable = false
        var isOtherVolume = false
    }

    private let rootPath: String
    private let fileSystem: any FileSystem
    private let policy: TraversalPolicy
    private let foldBelowBytes: Int64
    private let workerCount: Int
    private let publishCountThreshold: Int
    private let publishIntervalNanos: UInt64
    private let aggregateLabel: String
    /// Set once by `ScanEngine.scan` before the scan thread starts.
    var continuation: AsyncThrowingStream<ScanProgress, any Error>.Continuation?

    // Guarded by `condition`.
    private let condition = NSCondition()
    private let store: TreeStore
    private let hardlinks = InodeDedup()
    private var queue: [Job] = []
    /// Folders queued or being listed. The walk is done when this reaches zero.
    private var pending = 0
    private var cancelled = false
    private var entriesScanned = 0
    private var bytesScanned: Int64 = 0
    private var entriesSincePublish = 0
    private var lastPublishNanos: UInt64 = 0

    /// A scan of `rootPath` with `engine`'s settings. Nothing runs until `run()`.
    init(engine: ScanEngine, rootPath: String) {
        self.rootPath = rootPath
        self.fileSystem = engine.fileSystem
        self.policy = TraversalPolicy(rootPath: rootPath, layout: engine.volumeLayout)
        self.foldBelowBytes = engine.foldBelowBytes
        self.workerCount = engine.workerCount
        self.publishCountThreshold = engine.publishCountThreshold
        self.publishIntervalNanos = UInt64(engine.publishIntervalMillis) * 1_000_000
        self.aggregateLabel = ByteCountFormatter.string(fromByteCount: engine.foldBelowBytes, countStyle: .file)
        self.store = TreeStore(segmentCapacity: engine.segmentCapacity)
    }

    /// Stop handing out folders and wake every waiting worker so the threads exit.
    func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    /// Walk the tree on this thread plus `workerCount - 1` more, then publish the snapshot.
    func run() {
        guard let continuation else { return }
        continuation.yield(.started(rootURL: URL(fileURLWithPath: rootPath)))

        let lister = fileSystem.makeLister()
        let rootInfo = try? lister.info(rootPath)
        store.rootPath = rootPath
        let rootName = (rootPath as NSString).lastPathComponent
        let rootRef = store.appendRecord(NodeRecord(
            parentRef: .invalid, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName(rootName.isEmpty ? rootPath : rootName),
            allocatedSize: 0, mtime: rootInfo?.modificationTime ?? 0,
            flags: Self.directoryFlags(name: rootName)
        ))
        entriesScanned = 1
        queue = [Job(path: rootPath, ref: rootRef)]
        pending = 1
        lastPublishNanos = Self.now()

        let workers = DispatchGroup()
        for _ in 1..<workerCount {
            workers.enter()
            let thread = Thread { [self] in
                work(lister: fileSystem.makeLister())
                workers.leave()
            }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        work(lister: lister)
        workers.wait()

        condition.lock()
        let wasCancelled = cancelled
        condition.unlock()
        if wasCancelled {
            continuation.finish(throwing: CancellationError())
            return
        }
        store.aggregateBottomUp()
        continuation.yield(.finished(snapshot: store.freeze()))
        continuation.finish()
    }

    // MARK: - Workers

    /// One worker's loop: list folders from the queue until the walk ends or is cancelled.
    private func work(lister: any DirectoryLister) {
        while let job = nextJob() {
            do {
                integrate(try lister.list(job.path), of: job)
            } catch {
                markUnreadable(job, error: error)
            }
        }
    }

    /// The next folder to list, waiting while others are still being listed; nil when done.
    private func nextJob() -> Job? {
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty && pending > 0 && !cancelled {
            condition.wait()
        }
        return cancelled ? nil : queue.popLast()
    }

    /// Fold small files, then append the folder's children under the lock.
    private func integrate(_ entries: [DirEntry], of job: Job) {
        // Classify the entries outside the lock: what gets a record, what folds, what is skipped.
        var kept: [Kept] = []
        var hardlinked: [DirEntry] = []
        var smallCount = 0
        var smallBytes: Int64 = 0
        var smallNewest: Int32 = 0
        var failed: [(path: String, error: Int32)] = []
        for entry in entries {
            if entry.readError != 0 {
                // Its type, size and mount status may be missing, so it is neither folded
                // nor entered: it stays visible as unreadable and is reported.
                kept.append(Kept(entry: entry, isUnreadable: true))
                failed.append((Self.join(job.path, entry.name), entry.readError))
                continue
            }
            switch entry.kind {
            case .directory:
                let path = Self.join(job.path, entry.name)
                switch policy.decision(for: path, isMountPoint: entry.isMountPoint) {
                case .enter: kept.append(Kept(entry: entry, path: path))
                case .recordOnly: kept.append(Kept(entry: entry, isOtherVolume: true))
                case .skip: break
                }
            case .file where entry.linkCount > 1:
                hardlinked.append(entry)
            case .file where entry.allocatedSize >= foldBelowBytes, .symlink where foldBelowBytes == 0,
                 .other where foldBelowBytes == 0:
                kept.append(Kept(entry: entry))
            case .file, .symlink, .other:
                smallCount += 1
                smallBytes += entry.allocatedSize
                smallNewest = max(smallNewest, entry.modificationTime)
            }
        }

        condition.lock()
        var counted = smallBytes
        for entry in hardlinked {
            let key = HardlinkKey(deviceID: entry.deviceID, fileID: entry.fileID)
            // Thread timing decides which folder's copy is counted, so a hardlink's bytes can
            // move between folders from one scan to the next; the total never changes. No
            // folder is the right one to credit, and du credits whichever copy it reads first.
            let isFirst = hardlinks.shouldCount(key) == .count
            if entry.allocatedSize >= foldBelowBytes {
                kept.append(Kept(entry: entry, isSecondary: !isFirst))
            } else {
                smallCount += 1
                if isFirst { smallBytes += entry.allocatedSize; counted += entry.allocatedSize }
                smallNewest = max(smallNewest, entry.modificationTime)
            }
        }

        var previous = NodeRef.invalid
        var newJobs = 0
        for item in kept {
            let ref = store.appendRecord(record(for: item, parent: job.ref))
            link(ref, after: previous, parent: job.ref)
            previous = ref
            if let path = item.path {
                queue.append(Job(path: path, ref: ref))
                newJobs += 1
            } else if !item.isSecondary {
                counted += item.entry.allocatedSize
            }
        }
        if smallCount > 0 {
            let ref = store.appendRecord(NodeRecord(
                parentRef: job.ref, firstChildRef: .invalid, nextSiblingRef: .invalid,
                nameRef: store.internName("\(smallCount) \(smallCount == 1 ? "file" : "files") under \(aggregateLabel)"),
                allocatedSize: smallBytes, mtime: smallNewest, flags: NodeFlags.isAggregate
            ))
            link(ref, after: previous, parent: job.ref)
        }

        entriesScanned += entries.count
        bytesScanned += counted
        entriesSincePublish += entries.count
        pending += newJobs - 1
        if pending == 0 {
            condition.broadcast() // the walk is done: release every waiting worker
        } else {
            // One wake-up per new folder. A broadcast would wake every idle worker to contend
            // for the lock on a queue that may hold a single job.
            for _ in 0..<min(newJobs, workerCount) { condition.signal() }
        }

        var progress: ScanProgress?
        let now = Self.now()
        if entriesSincePublish >= publishCountThreshold || now &- lastPublishNanos >= publishIntervalNanos {
            progress = .progress(filesScanned: entriesScanned, bytesScanned: bytesScanned, currentPath: job.path)
            entriesSincePublish = 0
            lastPublishNanos = now
        }
        condition.unlock()

        for item in failed {
            let error = POSIXError(POSIXErrorCode(rawValue: item.error) ?? .EIO)
            continuation?.yield(.warning(url: URL(fileURLWithPath: item.path), reason: ScanWarning(error)))
        }
        if let progress { continuation?.yield(progress) }
    }

    /// Flag a folder that could not be listed, report it, and count it as done.
    private func markUnreadable(_ job: Job, error: any Error) {
        condition.lock()
        store.mutateRecord(at: job.ref) { $0.flags |= NodeFlags.isUnreadable }
        pending -= 1
        if pending == 0 { condition.broadcast() }
        condition.unlock()
        continuation?.yield(.warning(url: URL(fileURLWithPath: job.path), reason: ScanWarning(error)))
    }

    // MARK: - Records

    /// Call with the lock held.
    private func record(for item: Kept, parent: NodeRef) -> NodeRecord {
        let entry = item.entry
        var flags: UInt8 = 0
        switch entry.kind {
        case .directory: flags = Self.directoryFlags(name: entry.name)
        case .symlink: flags = NodeFlags.isSymlink
        case .file, .other: break
        }
        if entry.mayShareBlocks { flags |= NodeFlags.mayBeAPFSClone }
        if item.isSecondary { flags |= NodeFlags.isHardlinkSecondary }
        if item.isUnreadable { flags |= NodeFlags.isUnreadable }
        if item.isOtherVolume { flags |= NodeFlags.isOtherVolume }
        return NodeRecord(
            parentRef: parent, firstChildRef: .invalid, nextSiblingRef: .invalid,
            nameRef: store.internName(entry.name),
            allocatedSize: entry.kind == .directory || item.isSecondary ? 0 : entry.allocatedSize,
            mtime: entry.modificationTime, flags: flags
        )
    }

    /// Wire `ref` into its parent's child chain. Call with the lock held.
    private func link(_ ref: NodeRef, after previous: NodeRef, parent: NodeRef) {
        if previous.isValid {
            store.mutateRecord(at: previous) { $0.nextSiblingRef = ref }
        } else {
            store.mutateRecord(at: parent) { $0.firstChildRef = ref }
        }
    }

    /// Flags for a folder called `name`: a directory, and a package when its extension says so.
    private static func directoryFlags(name: String) -> UInt8 {
        PackageNames.isPackage(name) ? NodeFlags.isDirectory | NodeFlags.isPackage : NodeFlags.isDirectory
    }

    /// `parent/name`, without doubling the slash when `parent` is `/`.
    private static func join(_ parent: String, _ name: String) -> String {
        parent.hasSuffix("/") ? parent + name : parent + "/" + name
    }

    /// Monotonic nanoseconds, for the progress throttle.
    private static func now() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }
}
