import Foundation
import Scanner

/// Layered duplicate detector — three passes:
///
///   1. Bucket by `allocatedSize`. Singletons + below-threshold + hardlink-secondaries +
///      (by default) APFS-clone candidates are dropped at this step.
///   2. Bucket survivors by `(size, firstBlockHash)` — a cheap discriminator against
///      most false positives from step 1.
///   3. Full-file SHA-256 on the remaining members; group by hash. Survivors are the
///      duplicate sets.
///
/// The detector is `Sendable` and stateless; the `findDuplicates(...)` API takes a
/// `URLResolver` closure so callers can map `NodeRef → URL` from a `ScanSession` without
/// the Cleanup package depending on app-layer code.
public struct DuplicateDetector: Sendable {
    public init() {}

    public typealias URLResolver = @Sendable (NodeRef) -> URL?

    /// Detect duplicates within the subtree rooted at `from` (or the whole snapshot when
    /// `nil` — the default, preserving prior behavior). Mirrors `LargeFileFinder.find(in:from:)`.
    public func findDuplicates(
        in snapshot: TreeSnapshot,
        from root: NodeRef? = nil,
        criteria: DupeCriteria = DupeCriteria(),
        urlForNode: URLResolver
    ) async -> DuplicateDetectionResult {
        let start = root ?? snapshot.rootRef
        guard start.isValid else { return DuplicateDetectionResult(sets: [], hashErrors: []) }
        // Normalize the exclude prefixes once. A candidate is excluded when its URL path is
        // equal to, or lives underneath, any exclude path. Comparing standardized path
        // strings with a trailing-separator boundary avoids "/foo" matching "/foobar".
        let excludePrefixes: [String] = criteria.excludePaths.map { url in
            var p = url.standardizedFileURL.path
            if !p.hasSuffix("/") { p += "/" }
            return p
        }
        func isExcluded(_ url: URL) -> Bool {
            guard !excludePrefixes.isEmpty else { return false }
            let path = url.standardizedFileURL.path
            for prefix in excludePrefixes {
                // Exact match (prefix without trailing slash) or descendant (path has prefix).
                if path + "/" == prefix || path.hasPrefix(prefix) { return true }
            }
            return false
        }

        // Pass 1: walk the scoped subtree; bucket by size.
        var bySize: [Int64: [NodeRef]] = [:]
        snapshot.walkNodes(from: start) { ref in
            let record = snapshot.record(at: ref)
            // Skip directories — duplicates are file-only.
            if NodeFlags.has(NodeFlags.isDirectory, in: record.flags) { return }
            if NodeFlags.has(NodeFlags.isSymlink, in: record.flags) { return }
            if NodeFlags.has(NodeFlags.isHardlinkSecondary, in: record.flags) { return }
            if !criteria.includeAPFSCloneCandidates,
               NodeFlags.has(NodeFlags.mayBeAPFSClone, in: record.flags) { return }
            if record.allocatedSize < criteria.minFileSize { return }
            // Honor excludePaths: skip any candidate under an excluded directory. Default
            // (empty excludePaths) is a no-op, so behavior is identical unless callers opt in.
            if !excludePrefixes.isEmpty, let url = urlForNode(ref), isExcluded(url) { return }
            bySize[record.allocatedSize, default: []].append(ref)
        }
        // Drop singletons.
        let sizeBuckets = bySize.filter { $0.value.count > 1 }

        var hashErrors: [HashFailure] = []

        // Pass 2: bucket by (size, firstBlockHash). Hashing is I/O-bound, so we run it across
        // a bounded 4-task window (one-in-one-out) per the Architecture.md concurrency design.
        // Determinism: we feed jobs in a stable order, collect (job, result) pairs, then sort
        // results back into that input order before bucketing — so the grouping is identical to
        // the previous serial implementation regardless of task-completion order.
        var prefixJobs: [HashJob] = []
        for (size, refs) in sizeBuckets {
            for ref in refs {
                guard let url = urlForNode(ref) else { continue }
                prefixJobs.append(HashJob(ref: ref, url: url, size: size))
            }
        }
        let prefixResults = await Self.runBoundedHash(
            jobs: prefixJobs,
            window: 4
        ) { job in
            try HashService.firstBlockHash(of: job.url, blockBytes: criteria.firstBlockHashBytes)
        }
        var byPrefix: [HashBucketKey: [NodeRef]] = [:]
        for outcome in prefixResults {
            switch outcome.result {
            case .success(let digest):
                byPrefix[HashBucketKey(size: outcome.job.size, digest: digest), default: []]
                    .append(outcome.job.ref)
            case .failure(let error):
                hashErrors.append(HashFailure(nodeRef: outcome.job.ref, url: outcome.job.url,
                                              stage: .firstBlock, error: error.message))
            }
        }
        let prefixBuckets = byPrefix.filter { $0.value.count > 1 }

        // Pass 3: full-file hash on the remaining, same bounded-window strategy.
        var fullJobs: [HashJob] = []
        for (key, refs) in prefixBuckets {
            for ref in refs {
                guard let url = urlForNode(ref) else { continue }
                fullJobs.append(HashJob(ref: ref, url: url, size: key.size))
            }
        }
        let fullResults = await Self.runBoundedHash(
            jobs: fullJobs,
            window: 4
        ) { job in
            try HashService.fullHash(of: job.url)
        }
        // Bucket by full digest. Insertion order follows `fullResults`, which is sorted back to
        // input order, preserving deterministic member ordering within each set.
        var byFull: [Data: (size: Int64, refs: [NodeRef])] = [:]
        for outcome in fullResults {
            switch outcome.result {
            case .success(let full):
                if byFull[full] == nil {
                    byFull[full] = (outcome.job.size, [outcome.job.ref])
                } else {
                    byFull[full]!.refs.append(outcome.job.ref)
                }
            case .failure(let error):
                hashErrors.append(HashFailure(nodeRef: outcome.job.ref, url: outcome.job.url,
                                              stage: .fullHash, error: error.message))
            }
        }

        let sets = byFull.values
            .filter { $0.refs.count > 1 }
            .map { bucket -> DuplicateSet in
                // Elect the original (members[0]) by name/mtime rather than walk order, so the
                // UI's "Original" badge lands on the un-suffixed source file deterministically.
                let infos = bucket.refs.map { ref -> DuplicateSet.MemberInfo in
                    let rec = snapshot.record(at: ref)
                    return DuplicateSet.MemberInfo(
                        ref: ref, name: snapshot.name(rec.nameRef), mtime: rec.mtime
                    )
                }
                return DuplicateSet(
                    members: DuplicateSet.orderOriginalFirst(infos),
                    allocatedSizeEach: bucket.size
                )
            }
            .sorted { $0.reclaimableBytes > $1.reclaimableBytes }

        return DuplicateDetectionResult(sets: sets, hashErrors: hashErrors)
    }

    /// One hashing unit of work.
    private struct HashJob: Sendable {
        let ref: NodeRef
        let url: URL
        let size: Int64
    }

    private struct HashOutcome: Sendable {
        let index: Int
        let job: HashJob
        let result: Result<Data, HashError>
    }

    /// Run `hash` over `jobs` with at most `window` tasks in flight (one-in-one-out), honoring
    /// cooperative cancellation. Returns outcomes sorted back into the original `jobs` order so
    /// downstream bucketing is deterministic regardless of completion order.
    private static func runBoundedHash(
        jobs: [HashJob],
        window: Int,
        hash: @escaping @Sendable (HashJob) throws -> Data
    ) async -> [(job: HashJob, result: Result<Data, HashError>)] {
        guard !jobs.isEmpty else { return [] }
        let bound = max(1, window)
        var collected: [HashOutcome] = []
        collected.reserveCapacity(jobs.count)

        await withTaskGroup(of: HashOutcome.self) { group in
            var nextIndex = 0
            // Prime the window.
            while nextIndex < jobs.count && nextIndex < bound {
                let i = nextIndex
                let job = jobs[i]
                group.addTask {
                    Self.hashOne(index: i, job: job, hash: hash)
                }
                nextIndex += 1
            }
            // One-in-one-out: each completed task admits the next pending job.
            while let outcome = await group.next() {
                collected.append(outcome)
                if Task.isCancelled { break }
                if nextIndex < jobs.count {
                    let i = nextIndex
                    let job = jobs[i]
                    group.addTask {
                        Self.hashOne(index: i, job: job, hash: hash)
                    }
                    nextIndex += 1
                }
            }
        }

        collected.sort { $0.index < $1.index }
        return collected.map { (job: $0.job, result: $0.result) }
    }

    private static func hashOne(
        index: Int,
        job: HashJob,
        hash: @escaping @Sendable (HashJob) throws -> Data
    ) -> HashOutcome {
        do {
            let digest = try hash(job)
            return HashOutcome(index: index, job: job, result: .success(digest))
        } catch {
            return HashOutcome(index: index, job: job, result: .failure(HashError(message: error.localizedDescription)))
        }
    }
}

public struct DuplicateDetectionResult: Sendable, Equatable {
    public let sets: [DuplicateSet]
    public let hashErrors: [HashFailure]

    public var totalReclaimableBytes: Int64 {
        sets.reduce(Int64(0)) { $0 + $1.reclaimableBytes }
    }
}

public struct HashFailure: Sendable, Equatable {
    public enum Stage: Sendable, Equatable { case firstBlock; case fullHash }
    public let nodeRef: NodeRef
    public let url: URL
    public let stage: Stage
    public let error: String
}

private struct HashBucketKey: Hashable {
    let size: Int64
    let digest: Data
}

/// A small `Error` wrapping a human-readable hashing failure message. Lets `Result`'s
/// failure channel carry a proper `Error` (String does not conform to `Error`) while still
/// surfacing the message string into `HashFailure.error`.
private struct HashError: Error, Sendable {
    let message: String
}
