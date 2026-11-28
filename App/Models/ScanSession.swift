import Foundation
import SwiftUI
import Scanner

/// One active scan: its snapshot, drill-down root, selection, and what was deleted from it.
/// Deletes are permanent, so there is no undo stack.
@MainActor
@Observable
public final class ScanSession {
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

    /// How many items the delete in flight covers, or 0 when none is running. A big folder can
    /// take minutes, so the UI shows a "Deleting" toast while this is above 0.
    public var deletingCount = 0

    /// The service that deletes; tests pass one with an in-memory backend.
    public let trashService: TrashService

    /// A session deleting through `trashService`.
    public init(trashService: TrashService = TrashService()) {
        self.trashService = trashService
    }

    /// Delete the items behind `refs` for good, mark the ones that went so the views dim them,
    /// and set the summary toast. There is no undo: nothing goes to the Trash.
    public func trash(_ refs: [NodeRef]) async {
        guard let snapshot else { return }
        // Pair each ref with its URL in one pass, so outcomes stay index-aligned with the refs.
        let pairedRefsURLs: [(NodeRef, URL)] = refs.compactMap { ref in
            guard let url = Self.url(for: ref, in: snapshot) else { return nil }
            return (ref, url)
        }
        // Add and subtract, so a second delete started from another view keeps the toast up.
        deletingCount += pairedRefsURLs.count
        defer { deletingCount -= pairedRefsURLs.count }
        let outcomes = await trashService.trash(pairedRefsURLs.map(\.1))

        for ((ref, _), outcome) in zip(pairedRefsURLs, outcomes) where outcome.isSuccess {
            trashedRefs.insert(ref)
        }
        let failures = outcomes.filter { !$0.isSuccess }
        lastTrashSummary = TrashSummary(
            successCount: outcomes.count - failures.count,
            failureCount: failures.count,
            firstFailureReason: failures.first?.failureReason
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

/// Summary surfaced as a toast at the bottom of the window after a delete.
public struct TrashSummary: Sendable, Equatable {
    /// Items deleted.
    public let successCount: Int
    /// Items not deleted, or only partly.
    public let failureCount: Int
    /// Why the first failed item failed, or nil when none did.
    public let firstFailureReason: TrashFailureReason?

    /// A summary of one delete's outcomes.
    public init(successCount: Int, failureCount: Int, firstFailureReason: TrashFailureReason?) {
        self.successCount = successCount
        self.failureCount = failureCount
        self.firstFailureReason = firstFailureReason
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
