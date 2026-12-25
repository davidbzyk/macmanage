import Foundation
import SwiftUI
import Scanner

/// One active scan: its snapshot, drill-down root, selection, and what was deleted from it.
/// Deletes are permanent, so there is no undo stack.
@MainActor
@Observable
public final class ScanSession {
    /// One in-flight delete batch tracked inside `activeDeletes`.
    private struct ActiveDelete {
        let totalTargets: Int
        var completedTargets: Int = 0
        var estimatedEntries: Int
        var entriesRemoved: Int = 0
        let hasUnreadable: Bool
        let totalBytes: Int64
        var freedBytes: Int64 = 0
        let singleTargetName: String?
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

    /// Active delete batches keyed by operation ID so overlapping deletes compose cleanly.
    private var activeDeletes: [UUID: ActiveDelete] = [:]

    /// Combined live progress across all in-flight deletes, or `nil` when idle.
    public var deleteProgress: DeleteProgress? {
        guard !activeDeletes.isEmpty else { return nil }
        let ops = activeDeletes.values
        let totalTargets = ops.reduce(0) { $0 + $1.totalTargets }
        let completedTargets = ops.reduce(0) { $0 + $1.completedTargets }
        let estimatedEntries = ops.reduce(0) { $0 + $1.estimatedEntries }
        let entriesRemoved = ops.reduce(0) { $0 + $1.entriesRemoved }
        let hasUnreadable = ops.contains { $0.hasUnreadable }
        let totalBytes = ops.reduce(Int64(0)) { $0 + $1.totalBytes }
        let freedBytes = ops.reduce(Int64(0)) { $0 + $1.freedBytes }
        let singleName = (ops.count == 1 && totalTargets == 1) ? ops.first?.singleTargetName : nil
        let latest = ops.max { $0.updatedAt < $1.updatedAt }
        let earliestStart = ops.map(\.startedAt).min() ?? Date()
        return DeleteProgress(
            totalTargets: totalTargets,
            completedTargets: completedTargets,
            estimatedEntries: estimatedEntries,
            entriesRemoved: entriesRemoved,
            hasUnreadable: hasUnreadable,
            totalBytes: totalBytes,
            freedBytes: freedBytes,
            singleTargetName: singleName,
            currentPath: latest?.currentPath ?? "",
            startedAt: earliestStart,
            updatedAt: latest?.updatedAt ?? earliestStart
        )
    }

    /// How many top-level items the delete(s) in flight cover, or 0 when none is running.
    public var deletingCount: Int {
        activeDeletes.values.reduce(0) { $0 + $1.totalTargets }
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

        // Pair each ref with its URL, size, and estimated entry count in one pass so outcomes
        // stay index-aligned with refs.
        struct TargetInfo {
            let ref: NodeRef
            let url: URL
            let name: String
            let allocatedSize: Int64
            let estimate: SubtreeEntryEstimate
        }
        let targets: [TargetInfo] = refs.compactMap { ref in
            guard let url = Self.url(for: ref, in: snapshot) else { return nil }
            let record = snapshot.record(at: ref)
            return TargetInfo(
                ref: ref,
                url: url,
                name: snapshot.name(record.nameRef),
                allocatedSize: record.allocatedSize,
                estimate: snapshot.estimatedEntries(under: ref)
            )
        }
        guard !targets.isEmpty else { return }

        let opID = UUID()
        let startedAt = Date()
        let totalEstimatedEntries = targets.reduce(0) { $0 + $1.estimate.entryCount }
        let anyUnreadable = targets.contains { $0.estimate.hasUnreadable }
        let totalBytes = targets.reduce(Int64(0)) { $0 + $1.allocatedSize }

        activeDeletes[opID] = ActiveDelete(
            totalTargets: targets.count,
            estimatedEntries: totalEstimatedEntries,
            hasUnreadable: anyUnreadable,
            totalBytes: totalBytes,
            singleTargetName: targets.count == 1 ? targets[0].name : nil,
            currentPath: targets[0].url.path,
            startedAt: startedAt,
            updatedAt: startedAt
        )
        defer { activeDeletes.removeValue(forKey: opID) }

        var outcomes: [TrashOutcome] = []
        var freedBytes: Int64 = 0

        for await event in trashService.trashStream(targets.map(\.url)) {
            switch event {
            case .progress(let update):
                if var active = activeDeletes[opID] {
                    active.entriesRemoved = max(active.entriesRemoved, update.entriesRemoved)
                    active.completedTargets = max(active.completedTargets, update.completedTargets)
                    active.currentPath = update.currentPath
                    active.updatedAt = Date()
                    activeDeletes[opID] = active
                }
            case .itemFinished(let index, let outcome):
                guard index >= 0 && index < targets.count else { continue }
                let target = targets[index]
                if outcome.isSuccess {
                    if self.snapshot?.generation == snapshotGeneration {
                        trashedRefs.insert(target.ref)
                    }
                    freedBytes += target.allocatedSize
                    if var active = activeDeletes[opID] {
                        active.freedBytes = freedBytes
                        active.updatedAt = Date()
                        activeDeletes[opID] = active
                    }
                } else if case .failure(let reason, _) = outcome.result,
                          reason == .refused || reason == .noSuchFile
                {
                    // Zero entries were deleted for an immediately refused/missing target, so
                    // drop its entries from the remaining estimate.
                    if var active = activeDeletes[opID] {
                        active.estimatedEntries = max(0, active.estimatedEntries - target.estimate.entryCount)
                        active.updatedAt = Date()
                        activeDeletes[opID] = active
                    }
                }
            case .finished(let finalOutcomes):
                outcomes = finalOutcomes
            }
        }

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
    /// Filesystem entries removed so far.
    public let entriesRemoved: Int
    /// True when any scanned folder in the active targets was unreadable, making the true entry
    /// count on disk unknown.
    public let hasUnreadable: Bool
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
