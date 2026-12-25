import Foundation
import Darwin
import os

/// Production backend: deletes items permanently using a unified parallel work-stealing pool
/// built on descriptor-anchored `openat(O_NOFOLLOW)` + `fdopendir`/`readdir` + `unlinkat`.
///
/// Compared to pathname-based `removefile(3)`:
/// - Anchors every target to verified parent and root directory descriptors (`F_GETPATH` checked
///   against `refusal(forPath:home:)`, requiring top-level targets to fit within Darwin's
///   `MAXPATHLEN`), re-verifies target anchoring during traversal so a concurrent rename cannot
///   redirect deletion into a protected location, and performs all child opens, unlinks, and
///   directory removals relative to those descriptors with raw entry bytes and `O_NOFOLLOW`
///   (supporting arbitrarily deep descendant paths longer than `PATH_MAX` without `chdir`).
/// - Refuses mount-point targets (by comparing target and parent device/inode identity) and
///   never crosses nested mount points during traversal.
/// - Avoids `lstat` per file by using `dirent.d_type` (falling back to `fstatat` only on
///   `DT_UNKNOWN`) and unlinks relative to each open directory FD.
/// - Dynamically work-steals across all subdirectories at any depth (fixing single-thread stalls
///   on skewed trees such as a project folder containing `node_modules/`), chunks giant flat
///   directories across workers, and runs multi-target batches in one shared pool.
/// - Streams live entry-removal counts and per-target completion events as work proceeds, and
///   honors cooperative cancellation cleanly without leaking file descriptors.
public struct LiveDeleteBackend: TrashBackend {
    /// Default worker count. Measured on an 18-core Apple Silicon Mac on APFS across skewed trees,
    /// balanced trees, flat directories, and multi-worktree batches: 6 workers hit the throughput
    /// sweet spot (~2.3–3.4× faster than the prior 4-thread `removefile` implementation) without
    /// APFS catalog-lock thrashing.
    public static let workers: Int = min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 6)

    /// Minimum files in a single directory before chunking its unlinks across worker threads.
    static let flatDirChunkThreshold = 512
    /// Files per parallel unlink chunk for giant flat directories.
    static let flatDirChunkSize = 512
    /// Maximum file entries buffered per `readdir` pass before unlinking and rescanning,
    /// bounding peak memory on directories with hundreds of thousands of entries.
    static let defaultMaxFilesPerPass = 8_192
    /// Maximum child subdirectories queued per `readdir` pass before rescanning.
    static let defaultMaxDirsPerPass = 4_096
    /// Default minimum interval between progress callbacks, in milliseconds.
    public static let defaultProgressIntervalMillis = 50

    /// The current user's home folder, which `refusal(forPath:home:)` protects.
    let home: String
    /// Number of worker threads used for parallel deletes.
    let workerCount: Int
    /// Throttle interval for progress callbacks, in milliseconds.
    let progressIntervalMillis: Int
    /// Per-pass `readdir` file cap (overridable in tests).
    let maxFilesPerPass: Int
    /// Per-pass `readdir` subdirectory cap (overridable in tests).
    let maxDirsPerPass: Int

    /// A backend that protects `home`, the current user's home folder unless a test passes one.
    public init(
        home: String = NSHomeDirectory(),
        workerCount: Int = LiveDeleteBackend.workers,
        progressIntervalMillis: Int = LiveDeleteBackend.defaultProgressIntervalMillis
    ) {
        self.init(
            home: home,
            workerCount: workerCount,
            progressIntervalMillis: progressIntervalMillis,
            maxFilesPerPass: Self.defaultMaxFilesPerPass,
            maxDirsPerPass: Self.defaultMaxDirsPerPass
        )
    }

    init(
        home: String = NSHomeDirectory(),
        workerCount: Int = LiveDeleteBackend.workers,
        progressIntervalMillis: Int = LiveDeleteBackend.defaultProgressIntervalMillis,
        maxFilesPerPass: Int,
        maxDirsPerPass: Int
    ) {
        self.home = Self.realPath(home) ?? home
        self.workerCount = max(1, workerCount)
        self.progressIntervalMillis = max(0, progressIntervalMillis)
        self.maxFilesPerPass = max(1, maxFilesPerPass)
        self.maxDirsPerPass = max(1, maxDirsPerPass)
    }

    /// Deletes `url` and everything under it, or refuses with the reason `refusal` gives.
    /// Symlinks are removed, never followed.
    public func trash(_ url: URL) -> TrashOutcome {
        trashBatch([url], isCancelled: { false }, onProgress: { _ in }, onItemFinished: { _, _ in })[0]
    }

    /// Deletes every URL in `urls` across one shared worker pool, reporting throttled progress
    /// updates and per-target completions as each target finishes. Returns outcomes in input order.
    public func trashBatch(
        _ urls: [URL],
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        guard !urls.isEmpty else { return [] }
        let runner = ParallelDeleteRunner(
            home: home,
            workerCount: workerCount,
            progressIntervalMillis: progressIntervalMillis,
            maxFilesPerPass: maxFilesPerPass,
            maxDirsPerPass: maxDirsPerPass,
            isCancelled: isCancelled,
            onProgress: onProgress,
            onItemFinished: onItemFinished
        )
        return runner.run(urls)
    }

    /// Why `path` must not be deleted, or nil when it may be. Refuses `/` and its children, `/System`,
    /// disks, every `/Users` home, and `home` wherever it lives, with its Library and every folder above it.
    public static func refusal(forPath path: String, home: String) -> String? {
        guard path.hasPrefix("/") else { return "Not an absolute path." }
        // A scan of `/` reaches user files through the Data volume; check them by their usual path.
        var parts = path.split(separator: "/").map(String.init)
        if parts.starts(with: ["System", "Volumes", "Data"]) { parts.removeFirst(3) }
        let normal = "/" + parts.joined(separator: "/")
        let homeParts = home.split(separator: "/").map(String.init)
        switch true {
        case parts.count <= 1: return "\(normal) is a top-level system folder."
        case parts.first == "System": return "\(normal) is part of macOS."
        case parts.count == 2 && parts[0] == "Volumes": return "\(normal) is a whole disk."
        case parts.count == 2 && parts[0] == "Users": return "\(normal) is a home folder."
        case homeParts.starts(with: parts): return "\(normal) holds this account's home folder."
        case parts == homeParts + ["Library"]: return "\(normal) holds this account's settings."
        default: return nil
        }
    }

    /// Whether an opened directory is itself a mount point relative to its opened parent directory.
    static func isMountPoint(
        targetDev: dev_t,
        targetIno: ino_t,
        parentDev: dev_t,
        parentIno: ino_t
    ) -> Bool {
        targetDev != parentDev || targetIno == parentIno
    }

    /// `path` with every symlink in it resolved, or nil when it does not exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A failure outcome for `code`. A folder that failed part way may already be partly gone.
    static func failure(_ url: URL, _ code: Int32, isFolder: Bool) -> TrashOutcome {
        let reason: TrashFailureReason
        switch code {
        case ENOENT: reason = .noSuchFile
        case EACCES, EPERM: reason = .permissionDenied
        case EROFS: reason = .readOnly
        default: reason = .other
        }
        let text = String(cString: strerror(code)) + (isFolder ? ". Some of it may already be deleted." : ".")
        return TrashOutcome(originalURL: url, result: .failure(reason: reason, localizedDescription: text))
    }
}

// MARK: - Parallel Delete Engine

/// Coordinates a batch of deletes across worker threads with descriptor-anchored traversal,
/// dynamic directory work-stealing, flat-directory chunking, mount-point isolation, throttled
/// progress reporting, and cooperative cancellation.
private final class ParallelDeleteRunner: @unchecked Sendable {
    /// One top-level target URL queued for validation and opening.
    private struct TargetSpec {
        let index: Int
        let url: URL
    }

    /// One opened top-level directory target anchored by verified parent and root descriptors.
    private final class TargetState: @unchecked Sendable {
        let index: Int
        let url: URL
        let path: String
        /// NUL-terminated raw POSIX bytes of the target's leaf entry inside `parentFD`.
        let rawLeafName: [CChar]
        let rootDev: dev_t
        let rootIno: ino_t
        /// Verified descriptor of the target's parent directory; used to verify and remove `rawLeafName`.
        var parentFD: Int32
        /// Verified descriptor of the target directory itself; anchors all relative `openat` calls.
        var rootFD: Int32
        /// Set when target revalidation detects the target was moved or escaped its verified location.
        let aborted = OSAllocatedUnfairLock(initialState: false)
        /// First non-ENOENT errno encountered inside this folder, guarded by `condition`.
        var firstError: Int32?

        var isAborted: Bool {
            aborted.withLock { $0 }
        }

        init(
            index: Int,
            url: URL,
            path: String,
            rawLeafName: [CChar],
            parentFD: Int32,
            rootFD: Int32,
            rootDev: dev_t,
            rootIno: ino_t
        ) {
            self.index = index
            self.url = url
            self.path = path
            self.rawLeafName = rawLeafName
            self.parentFD = parentFD
            self.rootFD = rootFD
            self.rootDev = rootDev
            self.rootIno = rootIno
        }

        func closeDescriptors() {
            if rootFD >= 0 {
                close(rootFD)
                rootFD = -1
            }
            if parentFD >= 0 {
                close(parentFD)
                parentFD = -1
            }
        }

        deinit {
            closeDescriptors()
        }
    }

    /// Result of validating and opening one top-level target.
    private enum PreparedTarget {
        case finished(outcome: TrashOutcome, removedEntry: Bool, displayPath: String)
        case directory(TargetState)
    }

    /// One directory in a target tree. Removed via descriptor-relative `unlinkat(AT_REMOVEDIR)`
    /// as soon as `remainingWork` hits 0.
    private final class DirNode: @unchecked Sendable {
        let target: TargetState
        /// Display-only path used for progress reporting; never passed to filesystem syscalls.
        let path: String
        let parent: DirNode?
        /// NUL-terminated raw POSIX entry bytes inside `parent` (empty for the target's root node).
        let rawName: [CChar]
        /// Unfinished child directories + unfinished unlink chunks, guarded by `condition`.
        var remainingWork: Int32 = 0
        /// Duplicated directory FD shared across parallel unlink chunks of a giant flat folder.
        var sharedFD: Int32 = -1
        /// Unfinished unlink chunks still using `sharedFD`, guarded by `condition`.
        var remainingChunks: Int32 = 0
        /// True when the latest `readdir` pass stopped at the batch cap before EOF and must be
        /// re-scanned once this pass's work finishes (provided at least one entry was removed).
        var needsRescan: Bool = false
        /// Entries removed during the current bounded pass, guarded by `condition`.
        var batchRemoved: Int = 0

        init(target: TargetState, path: String, parent: DirNode?, rawName: [CChar]) {
            self.target = target
            self.path = path
            self.parent = parent
            self.rawName = rawName
        }

        func closeSharedFD() {
            if sharedFD >= 0 {
                close(sharedFD)
                sharedFD = -1
            }
        }

        deinit {
            closeSharedFD()
        }
    }

    /// Immutable flat C-string buffer of filenames shared zero-copy across unlink chunks.
    private final class ChunkBuffer: @unchecked Sendable {
        let names: [CChar]
        let offsets: [Int]

        init(names: [CChar], offsets: [Int]) {
            self.names = names
            self.offsets = offsets
        }
    }

    private enum WorkItem {
        case pendingTarget(TargetSpec)
        case directory(DirNode)
        case unlinkChunk(node: DirNode, buffer: ChunkBuffer, range: Range<Int>)
    }

    private let home: String
    private let workerCount: Int
    private let maxActiveDirTargets: Int
    private let progressIntervalNanos: UInt64
    private let maxFilesPerPass: Int
    private let maxDirsPerPass: Int
    private let isCancelled: @Sendable () -> Bool
    private let onProgress: @Sendable (TrashProgressUpdate) -> Void
    private let onItemFinished: @Sendable (Int, TrashOutcome) -> Void
    /// Serializes `onProgress` calls so concurrent workers never deliver stale counts out of order.
    private let progressEmitLock = OSAllocatedUnfairLock(initialState: (entries: 0, completed: 0, emittedAny: false))

    // Everything below is guarded by `condition`.
    private let condition = NSCondition()
    private var outcomes: [TrashOutcome?] = []
    private var totalTargets = 0
    private var completedTargets = 0
    private var entriesRemoved = 0
    private var lastProgressNanos: UInt64 = 0
    /// Unlink chunks for open giant flat directories; popped before `dirQueue` to bound open FDs.
    private var chunkQueue: [WorkItem] = []
    /// Directories waiting to be listed/unlinked; LIFO for cache locality and bounded memory.
    private var dirQueue: [WorkItem] = []
    /// Top-level targets not yet opened; popped when `activeDirTargets < maxActiveDirTargets`.
    private var targetQueue: [TargetSpec] = []
    /// Total items queued or currently being processed by workers. Zero means the batch is done.
    private var pending = 0
    /// Number of currently open directory targets (each holds `parentFD` + `rootFD`).
    private var activeDirTargets = 0
    /// Number of currently open `sharedFD`s across giant flat directories (capped at `workerCount`).
    private var activeSharedFDs = 0
    /// Active directory targets tracked for deterministic FD cleanup if cancelled mid-flight.
    private var openTargets: [ObjectIdentifier: TargetState] = [:]
    /// Active flat-directory nodes with open `sharedFD` tracked for cleanup on cancellation.
    private var openSharedNodes: [ObjectIdentifier: DirNode] = [:]

    init(
        home: String,
        workerCount: Int,
        progressIntervalMillis: Int,
        maxFilesPerPass: Int,
        maxDirsPerPass: Int,
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) {
        self.home = home
        self.workerCount = workerCount
        self.maxActiveDirTargets = max(workerCount * 4, 32)
        self.progressIntervalNanos = UInt64(progressIntervalMillis) * 1_000_000
        self.maxFilesPerPass = maxFilesPerPass
        self.maxDirsPerPass = maxDirsPerPass
        self.isCancelled = isCancelled
        self.onProgress = onProgress
        self.onItemFinished = onItemFinished
    }

    func run(_ urls: [URL]) -> [TrashOutcome] {
        totalTargets = urls.count
        outcomes = Array(repeating: nil, count: urls.count)
        lastProgressNanos = Self.now()

        // Inline fast path for a small batch of standalone files (no directories -> zero thread spawn).
        var initialDirNode: DirNode?
        var remainingStart = 0
        if urls.count <= 4 {
            for (index, url) in urls.enumerated() {
                if isCancelled() {
                    return finalizedOutcomes(for: urls)
                }
                switch openOrDeleteTarget(TargetSpec(index: index, url: url)) {
                case .finished(let outcome, let removedEntry, let displayPath):
                    outcomes[index] = outcome
                    completedTargets += 1
                    if removedEntry { entriesRemoved += 1 }
                    onItemFinished(index, outcome)
                    emitProgress(TrashProgressUpdate(
                        entriesRemoved: entriesRemoved,
                        completedTargets: completedTargets,
                        totalTargets: totalTargets,
                        currentPath: displayPath
                    ))
                    remainingStart = index + 1
                case .directory(let target):
                    let rootNode = DirNode(target: target, path: target.path, parent: nil, rawName: [])
                    initialDirNode = rootNode
                    activeDirTargets = 1
                    openTargets[ObjectIdentifier(target)] = target
                    remainingStart = index + 1
                }
                if initialDirNode != nil { break }
            }
            if initialDirNode == nil {
                return finalizedOutcomes(for: urls)
            }
        }

        // Seed worker queues: LIFO pop order starts from the earliest target first.
        if let rootNode = initialDirNode {
            dirQueue.append(.directory(rootNode))
        }
        if remainingStart < urls.count {
            targetQueue = (remainingStart..<urls.count).reversed().map { TargetSpec(index: $0, url: urls[$0]) }
        }
        pending = dirQueue.count + targetQueue.count
        guard pending > 0 else {
            return finalizedOutcomes(for: urls)
        }

        let threadCount = initialDirNode != nil ? workerCount : min(workerCount, pending)
        let group = DispatchGroup()
        for idx in 1..<threadCount {
            group.enter()
            let thread = Thread { [self] in
                workerLoop()
                group.leave()
            }
            thread.name = "MacManage delete worker \(idx)"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        workerLoop()
        group.wait()

        // If cancelled mid-flight, close any descriptors still held by abandoned targets/chunks.
        cleanupOpenDescriptors()
        return finalizedOutcomes(for: urls)
    }

    // MARK: - Target Validation & Descriptor Anchoring

    /// Validates `spec` against `refusal` and anchors it to verified file descriptors. Standalone
    /// files/symlinks, refused paths, mount-point targets, and missing entries finish immediately;
    /// valid directory targets return an anchored `TargetState` holding `parentFD` and `rootFD`.
    private func openOrDeleteTarget(_ spec: TargetSpec) -> PreparedTarget {
        let stdURL = spec.url.standardizedFileURL
        let path = stdURL.path
        let leafName = stdURL.lastPathComponent

        if let reason = LiveDeleteBackend.refusal(forPath: path, home: home) {
            return .finished(
                outcome: TrashOutcome(originalURL: spec.url, result: .failure(reason: .refused, localizedDescription: reason)),
                removedEntry: false,
                displayPath: path
            )
        }

        guard !leafName.isEmpty, leafName != "/", leafName != ".", leafName != "..",
              let (rawParentPath, rawLeafName) = Self.splitRawPath(for: stdURL)
        else {
            return .finished(
                outcome: TrashOutcome(
                    originalURL: spec.url,
                    result: .failure(reason: .refused, localizedDescription: "\(path) cannot be deleted directly.")
                ),
                removedEntry: false,
                displayPath: path
            )
        }

        let parentFD = rawParentPath.withUnsafeBufferPointer { buf in
            open(buf.baseAddress!, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard parentFD >= 0 else {
            return .finished(
                outcome: LiveDeleteBackend.failure(spec.url, errno, isFolder: false),
                removedEntry: false,
                displayPath: path
            )
        }

        guard let canonicalParent = Self.canonicalPath(ofFD: parentFD) else {
            let code = errno
            close(parentFD)
            return .finished(
                outcome: LiveDeleteBackend.failure(spec.url, code, isFolder: false),
                removedEntry: false,
                displayPath: path
            )
        }

        let canonicalTargetViaParent = Self.join(canonicalParent, leafName)
        if let reason = LiveDeleteBackend.refusal(forPath: canonicalTargetViaParent, home: home) {
            close(parentFD)
            return .finished(
                outcome: TrashOutcome(originalURL: spec.url, result: .failure(reason: .refused, localizedDescription: reason)),
                removedEntry: false,
                displayPath: path
            )
        }

        var entryStat = stat()
        let statOK = rawLeafName.withUnsafeBufferPointer { buf in
            fstatat(parentFD, buf.baseAddress!, &entryStat, AT_SYMLINK_NOFOLLOW) == 0
        }
        guard statOK else {
            let code = errno
            close(parentFD)
            return .finished(
                outcome: LiveDeleteBackend.failure(spec.url, code, isFolder: false),
                removedEntry: false,
                displayPath: path
            )
        }

        let isFolder = (entryStat.st_mode & S_IFMT) == S_IFDIR
        if !isFolder {
            let removed = rawLeafName.withUnsafeBufferPointer { buf in
                unlinkat(parentFD, buf.baseAddress!, 0) == 0
            }
            let code = removed ? 0 : errno
            close(parentFD)
            let outcome: TrashOutcome = removed
                ? TrashOutcome(originalURL: spec.url, result: .success)
                : LiveDeleteBackend.failure(spec.url, code, isFolder: false)
            return .finished(outcome: outcome, removedEntry: removed, displayPath: path)
        }

        // Open the directory relative to the verified parentFD with O_NOFOLLOW so a concurrent
        // symlink replacement cannot redirect deletion outside the verified directory.
        let rootFD = rawLeafName.withUnsafeBufferPointer { buf in
            openat(parentFD, buf.baseAddress!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard rootFD >= 0 else {
            let code = errno
            close(parentFD)
            return .finished(
                outcome: LiveDeleteBackend.failure(spec.url, code, isFolder: true),
                removedEntry: false,
                displayPath: path
            )
        }

        // Re-validate the opened target descriptor's own canonical path against the refusal policy.
        guard let canonicalRoot = Self.canonicalPath(ofFD: rootFD) else {
            let code = errno
            close(rootFD)
            close(parentFD)
            return .finished(
                outcome: LiveDeleteBackend.failure(spec.url, code, isFolder: true),
                removedEntry: false,
                displayPath: path
            )
        }
        if let reason = LiveDeleteBackend.refusal(forPath: canonicalRoot, home: home) {
            close(rootFD)
            close(parentFD)
            return .finished(
                outcome: TrashOutcome(originalURL: spec.url, result: .failure(reason: .refused, localizedDescription: reason)),
                removedEntry: false,
                displayPath: path
            )
        }

        var parentStat = stat()
        var rootStat = stat()
        guard fstat(parentFD, &parentStat) == 0, fstat(rootFD, &rootStat) == 0 else {
            let code = errno
            close(rootFD)
            close(parentFD)
            return .finished(
                outcome: LiveDeleteBackend.failure(spec.url, code, isFolder: true),
                removedEntry: false,
                displayPath: path
            )
        }

        // Refuse targets that are themselves mount points so we never wipe a mounted volume's
        // contents before failing rmdir with EBUSY.
        if LiveDeleteBackend.isMountPoint(
            targetDev: rootStat.st_dev,
            targetIno: rootStat.st_ino,
            parentDev: parentStat.st_dev,
            parentIno: parentStat.st_ino
        ) {
            close(rootFD)
            close(parentFD)
            return .finished(
                outcome: TrashOutcome(
                    originalURL: spec.url,
                    result: .failure(reason: .refused, localizedDescription: "\(path) is a mounted volume.")
                ),
                removedEntry: false,
                displayPath: path
            )
        }

        let target = TargetState(
            index: spec.index,
            url: spec.url,
            path: path,
            rawLeafName: rawLeafName,
            parentFD: parentFD,
            rootFD: rootFD,
            rootDev: rootStat.st_dev,
            rootIno: rootStat.st_ino
        )
        return .directory(target)
    }

    // MARK: - Worker Pool

    private func workerLoop() {
        var nameBuf: [CChar] = []
        nameBuf.reserveCapacity(16_384)
        var nameOffsets: [Int] = []
        nameOffsets.reserveCapacity(512)

        while let item = nextWorkItem() {
            switch item {
            case .pendingTarget(let spec):
                processPendingTarget(spec, nameBuf: &nameBuf, nameOffsets: &nameOffsets)
            case .directory(let node):
                processDirectory(node, nameBuf: &nameBuf, nameOffsets: &nameOffsets)
            case .unlinkChunk(let node, let buffer, let range):
                processUnlinkChunk(node: node, buffer: buffer, range: range)
            }
        }
    }

    private func nextWorkItem() -> WorkItem? {
        condition.lock()
        defer { condition.unlock() }
        while pending > 0 {
            if isCancelled() {
                condition.broadcast()
                return nil
            }
            if let chunk = chunkQueue.popLast() { return chunk }
            if let dir = dirQueue.popLast() { return dir }
            if activeDirTargets < maxActiveDirTargets, let spec = targetQueue.popLast() {
                return .pendingTarget(spec)
            }
            condition.wait()
        }
        return nil
    }

    private func processPendingTarget(
        _ spec: TargetSpec,
        nameBuf: inout [CChar],
        nameOffsets: inout [Int]
    ) {
        if isCancelled() {
            signalCancellation()
            return
        }
        switch openOrDeleteTarget(spec) {
        case .finished(let outcome, let removedEntry, let displayPath):
            let update: TrashProgressUpdate?
            condition.lock()
            outcomes[spec.index] = outcome
            completedTargets += 1
            if removedEntry { entriesRemoved += 1 }
            update = makeProgressUpdateLocked(currentPath: displayPath, force: completedTargets == totalTargets)
            pending -= 1
            if pending == 0 { condition.broadcast() }
            condition.unlock()

            onItemFinished(spec.index, outcome)
            if let update { emitProgress(update) }

        case .directory(let target):
            condition.lock()
            activeDirTargets += 1
            openTargets[ObjectIdentifier(target)] = target
            condition.unlock()

            let rootNode = DirNode(target: target, path: target.path, parent: nil, rawName: [])
            processDirectory(rootNode, nameBuf: &nameBuf, nameOffsets: &nameOffsets)
        }
    }

    private func processDirectory(
        _ node: DirNode,
        nameBuf: inout [CChar],
        nameOffsets: inout [Int]
    ) {
        if isCancelled() {
            signalCancellation()
            return
        }
        nameBuf.removeAll(keepingCapacity: true)
        nameOffsets.removeAll(keepingCapacity: true)

        let fd = openRelativeDirectory(node)
        guard fd >= 0 else {
            let code = errno
            if code != EXDEV {
                recordSubError(code, on: node.target)
            }
            finishDirectory(node)
            completePendingItem()
            return
        }

        guard let dir = fdopendir(fd) else {
            let code = errno
            close(fd)
            recordSubError(code, on: node.target)
            finishDirectory(node)
            completePendingItem()
            return
        }

        var childNodes: [DirNode] = []
        var seenEntries = 0
        var hitBatchCap = false
        while let ent = readdir(dir) {
            if (seenEntries & 127) == 0 && isCancelled() {
                closedir(dir)
                signalCancellation()
                return
            }
            seenEntries += 1
            let namlen = Int(ent.pointee.d_namlen)
            let dtype = ent.pointee.d_type
            withUnsafePointer(to: &ent.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: namlen + 1) { cstr in
                    if cstr[0] == 0x2E && (namlen == 1 || (namlen == 2 && cstr[1] == 0x2E)) {
                        return
                    }
                    var isDir = (dtype == UInt8(DT_DIR))
                    if dtype == UInt8(DT_UNKNOWN) {
                        var est = stat()
                        isDir = fstatat(fd, cstr, &est, AT_SYMLINK_NOFOLLOW) == 0
                            && (est.st_mode & S_IFMT) == S_IFDIR
                    }
                    if isDir {
                        let rawName = Array(UnsafeBufferPointer(start: cstr, count: namlen + 1))
                        let displayName = String(cString: cstr)
                        childNodes.append(DirNode(
                            target: node.target,
                            path: Self.join(node.path, displayName),
                            parent: node,
                            rawName: rawName
                        ))
                    } else {
                        nameOffsets.append(nameBuf.count)
                        nameBuf.append(contentsOf: UnsafeBufferPointer(start: cstr, count: namlen + 1))
                    }
                }
            }
            if nameOffsets.count >= maxFilesPerPass || childNodes.count >= maxDirsPerPass {
                hitBatchCap = true
                break
            }
        }

        if isCancelled() {
            closedir(dir)
            signalCancellation()
            return
        }

        // Re-verify the target is still anchored at its validated location before destructive unlinks.
        if !nameOffsets.isEmpty || !childNodes.isEmpty {
            let anchorErr = verifyTargetAnchored(node.target)
            if anchorErr != 0 {
                closedir(dir)
                recordSubError(anchorErr, on: node.target)
                finishDirectory(node)
                completePendingItem()
                return
            }
        }

        // Giant flat directory: if an FD slot is free, dup(fd) and hand chunks to the worker pool.
        if nameOffsets.count > LiveDeleteBackend.flatDirChunkThreshold && workerCount > 1 {
            if let dupFD = tryReserveSharedFD(from: fd, for: node) {
                closedir(dir)
                let buffer = ChunkBuffer(names: nameBuf, offsets: nameOffsets)
                let chunkSize = LiveDeleteBackend.flatDirChunkSize
                var chunks: [WorkItem] = []
                chunks.reserveCapacity((nameOffsets.count + chunkSize - 1) / chunkSize)
                var start = 0
                while start < nameOffsets.count {
                    let end = min(start + chunkSize, nameOffsets.count)
                    chunks.append(.unlinkChunk(node: node, buffer: buffer, range: start..<end))
                    start = end
                }
                let addedWork = chunks.count + childNodes.count
                condition.lock()
                node.sharedFD = dupFD
                node.remainingChunks = Int32(chunks.count)
                node.remainingWork = Int32(addedWork)
                node.needsRescan = hitBatchCap
                node.batchRemoved = 0
                chunkQueue.append(contentsOf: chunks)
                for child in childNodes { dirQueue.append(.directory(child)) }
                pending += addedWork - 1
                for _ in 0..<min(addedWork, workerCount) { condition.signal() }
                condition.unlock()
                return
            }
        }

        // Normal directory: unlink all files relative to `fd` after `readdir` finishes so we never
        // mutate the directory B-tree while iterating its cursor.
        var localRemoved = 0
        var totalRemovedInline = 0
        var localFirstError: Int32?
        var cancelledDuringUnlink = false
        var abortedDuringUnlink = false
        nameBuf.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for (idx, offset) in nameOffsets.enumerated() {
                if (idx & 63) == 0 && isCancelled() {
                    cancelledDuringUnlink = true
                    break
                }
                if unlinkat(fd, base + offset, 0) == 0 {
                    localRemoved += 1
                    totalRemovedInline += 1
                    if localRemoved >= 256 {
                        flushProgress(removed: localRemoved, error: localFirstError, target: node.target, currentPath: node.path)
                        localRemoved = 0
                        localFirstError = nil
                        let anchorErr = verifyTargetAnchored(node.target)
                        if anchorErr != 0 {
                            localFirstError = anchorErr
                            abortedDuringUnlink = true
                            break
                        }
                    }
                } else {
                    let code = errno
                    if code != ENOENT && localFirstError == nil {
                        localFirstError = code
                    }
                }
            }
        }
        closedir(dir)

        if cancelledDuringUnlink {
            signalCancellation()
            return
        }

        if localRemoved > 0 || localFirstError != nil {
            flushProgress(removed: localRemoved, error: localFirstError, target: node.target, currentPath: node.path)
        }

        if abortedDuringUnlink {
            finishDirectory(node)
            completePendingItem()
            return
        }

        if childNodes.isEmpty {
            if hitBatchCap && totalRemovedInline > 0 && !isCancelled() {
                // More entries remain in this directory; re-queue `node` in place of this item.
                condition.lock()
                dirQueue.append(.directory(node))
                condition.signal()
                condition.unlock()
                return
            }
            finishDirectory(node)
            completePendingItem()
        } else {
            condition.lock()
            node.remainingWork = Int32(childNodes.count)
            node.needsRescan = hitBatchCap
            node.batchRemoved = totalRemovedInline
            for child in childNodes { dirQueue.append(.directory(child)) }
            pending += childNodes.count - 1
            for _ in 0..<min(childNodes.count, workerCount) { condition.signal() }
            condition.unlock()
        }
    }

    private func processUnlinkChunk(node: DirNode, buffer: ChunkBuffer, range: Range<Int>) {
        if isCancelled() {
            signalCancellation()
            return
        }
        let fd = node.sharedFD
        var localRemoved = 0
        var localFirstError: Int32?
        var cancelledDuringChunk = false

        let anchorErr = verifyTargetAnchored(node.target)
        if anchorErr != 0 {
            localFirstError = anchorErr
        } else {
            buffer.names.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for (step, i) in range.enumerated() {
                    if (step & 63) == 0 && isCancelled() {
                        cancelledDuringChunk = true
                        break
                    }
                    if unlinkat(fd, base + buffer.offsets[i], 0) == 0 {
                        localRemoved += 1
                    } else {
                        let code = errno
                        if code != ENOENT && localFirstError == nil {
                            localFirstError = code
                        }
                    }
                }
            }
        }

        if cancelledDuringChunk {
            signalCancellation()
            return
        }

        // Close sharedFD BEFORE decrementing remainingWork so the FD is guaranteed closed before rmdir/rescan.
        var fdToClose: Int32 = -1
        let update: TrashProgressUpdate?
        condition.lock()
        if let err = localFirstError, node.target.firstError == nil {
            node.target.firstError = err
        }
        entriesRemoved += localRemoved
        node.batchRemoved += localRemoved
        update = makeProgressUpdateLocked(currentPath: node.path, force: false)
        node.remainingChunks -= 1
        if node.remainingChunks == 0 {
            fdToClose = node.sharedFD
            node.sharedFD = -1
            activeSharedFDs -= 1
            openSharedNodes.removeValue(forKey: ObjectIdentifier(node))
        }
        condition.unlock()

        if let update { emitProgress(update) }
        if fdToClose >= 0 { close(fdToClose) }

        var nodeReady = false
        condition.lock()
        node.remainingWork -= 1
        if node.remainingWork == 0 {
            if node.needsRescan && node.batchRemoved > 0 && !node.target.isAborted && !isCancelled() {
                node.needsRescan = false
                node.batchRemoved = 0
                dirQueue.append(.directory(node))
                pending += 1
                condition.signal()
            } else {
                nodeReady = true
            }
        }
        condition.unlock()

        if nodeReady {
            finishDirectory(node)
        }
        completePendingItem()
    }

    /// Removes `startNode` via descriptor-relative `unlinkat(AT_REMOVEDIR)` and bubbles up any
    /// ancestors whose last remaining child just completed.
    private func finishDirectory(_ startNode: DirNode) {
        var current: DirNode? = startNode
        while let cur = current {
            if isCancelled() {
                signalCancellation()
                return
            }
            let removed: Bool
            let err: Int32?
            if cur.target.isAborted {
                if cur.parent == nil {
                    cur.target.closeDescriptors()
                }
                removed = false
                err = EPERM
            } else {
                removed = removeEmptyDirectory(cur) == 0
                err = removed ? nil : errno
            }

            if cur.parent == nil {
                // Top-level target folder is done; its descriptors are closed by removeEmptyDirectory/abort.
                let outcome: TrashOutcome
                let update: TrashProgressUpdate
                condition.lock()
                activeDirTargets -= 1
                openTargets.removeValue(forKey: ObjectIdentifier(cur.target))
                if removed {
                    entriesRemoved += 1
                    outcome = TrashOutcome(originalURL: cur.target.url, result: .success)
                } else {
                    let code = cur.target.firstError ?? err ?? EIO
                    outcome = LiveDeleteBackend.failure(cur.target.url, code, isFolder: true)
                }
                outcomes[cur.target.index] = outcome
                completedTargets += 1
                update = makeProgressUpdateLocked(currentPath: cur.path, force: true)!
                condition.signal()
                condition.unlock()

                onItemFinished(cur.target.index, outcome)
                emitProgress(update)
                break
            } else {
                let parent = cur.parent!
                var parentReady = false
                let update: TrashProgressUpdate?
                condition.lock()
                if removed {
                    entriesRemoved += 1
                    parent.batchRemoved += 1
                } else if let err, err != ENOENT, cur.target.firstError == nil {
                    cur.target.firstError = err
                }
                parent.remainingWork -= 1
                if parent.remainingWork == 0 {
                    if parent.needsRescan && parent.batchRemoved > 0 && !cur.target.isAborted && !isCancelled() {
                        parent.needsRescan = false
                        parent.batchRemoved = 0
                        dirQueue.append(.directory(parent))
                        pending += 1
                        condition.signal()
                    } else {
                        parentReady = true
                    }
                }
                update = makeProgressUpdateLocked(currentPath: cur.path, force: false)
                condition.unlock()

                if let update { emitProgress(update) }
                current = parentReady ? parent : nil
            }
        }
    }

    // MARK: - Shared Helpers

    private func signalCancellation() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    private func cleanupOpenDescriptors() {
        condition.lock()
        let nodes = Array(openSharedNodes.values)
        let targets = Array(openTargets.values)
        openSharedNodes.removeAll()
        openTargets.removeAll()
        chunkQueue.removeAll()
        dirQueue.removeAll()
        targetQueue.removeAll()
        condition.unlock()

        for node in nodes { node.closeSharedFD() }
        for target in targets { target.closeDescriptors() }
    }

    private func tryReserveSharedFD(from fd: Int32, for node: DirNode) -> Int32? {
        condition.lock()
        guard activeSharedFDs < workerCount else {
            condition.unlock()
            return nil
        }
        activeSharedFDs += 1
        condition.unlock()

        let dupFD = dup(fd)
        if dupFD >= 0 {
            _ = fcntl(dupFD, F_SETFD, FD_CLOEXEC)
            condition.lock()
            openSharedNodes[ObjectIdentifier(node)] = node
            condition.unlock()
            return dupFD
        }
        condition.lock()
        activeSharedFDs -= 1
        condition.unlock()
        return nil
    }

    private func recordSubError(_ code: Int32, on target: TargetState) {
        guard code != ENOENT else { return }
        condition.lock()
        if target.firstError == nil { target.firstError = code }
        condition.unlock()
    }

    private func flushProgress(removed: Int, error: Int32?, target: TargetState, currentPath: String) {
        let update: TrashProgressUpdate?
        condition.lock()
        if let error, target.firstError == nil {
            target.firstError = error
        }
        entriesRemoved += removed
        update = makeProgressUpdateLocked(currentPath: currentPath, force: false)
        condition.unlock()
        if let update { emitProgress(update) }
    }

    /// Emits `update` in strictly monotonic order across worker threads, dropping stale snapshots
    /// from preempted threads so progress meters never step backward.
    private func emitProgress(_ update: TrashProgressUpdate) {
        progressEmitLock.withLock { state in
            let incomingEntries = update.entriesRemoved ?? state.entries
            let advances = !state.emittedAny
                || incomingEntries > state.entries
                || update.completedTargets > state.completed
            guard advances else { return }
            let monotonic = TrashProgressUpdate(
                entriesRemoved: max(incomingEntries, state.entries),
                completedTargets: max(update.completedTargets, state.completed),
                totalTargets: update.totalTargets,
                currentPath: update.currentPath
            )
            state.entries = monotonic.entriesRemoved ?? state.entries
            state.completed = monotonic.completedTargets
            state.emittedAny = true
            onProgress(monotonic)
        }
    }

    private func completePendingItem() {
        condition.lock()
        pending -= 1
        if pending == 0 { condition.broadcast() }
        condition.unlock()
    }

    /// Build a progress update when `force` is true or the throttle interval has elapsed.
    /// Must be called with `condition` locked.
    private func makeProgressUpdateLocked(currentPath: String, force: Bool) -> TrashProgressUpdate? {
        let now = Self.now()
        guard force || progressIntervalNanos == 0 || (now &- lastProgressNanos) >= progressIntervalNanos else {
            return nil
        }
        lastProgressNanos = now
        return TrashProgressUpdate(
            entriesRemoved: entriesRemoved,
            completedTargets: completedTargets,
            totalTargets: totalTargets,
            currentPath: currentPath
        )
    }

    private func finalizedOutcomes(for urls: [URL]) -> [TrashOutcome] {
        zip(urls, outcomes).map { url, outcome in
            outcome ?? TrashOutcome(
                originalURL: url,
                result: .failure(reason: .other, localizedDescription: "Delete did not complete.")
            )
        }
    }

    // MARK: - Descriptor-Anchored Filesystem Primitives

    /// Extracts NUL-terminated raw POSIX parent and leaf byte buffers from `url` without
    /// lossy UTF-8 re-encoding.
    private static func splitRawPath(for url: URL) -> (parent: [CChar], leaf: [CChar])? {
        url.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else { return nil }
            var len = strlen(ptr)
            guard len > 0 else { return nil }
            let slash = CChar(0x2F)
            while len > 1 && ptr[len - 1] == slash {
                len -= 1
            }
            guard len > 1 else { return nil }
            var lastSlash = len - 1
            while lastSlash > 0 && ptr[lastSlash] != slash {
                lastSlash -= 1
            }
            guard ptr[lastSlash] == slash else { return nil }
            let leafStart = lastSlash + 1
            let leafLen = len - leafStart
            guard leafLen > 0 else { return nil }

            let parentLen = lastSlash == 0 ? 1 : lastSlash
            var parent = [CChar](repeating: 0, count: parentLen + 1)
            for i in 0..<parentLen { parent[i] = ptr[i] }
            var leaf = [CChar](repeating: 0, count: leafLen + 1)
            for i in 0..<leafLen { leaf[i] = ptr[leafStart + i] }
            return (parent, leaf)
        }
    }

    /// Returns the kernel's canonical path for an already-open directory descriptor via `F_GETPATH`
    /// (bounded by Darwin's `MAXPATHLEN`; top-level targets exceeding that limit fail closed).
    private static func canonicalPath(ofFD fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return String(cString: base)
        }
    }

    /// Verifies that `target.rootFD` is still linked at `(target.parentFD, target.rawLeafName)`
    /// with its original `(rootDev, rootIno)` identity and that its current canonical path still
    /// passes `refusal(forPath:home:)`. Returns `0` when valid, or an `errno` value (marking
    /// `target.aborted`) if another process renamed or moved the target during traversal.
    private func verifyTargetAnchored(_ target: TargetState) -> Int32 {
        if target.isAborted { return EPERM }
        let parentFD = target.parentFD
        let rootFD = target.rootFD
        guard parentFD >= 0, rootFD >= 0 else {
            target.aborted.withLock { $0 = true }
            return EBADF
        }

        var verifyStat = stat()
        let statOK = target.rawLeafName.withUnsafeBufferPointer { buf in
            fstatat(parentFD, buf.baseAddress!, &verifyStat, AT_SYMLINK_NOFOLLOW) == 0
        }
        guard statOK,
              verifyStat.st_dev == target.rootDev,
              verifyStat.st_ino == target.rootIno
        else {
            target.aborted.withLock { $0 = true }
            return EPERM
        }

        guard let canonicalRoot = Self.canonicalPath(ofFD: rootFD),
              LiveDeleteBackend.refusal(forPath: canonicalRoot, home: home) == nil
        else {
            target.aborted.withLock { $0 = true }
            return EPERM
        }
        return 0
    }

    /// Opens `node` strictly relative to its target's anchored `rootFD`, re-verifying target
    /// containment, using raw entry bytes with `O_NOFOLLOW`, and verifying same-device identity
    /// on every hop. Sets `errno = EXDEV` if a nested mount point is encountered.
    private func openRelativeDirectory(_ node: DirNode) -> Int32 {
        let anchorErr = verifyTargetAnchored(node.target)
        guard anchorErr == 0 else {
            errno = anchorErr
            return -1
        }
        let rootFD = node.target.rootFD
        if node.parent == nil {
            // Fresh open file description on the exact anchored root vnode for `fdopendir`.
            return openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        var rawComponents: [[CChar]] = []
        var cursor = node
        while let parent = cursor.parent {
            rawComponents.append(cursor.rawName)
            cursor = parent
        }
        var curFD = rootFD
        var ownsCurFD = false
        for rawComponent in rawComponents.reversed() {
            let next = rawComponent.withUnsafeBufferPointer { buf in
                openat(curFD, buf.baseAddress!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let saved = errno
            if ownsCurFD { close(curFD) }
            guard next >= 0 else {
                errno = saved
                return -1
            }
            var hopStat = stat()
            guard fstat(next, &hopStat) == 0 else {
                let statErr = errno
                close(next)
                errno = statErr
                return -1
            }
            guard hopStat.st_dev == node.target.rootDev else {
                close(next)
                errno = EXDEV
                return -1
            }
            curFD = next
            ownsCurFD = true
        }
        return curFD
    }

    /// Removes an empty directory strictly through verified parent descriptors (`unlinkat` with
    /// `AT_REMOVEDIR`) and raw entry bytes, never reconstructing full paths.
    private func removeEmptyDirectory(_ node: DirNode) -> Int32 {
        guard let parent = node.parent else {
            // Top-level target root: re-verify anchor, close rootFD, unlinkat on parentFD, close parentFD.
            let target = node.target
            let anchorErr = verifyTargetAnchored(target)
            if target.rootFD >= 0 {
                close(target.rootFD)
                target.rootFD = -1
            }
            let parentFD = target.parentFD
            guard anchorErr == 0, parentFD >= 0 else {
                if parentFD >= 0 {
                    close(parentFD)
                    target.parentFD = -1
                }
                errno = anchorErr != 0 ? anchorErr : EBADF
                return -1
            }
            let result = target.rawLeafName.withUnsafeBufferPointer { buf in
                unlinkat(parentFD, buf.baseAddress!, AT_REMOVEDIR)
            }
            let saved = errno
            close(parentFD)
            target.parentFD = -1
            errno = saved
            return result
        }

        if parent.parent == nil {
            let anchorErr = verifyTargetAnchored(node.target)
            guard anchorErr == 0 else {
                errno = anchorErr
                return -1
            }
            return node.rawName.withUnsafeBufferPointer { buf in
                unlinkat(node.target.rootFD, buf.baseAddress!, AT_REMOVEDIR)
            }
        }

        let parentFD = openRelativeDirectory(parent)
        guard parentFD >= 0 else { return -1 }
        let result = node.rawName.withUnsafeBufferPointer { buf in
            unlinkat(parentFD, buf.baseAddress!, AT_REMOVEDIR)
        }
        let saved = errno
        close(parentFD)
        errno = saved
        return result
    }

    private static func join(_ parent: String, _ child: String) -> String {
        parent.hasSuffix("/") ? parent + child : parent + "/" + child
    }

    private static func now() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }
}
