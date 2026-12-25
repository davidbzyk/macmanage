import Foundation
import Darwin
import os

/// Production backend: deletes items permanently using a unified parallel work-stealing pool
/// built on `open(O_NOFOLLOW)` + `fdopendir`/`readdir` + `unlinkat` + bottom-up `rmdir`.
///
/// Compared to pathname-based `removefile(3)`:
/// - Avoids `lstat` per file by using `dirent.d_type` (falling back to `fstatat` only on `DT_UNKNOWN`).
/// - Avoids per-file full-path resolution by unlinking relative to each open directory FD.
/// - Dynamically work-steals across all subdirectories at any depth (fixing single-thread stalls
///   on skewed trees such as a project folder containing `node_modules/`), chunks giant flat
///   directories across workers, and runs multi-target batches in one shared pool.
/// - Never crosses mount points (`fstat` device check) and never follows symlinks (`O_NOFOLLOW`).
/// - Streams live entry-removal counts and per-target completion events as work proceeds.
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
    /// Default minimum interval between progress callbacks, in milliseconds.
    public static let defaultProgressIntervalMillis = 50

    /// The current user's home folder, which `refusal(forPath:home:)` protects.
    let home: String
    /// Number of worker threads used for parallel deletes.
    let workerCount: Int
    /// Throttle interval for progress callbacks, in milliseconds.
    let progressIntervalMillis: Int

    /// A backend that protects `home`, the current user's home folder unless a test passes one.
    public init(
        home: String = NSHomeDirectory(),
        workerCount: Int = LiveDeleteBackend.workers,
        progressIntervalMillis: Int = LiveDeleteBackend.defaultProgressIntervalMillis
    ) {
        self.home = Self.realPath(home) ?? home
        self.workerCount = max(1, workerCount)
        self.progressIntervalMillis = max(0, progressIntervalMillis)
    }

    /// Deletes `url` and everything under it, or refuses with the reason `refusal` gives.
    /// Symlinks are removed, never followed.
    public func trash(_ url: URL) -> TrashOutcome {
        trashBatch([url], onProgress: { _ in }, onItemFinished: { _, _ in })[0]
    }

    /// Deletes every URL in `urls` across one shared worker pool, reporting throttled progress
    /// updates and per-target completions as each target finishes. Returns outcomes in input order.
    public func trashBatch(
        _ urls: [URL],
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        guard !urls.isEmpty else { return [] }
        let runner = ParallelDeleteRunner(
            home: home,
            workerCount: workerCount,
            progressIntervalMillis: progressIntervalMillis,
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

/// Coordinates a batch of deletes across worker threads with dynamic directory work-stealing,
/// flat-directory chunking, mount-point isolation, and throttled progress reporting.
private final class ParallelDeleteRunner: @unchecked Sendable {
    /// One top-level target URL in the batch.
    private final class TargetState: @unchecked Sendable {
        let index: Int
        let url: URL
        let path: String
        let isFolder: Bool
        let rootDev: dev_t
        /// First non-ENOENT errno encountered inside this folder, guarded by `condition`.
        var firstError: Int32?

        init(index: Int, url: URL, path: String, isFolder: Bool, rootDev: dev_t) {
            self.index = index
            self.url = url
            self.path = path
            self.isFolder = isFolder
            self.rootDev = rootDev
        }
    }

    /// One directory in a target tree. Removed via `rmdir` as soon as `remainingWork` hits 0.
    private final class DirNode: @unchecked Sendable {
        let target: TargetState
        let path: String
        let parent: DirNode?
        /// Component name inside `parent`, used only for `ENAMETOOLONG` `openat` fallback.
        let name: String
        /// Unfinished child directories + unfinished unlink chunks, guarded by `condition`.
        var remainingWork: Int32 = 0
        /// Duplicated directory FD shared across parallel unlink chunks of a giant flat folder.
        var sharedFD: Int32 = -1
        /// Unfinished unlink chunks still using `sharedFD`, guarded by `condition`.
        var remainingChunks: Int32 = 0

        init(target: TargetState, path: String, parent: DirNode?, name: String) {
            self.target = target
            self.path = path
            self.parent = parent
            self.name = name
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
        case fileTarget(TargetState)
        case directory(DirNode)
        case unlinkChunk(node: DirNode, buffer: ChunkBuffer, range: Range<Int>)
    }

    private let home: String
    private let workerCount: Int
    private let progressIntervalNanos: UInt64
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
    /// Directories and top-level file targets; LIFO for cache locality and bounded memory.
    private var dirQueue: [WorkItem] = []
    /// Total items queued or currently being processed by workers. Zero means the batch is done.
    private var pending = 0
    /// Number of currently open `sharedFD`s across giant flat directories (capped at `workerCount`).
    private var activeSharedFDs = 0

    init(
        home: String,
        workerCount: Int,
        progressIntervalMillis: Int,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) {
        self.home = home
        self.workerCount = workerCount
        self.progressIntervalNanos = UInt64(progressIntervalMillis) * 1_000_000
        self.onProgress = onProgress
        self.onItemFinished = onItemFinished
    }

    func run(_ urls: [URL]) -> [TrashOutcome] {
        totalTargets = urls.count
        outcomes = Array(repeating: nil, count: urls.count)
        lastProgressNanos = Self.now()

        var initialWork: [WorkItem] = []
        initialWork.reserveCapacity(urls.count)
        var hasDirectory = false

        for (index, url) in urls.enumerated() {
            let path = url.standardizedFileURL.path
            // Check the real location too, so a symlinked parent cannot slip a protected folder past.
            let real = LiveDeleteBackend.realPath(url.deletingLastPathComponent().path)
                .map { Self.join($0, url.lastPathComponent) }
            if let reason = LiveDeleteBackend.refusal(forPath: path, home: home)
                ?? real.flatMap({ LiveDeleteBackend.refusal(forPath: $0, home: home) })
            {
                let outcome = TrashOutcome(
                    originalURL: url,
                    result: .failure(reason: .refused, localizedDescription: reason)
                )
                outcomes[index] = outcome
                completedTargets += 1
                onItemFinished(index, outcome)
                continue
            }

            var info = stat()
            guard lstat(path, &info) == 0 else {
                let outcome = LiveDeleteBackend.failure(url, errno, isFolder: false)
                outcomes[index] = outcome
                completedTargets += 1
                onItemFinished(index, outcome)
                continue
            }

            let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
            let target = TargetState(
                index: index,
                url: url,
                path: path,
                isFolder: isFolder,
                rootDev: info.st_dev
            )
            if isFolder {
                hasDirectory = true
                let rootNode = DirNode(target: target, path: path, parent: nil, name: "")
                initialWork.append(.directory(rootNode))
            } else {
                initialWork.append(.fileTarget(target))
            }
        }

        if completedTargets > 0 {
            emitProgress(TrashProgressUpdate(
                entriesRemoved: entriesRemoved,
                completedTargets: completedTargets,
                totalTargets: totalTargets,
                currentPath: urls[min(completedTargets - 1, urls.count - 1)].path
            ))
        }

        if initialWork.isEmpty {
            return finalizedOutcomes(for: urls)
        }

        // Fast path: a handful of standalone files (no folders) needs no worker threads.
        if !hasDirectory && initialWork.count <= 4 {
            for item in initialWork {
                if case .fileTarget(let target) = item {
                    deleteStandaloneFileInline(target)
                }
            }
            return finalizedOutcomes(for: urls)
        }

        // Push in reverse so the LIFO stack starts from the first selected target and completes
        // targets roughly in display order while still saturating every worker.
        dirQueue = initialWork.reversed()
        pending = dirQueue.count

        let threadCount = hasDirectory ? workerCount : min(workerCount, dirQueue.count)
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

        return finalizedOutcomes(for: urls)
    }

    // MARK: - Inline Fast Path

    private func deleteStandaloneFileInline(_ target: TargetState) {
        let outcome: TrashOutcome
        if unlink(target.path) == 0 {
            entriesRemoved += 1
            outcome = TrashOutcome(originalURL: target.url, result: .success)
        } else {
            outcome = LiveDeleteBackend.failure(target.url, errno, isFolder: false)
        }
        outcomes[target.index] = outcome
        completedTargets += 1
        onItemFinished(target.index, outcome)
        emitProgress(TrashProgressUpdate(
            entriesRemoved: entriesRemoved,
            completedTargets: completedTargets,
            totalTargets: totalTargets,
            currentPath: target.path
        ))
    }

    // MARK: - Worker Pool

    private func workerLoop() {
        var nameBuf: [CChar] = []
        nameBuf.reserveCapacity(16_384)
        var nameOffsets: [Int] = []
        nameOffsets.reserveCapacity(512)

        while let item = nextWorkItem() {
            switch item {
            case .fileTarget(let target):
                processFileTarget(target)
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
        while chunkQueue.isEmpty && dirQueue.isEmpty && pending > 0 {
            condition.wait()
        }
        if let chunk = chunkQueue.popLast() { return chunk }
        return dirQueue.popLast()
    }

    private func processFileTarget(_ target: TargetState) {
        let succeeded = unlink(target.path) == 0
        let outcome: TrashOutcome = succeeded
            ? TrashOutcome(originalURL: target.url, result: .success)
            : LiveDeleteBackend.failure(target.url, errno, isFolder: false)

        let update: TrashProgressUpdate?
        condition.lock()
        outcomes[target.index] = outcome
        completedTargets += 1
        if succeeded { entriesRemoved += 1 }
        update = makeProgressUpdateLocked(currentPath: target.path, force: completedTargets == totalTargets)
        pending -= 1
        if pending == 0 { condition.broadcast() }
        condition.unlock()

        onItemFinished(target.index, outcome)
        if let update { emitProgress(update) }
    }

    private func processDirectory(
        _ node: DirNode,
        nameBuf: inout [CChar],
        nameOffsets: inout [Int]
    ) {
        nameBuf.removeAll(keepingCapacity: true)
        nameOffsets.removeAll(keepingCapacity: true)

        var fd = open(node.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENAMETOOLONG {
            fd = Self.openLongPathDirectory(node)
        }
        guard fd >= 0 else {
            recordSubError(errno, on: node.target)
            finishDirectory(node)
            completePendingItem()
            return
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let code = errno
            close(fd)
            recordSubError(code, on: node.target)
            finishDirectory(node)
            completePendingItem()
            return
        }

        // Never cross mount points (matches removefile without REMOVEFILE_CROSS_MOUNT).
        guard st.st_dev == node.target.rootDev else {
            close(fd)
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
        while let ent = readdir(dir) {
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
                        let name = String(cString: cstr)
                        childNodes.append(DirNode(
                            target: node.target,
                            path: Self.join(node.path, name),
                            parent: node,
                            name: name
                        ))
                    } else {
                        nameOffsets.append(nameBuf.count)
                        nameBuf.append(contentsOf: UnsafeBufferPointer(start: cstr, count: namlen + 1))
                    }
                }
            }
        }

        // Giant flat directory: if an FD slot is free, dup(fd) and hand chunks to the worker pool.
        if nameOffsets.count > LiveDeleteBackend.flatDirChunkThreshold && workerCount > 1 {
            if let dupFD = tryReserveSharedFD(from: fd) {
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
        var localFirstError: Int32?
        nameBuf.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for offset in nameOffsets {
                if unlinkat(fd, base + offset, 0) == 0 {
                    localRemoved += 1
                    if localRemoved >= 256 {
                        flushProgress(removed: localRemoved, error: localFirstError, target: node.target, currentPath: node.path)
                        localRemoved = 0
                        localFirstError = nil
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

        if localRemoved > 0 || localFirstError != nil {
            flushProgress(removed: localRemoved, error: localFirstError, target: node.target, currentPath: node.path)
        }

        if childNodes.isEmpty {
            finishDirectory(node)
            completePendingItem()
        } else {
            condition.lock()
            node.remainingWork = Int32(childNodes.count)
            for child in childNodes { dirQueue.append(.directory(child)) }
            pending += childNodes.count - 1
            for _ in 0..<min(childNodes.count, workerCount) { condition.signal() }
            condition.unlock()
        }
    }

    private func processUnlinkChunk(node: DirNode, buffer: ChunkBuffer, range: Range<Int>) {
        let fd = node.sharedFD
        var localRemoved = 0
        var localFirstError: Int32?
        buffer.names.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in range {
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

        // Close sharedFD BEFORE decrementing remainingWork so the FD is guaranteed closed before rmdir.
        var fdToClose: Int32 = -1
        let update: TrashProgressUpdate?
        condition.lock()
        if let err = localFirstError, node.target.firstError == nil {
            node.target.firstError = err
        }
        entriesRemoved += localRemoved
        update = makeProgressUpdateLocked(currentPath: node.path, force: false)
        node.remainingChunks -= 1
        if node.remainingChunks == 0 {
            fdToClose = node.sharedFD
            node.sharedFD = -1
            activeSharedFDs -= 1
        }
        condition.unlock()

        if let update { emitProgress(update) }
        if fdToClose >= 0 { close(fdToClose) }

        condition.lock()
        node.remainingWork -= 1
        let nodeReady = (node.remainingWork == 0)
        condition.unlock()

        if nodeReady {
            finishDirectory(node)
        }
        completePendingItem()
    }

    /// Removes `startNode` and bubbles up any ancestors whose last remaining child just completed.
    private func finishDirectory(_ startNode: DirNode) {
        var current: DirNode? = startNode
        while let cur = current {
            let removed = Self.removeEmptyDirectory(cur) == 0
            let err: Int32? = removed ? nil : errno

            if cur.parent == nil {
                // Top-level target folder is done.
                let outcome: TrashOutcome
                let update: TrashProgressUpdate
                condition.lock()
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
                condition.unlock()

                onItemFinished(cur.target.index, outcome)
                emitProgress(update)
                break
            } else {
                let parent = cur.parent!
                let parentReady: Bool
                let update: TrashProgressUpdate?
                condition.lock()
                if removed {
                    entriesRemoved += 1
                } else if let err, err != ENOENT, cur.target.firstError == nil {
                    cur.target.firstError = err
                }
                parent.remainingWork -= 1
                parentReady = (parent.remainingWork == 0)
                update = makeProgressUpdateLocked(currentPath: cur.path, force: false)
                condition.unlock()

                if let update { emitProgress(update) }
                current = parentReady ? parent : nil
            }
        }
    }

    // MARK: - Shared Helpers

    private func tryReserveSharedFD(from fd: Int32) -> Int32? {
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
            let advances = !state.emittedAny
                || update.entriesRemoved > state.entries
                || update.completedTargets > state.completed
            guard advances else { return }
            let monotonic = TrashProgressUpdate(
                entriesRemoved: max(update.entriesRemoved, state.entries),
                completedTargets: max(update.completedTargets, state.completed),
                totalTargets: update.totalTargets,
                currentPath: update.currentPath
            )
            state.entries = monotonic.entriesRemoved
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

    /// Opens `node` component-by-component via `openat` from its target root when `node.path`
    /// exceeds `PATH_MAX`. Thread-safe (unlike `chdir`).
    private static func openLongPathDirectory(_ node: DirNode) -> Int32 {
        var components: [String] = []
        var cursor = node
        while let parent = cursor.parent {
            components.append(cursor.name)
            cursor = parent
        }
        var fd = open(cursor.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        for component in components.reversed() {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let saved = errno
            close(fd)
            guard next >= 0 else {
                errno = saved
                return -1
            }
            fd = next
        }
        return fd
    }

    /// Removes an empty directory, falling back to `openat` + `unlinkat(AT_REMOVEDIR)` for paths
    /// longer than `PATH_MAX`.
    private static func removeEmptyDirectory(_ node: DirNode) -> Int32 {
        if rmdir(node.path) == 0 { return 0 }
        guard errno == ENAMETOOLONG, let parent = node.parent else { return -1 }
        let pfd = openLongPathDirectory(parent)
        guard pfd >= 0 else { return -1 }
        let result = unlinkat(pfd, node.name, AT_REMOVEDIR)
        let saved = errno
        close(pfd)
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
