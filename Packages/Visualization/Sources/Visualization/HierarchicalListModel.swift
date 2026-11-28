import Foundation
import Scanner

/// Sort order for the hierarchical list, chosen by clicking a column header in the table.
public enum ListSortOrder: Sendable, Equatable {
    case sizeDescending
    case sizeAscending
    case nameAscending
    case nameDescending
    case childCountDescending
    case childCountAscending
    case modifiedDescending
    case modifiedAscending
}

/// Pure builder for `ListRow` arrays from a `TreeSnapshot`. The SwiftUI view consumes the
/// resulting array directly. Snapshot tests on this builder catch row-formatting regressions
/// without any UI host.
public enum HierarchicalListModel {

    /// Build the row list for a single visible level: the children of `currentRoot`.
    /// `parentSize` is taken from `currentRoot`'s own `allocatedSize` — if 0, every row
    /// renders at 0% (empty bars). The size at the current root level is shown on the
    /// breadcrumb, not in the rows.
    public static func rows(
        of currentRoot: NodeRef,
        in snapshot: TreeSnapshot,
        sortedBy sortOrder: ListSortOrder = .sizeDescending
    ) -> [ListRow] {
        guard currentRoot.isValid else { return [] }
        let parent = snapshot.record(at: currentRoot)
        let parentSize = parent.allocatedSize
        let childRefs = snapshot.children(of: currentRoot)

        let rows = childRefs.map { ref -> ListRow in
            let record = snapshot.record(at: ref)
            let pct: Double
            if parentSize > 0 {
                pct = Double(record.allocatedSize) / Double(parentSize)
            } else {
                pct = 0.0
            }
            return ListRow(
                nodeRef: ref,
                name: snapshot.name(record.nameRef),
                allocatedSize: record.allocatedSize,
                childCount: snapshot.childCount(of: ref),
                percentageOfParent: pct,
                isDirectory: NodeFlags.has(NodeFlags.isDirectory, in: record.flags),
                isSymlink: NodeFlags.has(NodeFlags.isSymlink, in: record.flags),
                isHardlinkSecondary: NodeFlags.has(NodeFlags.isHardlinkSecondary, in: record.flags),
                isUnreadable: NodeFlags.has(NodeFlags.isUnreadable, in: record.flags),
                modificationTime: record.mtime
            )
        }
        return sort(rows: rows, by: sortOrder, snapshot: snapshot)
    }

    /// Build the breadcrumb segments from `currentRoot` up to the scan root. Each segment
    /// carries the node's `NodeRef` (clickable to re-root) and its display name. The first
    /// element of the returned array is the scan root; the last is `currentRoot`.
    public static func breadcrumb(
        from currentRoot: NodeRef,
        in snapshot: TreeSnapshot
    ) -> [BreadcrumbSegment] {
        guard currentRoot.isValid else { return [] }
        var segments: [BreadcrumbSegment] = []
        var cursor: NodeRef = currentRoot
        while cursor.isValid {
            let record = snapshot.record(at: cursor)
            segments.append(BreadcrumbSegment(
                nodeRef: cursor,
                name: snapshot.name(record.nameRef)
            ))
            cursor = record.parentRef
        }
        return segments.reversed()
    }

    // MARK: - Sorting

    private static func sort(
        rows: [ListRow],
        by sortOrder: ListSortOrder,
        snapshot: TreeSnapshot
    ) -> [ListRow] {
        switch sortOrder {
        case .sizeDescending:
            return rows.sorted { $0.allocatedSize > $1.allocatedSize }
        case .sizeAscending:
            return rows.sorted { $0.allocatedSize < $1.allocatedSize }
        case .nameAscending:
            return rows.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .nameDescending:
            return rows.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending }
        case .childCountDescending:
            return rows.sorted { $0.childCount > $1.childCount }
        case .childCountAscending:
            return rows.sorted { $0.childCount < $1.childCount }
        case .modifiedDescending:
            return rows.sorted { $0.modificationTime > $1.modificationTime }
        case .modifiedAscending:
            return rows.sorted { $0.modificationTime < $1.modificationTime }
        }
    }

    /// The sort order for the list table's header state: its first comparator picks the column
    /// and direction. Size descending when no column is sorted.
    public static func sortOrder(for comparators: [KeyPathComparator<ListRow>]) -> ListSortOrder {
        guard let first = comparators.first else { return .sizeDescending }
        let ascending = first.order == .forward
        switch first.keyPath {
        case \ListRow.name: return ascending ? .nameAscending : .nameDescending
        case \ListRow.modificationTime: return ascending ? .modifiedAscending : .modifiedDescending
        case \ListRow.childCount: return ascending ? .childCountAscending : .childCountDescending
        default: return ascending ? .sizeAscending : .sizeDescending
        }
    }
}

/// One breadcrumb segment in the path from scan root to current root.
public struct BreadcrumbSegment: Sendable, Equatable, Identifiable {
    public var id: NodeRef { nodeRef }
    public let nodeRef: NodeRef
    public let name: String

    public init(nodeRef: NodeRef, name: String) {
        self.nodeRef = nodeRef
        self.name = name
    }
}
