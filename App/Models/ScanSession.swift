import Foundation
import SwiftUI
import Scanner

/// One active scan: its snapshot, drill-down root, selection, and what was deleted from it.
/// Deletes are permanent, so there is no undo stack.
@MainActor
@Observable
public final class ScanSession {
    /// One deduplicated top-level target inside an in-flight delete batch.
    private struct ActiveTarget {
        let ref: NodeRef
        let coveredRefs: [NodeRef]
        let url: URL
        let standardizedPath: String
        let name: String
        let allocatedSize: Int64
        var estimatedEntries: Int = 0
        var hasUnreadable: Bool = false
        var isCompleted: Bool = false
        var succeeded: Bool = false
    }

    /// One in-flight delete batch tracked inside `activeDeletes`.
    private struct ActiveDelete {
        var targets: [ActiveTarget]
        var isEstimating: Bool
        var entriesRemoved: Int = 0
        var hasEntryProgress: Bool = true
        var currentPath: String
        let startedAt: Date
        var updatedAt: Date
    }

    /// The finished scan's snapshot, set once when `ScanEngine` sends `.finished` (or from
    /// scan history). The visualizations observe this for their layout source.
    public var snapshot: TreeSnapshot?

    /// Drill-down state owned by this session. Reset to `snapshot.rootRef` whenever a fresh
    /// snapshot lands at the scan-root level; preserved across mid-scan snapshot replacements.
    public var currentRoot: NodeRef = .invalid

    /// Selection — `NodeRef?`. Shared by all visualizations through the
    /// `(snapshot, currentRoot, selection)` triple.
    public var selection: NodeRef?

    /// Nodes deleted this session. The views dim and strike them through until the next
    /// rescan drops them from the snapshot.
    public var trashedRefs: Set<NodeRef> = []

    /// Result of the most recent delete, surfaced as a toast in the UI.
    public var lastTrashSummary: TrashSummary?

    /// Cached target-level aggregates across `activeDeletes`, recomputed only when target
    /// membership or estimation changes and updated in O(1) on `.itemFinished` whenever active
    /// batches have no shadowed/duplicate target paths.
    private struct TargetTotals {
        var totalTargets: Int
        var completedTargets: Int
        var estimatedEntries: Int
        var unreadableTargetCount: Int
        var hasEstimating: Bool
        var totalBytes: Int64
        var freedBytes: Int64
        var singleTargetName: String?
        let earliestStart: Date
        /// True when multiple active batches contain overlapping/duplicate target paths and
        /// require full recomputation instead of O(1) incremental completion updates.
        var hasCrossBatchOverlap: Bool

        var hasUnreadable: Bool { hasEstimating || unreadableTargetCount > 0 }
    }

    /// Active delete batches keyed by operation ID so overlapping deletes compose cleanly.
    private var activeDeletes: [UUID: ActiveDelete] = [:]

    /// Cached target-level summary derived from `activeDeletes`.
    @ObservationIgnored
    private var cachedTargetTotals: TargetTotals?

    /// Combined live progress across all in-flight deletes, or `nil` when idle.
    public private(set) var deleteProgress: DeleteProgress?

    /// How many top-level items the delete(s) in flight cover, or 0 when none is running.
    public var deletingCount: Int {
        deleteProgress?.totalTargets ?? 0
    }

    /// The service that deletes; tests pass one with an in-memory backend.
    public let trashService: TrashService

    /// A session deleting through `trashService`.
    public init(trashService: TrashService = TrashService()) {
        self.trashService = trashService
    }

    /// Delete the items behind `refs` for good, streaming live progress into `deleteProgress`,
    /// marking each ref as it finishes so the views dim them incrementally, and setting the
    /// summary toast. There is no undo: nothing goes to the Trash.
    public func trash(_ refs: [NodeRef]) async {
        guard let snapshot else { return }
        let snapshotGeneration = snapshot.generation

        // Deduplicate exact duplicates and resolve URLs before checking ancestry overlap.
        struct Candidate {
            let ref: NodeRef
            let url: URL
            let standardizedPath: String
            let name: String
            let allocatedSize: Int64
        }
        var seenRefs: Set<NodeRef> = []
        var candidates: [Candidate] = []
        candidates.reserveCapacity(refs.count)
        for ref in refs {
            guard seenRefs.insert(ref).inserted,
                  let url = Self.url(for: ref, in: snapshot) else { continue }
            let record = snapshot.record(at: ref)
            candidates.append(Candidate(
                ref: ref,
                url: url,
                standardizedPath: url.standardizedFileURL.path,
                name: snapshot.name(record.nameRef),
                allocatedSize: record.allocatedSize
            ))
        }
        guard !candidates.isEmpty else { return }

        // Within this batch, drop any ref covered by a selected ancestor so we neither delete
        // the same subtree twice nor double-count its entries or bytes.
        let candidateSet = Set(candidates.map(\.ref))
        var coveredByAncestor: [NodeRef: [NodeRef]] = [:]
        var nonOverlapping: [Candidate] = []
        nonOverlapping.reserveCapacity(candidates.count)
        for candidate in candidates {
            if let topAncestor = Self.outermostAncestor(of: candidate.ref, in: candidateSet, snapshot: snapshot) {
                coveredByAncestor[topAncestor, default: []].append(candidate.ref)
            } else {
                nonOverlapping.append(candidate)
            }
        }

        // Skip any target that overlaps an in-flight delete in either direction (same path,
        // descendant of an active target, or ancestor of an active target) so concurrent batches
        // cannot race on the same subtree.
        var inFlightExact: Set<String> = []
        var inFlightAncestors: Set<String> = []
        for op in activeDeletes.values {
            for target in op.targets where !target.isCompleted {
                inFlightExact.insert(target.standardizedPath)
                for ancestor in Self.properAncestors(of: target.standardizedPath) {
                    inFlightAncestors.insert(ancestor)
                }
            }
        }
        let targets: [ActiveTarget] = nonOverlapping.compactMap { candidate in
            let overlapsInFlight = inFlightExact.contains(candidate.standardizedPath)
                || inFlightAncestors.contains(candidate.standardizedPath)
                || Self.properAncestors(of: candidate.standardizedPath).contains { inFlightExact.contains($0) }
            guard !overlapsInFlight else { return nil }
            let covered = [candidate.ref] + (coveredByAncestor[candidate.ref] ?? [])
            return ActiveTarget(
                ref: candidate.ref,
                coveredRefs: covered,
                url: candidate.url,
                standardizedPath: candidate.standardizedPath,
                name: candidate.name,
                allocatedSize: candidate.allocatedSize
            )
        }
        guard !targets.isEmpty else { return }

        let opID = UUID()
        let startedAt = Date()

        // Publish the progress HUD immediately before estimating subtrees off the main actor.
        activeDeletes[opID] = ActiveDelete(
            targets: targets,
            isEstimating: true,
            currentPath: targets[0].url.path,
            startedAt: startedAt,
            updatedAt: startedAt
        )
        recomputeTargetTotalsAndProgress()
        defer {
            activeDeletes.removeValue(forKey: opID)
            recomputeTargetTotalsAndProgress()
        }

        let targetRefs = targets.map(\.ref)
        let estimates: [SubtreeEntryEstimate] = await Task.detached(priority: .userInitiated) {
            targetRefs.map { snapshot.estimatedEntries(under: $0) }
        }.value

        if Task.isCancelled { return }

        if var active = activeDeletes[opID] {
            for (index, estimate) in estimates.enumerated() where index < active.targets.count {
                active.targets[index].estimatedEntries = estimate.entryCount
                active.targets[index].hasUnreadable = estimate.hasUnreadable
            }
            active.isEstimating = false
            active.updatedAt = Date()
            activeDeletes[opID] = active
            recomputeTargetTotalsAndProgress()
        }

        var outcomes: [TrashOutcome] = []
        var didFinish = false
        var freedBytes: Int64 = 0

        for await event in trashService.trashStream(targets.map(\.url)) {
            switch event {
            case .progress(let update):
                if var active = activeDeletes[opID] {
                    if let removed = update.entriesRemoved {
                        active.entriesRemoved = max(active.entriesRemoved, removed)
                    } else {
                        active.hasEntryProgress = false
                    }
                    active.currentPath = update.currentPath
                    active.updatedAt = Date()
                    activeDeletes[opID] = active
                    refreshDynamicProgress()
                }
            case .itemFinished(let index, let outcome):
                guard index >= 0 && index < targets.count else { continue }
                let target = targets[index]
                if var active = activeDeletes[opID], index < active.targets.count {
                    let previous = active.targets[index]
                    var droppedEstimate = 0
                    var droppedUnreadable = false
                    active.targets[index].isCompleted = true
                    active.targets[index].succeeded = outcome.isSuccess
                    if !outcome.isSuccess,
                       case .failure(let reason, _) = outcome.result,
                       reason == .refused || reason == .noSuchFile
                    {
                        // Zero entries were deleted for an immediately refused/missing target, so
                        // drop its entries from the remaining estimate.
                        droppedEstimate = previous.estimatedEntries
                        droppedUnreadable = previous.hasUnreadable
                        active.targets[index].estimatedEntries = 0
                        active.targets[index].hasUnreadable = false
                    }
                    active.updatedAt = Date()
                    activeDeletes[opID] = active

                    if var totals = cachedTargetTotals, !totals.hasCrossBatchOverlap {
                        if !previous.isCompleted {
                            totals.completedTargets += 1
                        }
                        if outcome.isSuccess && !previous.succeeded {
                            totals.freedBytes += previous.allocatedSize
                        }
                        if droppedEstimate > 0 {
                            totals.estimatedEntries = max(0, totals.estimatedEntries - droppedEstimate)
                        }
                        if droppedUnreadable {
                            totals.unreadableTargetCount = max(0, totals.unreadableTargetCount - 1)
                        }
                        cachedTargetTotals = totals
                        refreshDynamicProgress()
                    } else {
                        recomputeTargetTotalsAndProgress()
                    }
                }
                if outcome.isSuccess {
                    if self.snapshot?.generation == snapshotGeneration {
                        for coveredRef in target.coveredRefs {
                            trashedRefs.insert(coveredRef)
                        }
                    }
                    freedBytes += target.allocatedSize
                }
            case .finished(let finalOutcomes):
                outcomes = finalOutcomes
                didFinish = true
            }
        }

        // If the consuming task was cancelled before `.finished`, avoid publishing a bogus 0/0 summary.
        guard didFinish else { return }

        let failures = outcomes.filter { !$0.isSuccess }
        let elapsed = Date().timeIntervalSince(startedAt)
        lastTrashSummary = TrashSummary(
            successCount: outcomes.count - failures.count,
            failureCount: failures.count,
            firstFailureReason: failures.first?.failureReason,
            freedBytes: freedBytes,
            elapsedSeconds: elapsed
        )
    }

    /// Recomputes `cachedTargetTotals` in O(N log N) using UTF-8 trailing-slash path ordering
    /// (zero quadratic scans) and updates `deleteProgress`. Called only when target membership,
    /// estimation, or completion changes.
    private func recomputeTargetTotalsAndProgress() {
        guard !activeDeletes.isEmpty else {
            cachedTargetTotals = nil
            deleteProgress = nil
            return
        }

        let ops = activeDeletes.values
        var uniqueByPath: [String: ActiveTarget] = [:]
        var hasCrossBatchOverlap = false
        for op in ops {
            for target in op.targets {
                if let existing = uniqueByPath[target.standardizedPath] {
                    hasCrossBatchOverlap = true
                    if existing.isCompleted && (!target.isCompleted || (!existing.succeeded && target.succeeded)) {
                        uniqueByPath[target.standardizedPath] = target
                    }
                } else {
                    uniqueByPath[target.standardizedPath] = target
                }
            }
        }

        // With trailing-slash keys sorted in raw UTF-8 byte order, all descendants of any path
        // form one contiguous block immediately after it, enabling single-pass ancestry folding.
        let keyed = uniqueByPath.values
            .map { (key: Self.pathPrefixKey($0.standardizedPath), target: $0) }
            .sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }

        var totalTargets = 0
        var completedTargets = 0
        var estimatedEntries = 0
        var unreadableTargetCount = 0
        let hasEstimating = ops.contains { $0.isEstimating }
        var totalBytes: Int64 = 0
        var freedBytes: Int64 = 0
        var singleTargetName: String?

        var currentTop: (key: String, target: ActiveTarget)?
        var currentDescendantBytes: Int64 = 0
        var lastSucceededDescendantKey: String?

        func finalizeCurrentTop() {
            guard let top = currentTop?.target else { return }
            totalTargets += 1
            if top.isCompleted { completedTargets += 1 }
            estimatedEntries += top.estimatedEntries
            if top.hasUnreadable { unreadableTargetCount += 1 }
            totalBytes += top.allocatedSize
            if top.succeeded {
                freedBytes += top.allocatedSize
            } else {
                freedBytes += min(top.allocatedSize, currentDescendantBytes)
            }
            singleTargetName = (totalTargets == 1) ? top.name : nil
        }

        for entry in keyed {
            if let top = currentTop, entry.key.utf8.starts(with: top.key.utf8) {
                hasCrossBatchOverlap = true
                if !top.target.succeeded && entry.target.succeeded {
                    if let prevKey = lastSucceededDescendantKey,
                       entry.key.utf8.starts(with: prevKey.utf8)
                    {
                        continue
                    }
                    currentDescendantBytes += entry.target.allocatedSize
                    lastSucceededDescendantKey = entry.key
                }
            } else {
                finalizeCurrentTop()
                currentTop = entry
                currentDescendantBytes = 0
                lastSucceededDescendantKey = nil
            }
        }
        finalizeCurrentTop()

        let earliestStart = ops.map(\.startedAt).min() ?? Date()
        cachedTargetTotals = TargetTotals(
            totalTargets: totalTargets,
            completedTargets: completedTargets,
            estimatedEntries: estimatedEntries,
            unreadableTargetCount: unreadableTargetCount,
            hasEstimating: hasEstimating,
            totalBytes: totalBytes,
            freedBytes: freedBytes,
            singleTargetName: singleTargetName,
            earliestStart: earliestStart,
            hasCrossBatchOverlap: hasCrossBatchOverlap
        )
        refreshDynamicProgress()
    }

    /// Updates `deleteProgress` from `cachedTargetTotals` and per-batch live counters in
    /// O(active batch count) — used on high-frequency `.progress` events without touching targets.
    private func refreshDynamicProgress() {
        guard let totals = cachedTargetTotals, !activeDeletes.isEmpty else {
            deleteProgress = nil
            return
        }
        var entriesRemoved = 0
        var hasEntryProgress = true
        var latestPath = ""
        var latestUpdated = totals.earliestStart
        var sawOp = false
        for op in activeDeletes.values {
            entriesRemoved += op.entriesRemoved
            if !op.hasEntryProgress { hasEntryProgress = false }
            if !sawOp || op.updatedAt >= latestUpdated {
                latestUpdated = op.updatedAt
                latestPath = op.currentPath
                sawOp = true
            }
        }
        deleteProgress = DeleteProgress(
            totalTargets: totals.totalTargets,
            completedTargets: totals.completedTargets,
            estimatedEntries: totals.estimatedEntries,
            entriesRemoved: entriesRemoved,
            hasUnreadable: totals.hasUnreadable,
            hasEntryProgress: hasEntryProgress,
            totalBytes: totals.totalBytes,
            freedBytes: totals.freedBytes,
            singleTargetName: totals.singleTargetName,
            currentPath: latestPath,
            startedAt: totals.earliestStart,
            updatedAt: latestUpdated
        )
    }

    /// Returns the outermost ancestor of `ref` present in `candidates`, or `nil` if none exists.
    private nonisolated static func outermostAncestor(
        of ref: NodeRef,
        in candidates: Set<NodeRef>,
        snapshot: TreeSnapshot
    ) -> NodeRef? {
        var found: NodeRef?
        var cursor = snapshot.record(at: ref).parentRef
        while cursor.isValid {
            if candidates.contains(cursor) {
                found = cursor
            }
            cursor = snapshot.record(at: cursor).parentRef
        }
        return found
    }

    /// Returns all proper ancestor paths of an absolute standardized path (`"/a/b/c"` -> `["/a/b", "/a", "/"]`).
    private nonisolated static func properAncestors(of path: String) -> [String] {
        guard path.hasPrefix("/"), path != "/" else { return [] }
        var result: [String] = []
        var end = path.endIndex
        if path.hasSuffix("/") {
            end = path.index(before: end)
        }
        while let slash = path[..<end].lastIndex(of: "/") {
            if slash == path.startIndex {
                result.append("/")
                break
            }
            result.append(String(path[..<slash]))
            end = slash
        }
        return result
    }

    /// Trailing-slash canonical prefix key so descendant checks are exact byte-prefix matches.
    private nonisolated static func pathPrefixKey(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }

    /// The shared single selection for a multi-row list selection: the one row when exactly one
    /// is selected, otherwise nil (nothing, or several, has no single item to inspect).
    nonisolated public static func sharedSelection(for refs: Set<NodeRef>) -> NodeRef? {
        refs.count == 1 ? refs.first : nil
    }

    /// The refs that can be deleted: those with a real path (an aggregate never has one) and
    /// not in `trashed`, the rows already deleted this session.
    nonisolated public static func trashable(
        _ refs: some Sequence<NodeRef>, in snapshot: TreeSnapshot, excluding trashed: Set<NodeRef> = []
    ) -> [NodeRef] {
        refs.filter { !trashed.contains($0) && url(for: $0, in: snapshot) != nil }
    }

    /// What Delete removes in the list: the selected rows among `shown`, in that order, that
    /// `trashable` keeps. A pick made in another view can name a row the list does not show.
    nonisolated public static func listTrashTargets(
        selected: Set<NodeRef>, shown: [NodeRef], in snapshot: TreeSnapshot, excluding trashed: Set<NodeRef>
    ) -> [NodeRef] {
        trashable(shown.filter(selected.contains), in: snapshot, excluding: trashed)
    }

    /// The folder Return or a double-click opens: the chosen row when it is the only one and a
    /// folder. Several rows open nothing, as a set has no first row.
    nonisolated public static func drillTarget(for refs: Set<NodeRef>, in snapshot: TreeSnapshot) -> NodeRef? {
        guard let ref = sharedSelection(for: refs) else { return nil }
        return NodeFlags.has(NodeFlags.isDirectory, in: snapshot.record(at: ref).flags) ? ref : nil
    }

    /// The file URL for `ref`, rebuilt from its parent chain, or nil when it has no path (an
    /// aggregate, or a chain that misses the root). Delete and reveal both resolve through it.
    nonisolated public static func url(for ref: NodeRef, in snapshot: TreeSnapshot) -> URL? {
        guard ref.isValid else { return nil }
        if NodeFlags.has(NodeFlags.isAggregate, in: snapshot.record(at: ref).flags) { return nil }
        var components: [String] = []
        var cursor = ref
        while cursor.isValid {
            let record = snapshot.record(at: cursor)
            components.append(snapshot.name(record.nameRef))
            cursor = record.parentRef
        }
        // components is leaf-first; reverse to root-first. The first component is the scan
        // root's *display* name (e.g. "Downloads"), which is NOT the absolute path. The
        // absolute path lives on `snapshot.rootPath`.
        components.reverse()
        guard !components.isEmpty else { return nil }
        let descendants = components.dropFirst() // path components below the root

        // Anchor on the absolute scan-root path so non-"/" roots reconstruct correctly. When
        // `rootPath` is unset (empty), fall back to the legacy behavior of treating the root
        // component's name as the path — preserves snapshots built directly in tests.
        var url: URL
        if !snapshot.rootPath.isEmpty {
            url = URL(fileURLWithPath: snapshot.rootPath)
        } else {
            guard let first = components.first else { return nil }
            url = URL(fileURLWithPath: first)
        }
        for component in descendants {
            url.appendPathComponent(component)
        }
        return url
    }
}

/// Live progress snapshot across all delete operations currently running in `ScanSession`.
public struct DeleteProgress: Sendable, Equatable {
    /// Total top-level items requested across active deletes.
    public let totalTargets: Int
    /// Top-level items finished so far (whether succeeded or failed).
    public let completedTargets: Int
    /// Estimated total filesystem entries (files + folders) from the scan snapshot.
    public let estimatedEntries: Int
    /// Filesystem entries removed so far (meaningful when `hasEntryProgress` is true).
    public let entriesRemoved: Int
    /// True when any scanned folder in the active targets was unreadable or estimation is still
    /// running, making the true entry count on disk unknown.
    public let hasUnreadable: Bool
    /// True when the active backend(s) report per-entry deletion counts; false for simple
    /// target-only fallback backends.
    public let hasEntryProgress: Bool
    /// Total allocated bytes of active targets from the scan snapshot.
    public let totalBytes: Int64
    /// Allocated bytes of targets that have already finished deleting cleanly.
    public let freedBytes: Int64
    /// Display name when deleting a single top-level item; nil for multi-item batches.
    public let singleTargetName: String?
    /// Most recent path processed by the delete backend.
    public let currentPath: String
    /// Start timestamp of the earliest active delete.
    public let startedAt: Date
    /// Timestamp of the latest progress update.
    public let updatedAt: Date

    public init(
        totalTargets: Int,
        completedTargets: Int,
        estimatedEntries: Int,
        entriesRemoved: Int,
        hasUnreadable: Bool,
        hasEntryProgress: Bool = true,
        totalBytes: Int64,
        freedBytes: Int64,
        singleTargetName: String?,
        currentPath: String,
        startedAt: Date,
        updatedAt: Date
    ) {
        self.totalTargets = totalTargets
        self.completedTargets = completedTargets
        self.estimatedEntries = estimatedEntries
        self.entriesRemoved = entriesRemoved
        self.hasUnreadable = hasUnreadable
        self.hasEntryProgress = hasEntryProgress
        self.totalBytes = totalBytes
        self.freedBytes = freedBytes
        self.singleTargetName = singleTargetName
        self.currentPath = currentPath
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    /// Determinate completion fraction in `0.0...1.0`, or `nil` when progress is indeterminate
    /// (unreadable folder in estimate, unknown estimate, or disk held more entries than scanned).
    public var fraction: Double? {
        if !hasEntryProgress {
            guard totalTargets > 1 else { return nil }
            if completedTargets >= totalTargets { return 1.0 }
            let raw = Double(completedTargets) / Double(totalTargets)
            return min(max(raw, 0.0), 0.99)
        }
        guard !hasUnreadable, estimatedEntries > 0 else { return nil }
        if totalTargets > 0 && completedTargets >= totalTargets { return 1.0 }
        guard entriesRemoved <= estimatedEntries else { return nil }
        let raw = Double(entriesRemoved) / Double(estimatedEntries)
        // Cap at 0.99 while targets are still finishing so the bar does not stall at 100%.
        return min(max(raw, 0.0), 0.99)
    }

    /// Whole percentage `0...100` matching `fraction`, or `nil` when indeterminate.
    public var percent: Int? {
        fraction.map { Int(($0 * 100.0).rounded(.down)) }
    }

    /// Average entries removed per second once enough time has elapsed for a stable reading.
    public var itemsPerSecond: Int? {
        guard hasEntryProgress else { return nil }
        let elapsed = updatedAt.timeIntervalSince(startedAt)
        guard elapsed >= 0.25, entriesRemoved > 0 else { return nil }
        let rate = Int((Double(entriesRemoved) / elapsed).rounded())
        return rate > 0 ? rate : nil
    }

    /// `currentPath` shortened relative to `rootPath` when inside it.
    public func displayPath(relativeTo rootPath: String) -> String {
        guard !currentPath.isEmpty else { return "" }
        guard !rootPath.isEmpty, rootPath != "/" else { return currentPath }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if currentPath.hasPrefix(prefix) {
            return String(currentPath.dropFirst(prefix.count))
        }
        return currentPath
    }
}

/// Summary surfaced as a toast at the bottom of the window after a delete.
public struct TrashSummary: Sendable, Equatable {
    /// Items deleted.
    public let successCount: Int
    /// Items not deleted, or only partly.
    public let failureCount: Int
    /// Why the first failed item failed, or nil when none did.
    public let firstFailureReason: TrashFailureReason?
    /// Allocated bytes freed by items that succeeded.
    public let freedBytes: Int64
    /// Wall-clock duration of the delete, in seconds.
    public let elapsedSeconds: Double

    /// A summary of one delete's outcomes.
    public init(
        successCount: Int,
        failureCount: Int,
        firstFailureReason: TrashFailureReason?,
        freedBytes: Int64 = 0,
        elapsedSeconds: Double = 0
    ) {
        self.successCount = successCount
        self.failureCount = failureCount
        self.firstFailureReason = firstFailureReason
        self.freedBytes = freedBytes
        self.elapsedSeconds = elapsedSeconds
    }

    /// The toast's one line, such as "Deleted 3 items" or "Deleted 2, failed 1".
    public var headline: String {
        if failureCount == 0 {
            return successCount == 1 ? "Deleted 1 item" : "Deleted \(successCount) items"
        }
        if firstFailureReason == .refused && successCount == 0 {
            return "Refused: that folder is protected"
        }
        if successCount == 0 {
            return "Failed to delete \(failureCount) item\(failureCount == 1 ? "" : "s")"
        }
        return "Deleted \(successCount), failed \(failureCount)"
    }
}

private extension TrashOutcome {
    var failureReason: TrashFailureReason? {
        if case .failure(let reason, _) = result { return reason }
        return nil
    }
}
