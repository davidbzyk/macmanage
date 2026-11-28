import SwiftUI
import Scanner
import Visualization

/// The ncdu-style list of `HierarchicalListModel` rows: double-click or the breadcrumb drills in,
/// Shift/Cmd-click, Shift+arrows and Cmd-A select several rows, and Delete removes them.
struct HierarchicalListView: View {
    let session: ScanSession
    /// The clicked column header and its direction; largest first until one is clicked.
    @State private var sortComparators = [KeyPathComparator(\ListRow.allocatedSize, order: .reverse)]
    @State private var pendingTrash: PendingTrash?
    /// Every row selected in the list. The shared `session.selection` holds only a lone row.
    @State private var selectedRefs: Set<NodeRef> = []
    @FocusState private var listFocused: Bool

    /// The breadcrumb over a multi-select table, with the Delete confirmation sheet.
    var body: some View {
        VStack(spacing: 0) {
            BreadcrumbView(snapshot: snapshot, currentRoot: Binding(
                get: { session.currentRoot },
                set: { session.currentRoot = $0 }
            ))
            .padding(.horizontal)
            .padding(.vertical, 6)
            .background(.thinMaterial)
            Divider()

            Table(rows, selection: Binding(
                get: { selectedRefs },
                set: { newSelection in
                    selectedRefs = newSelection
                    session.selection = ScanSession.sharedSelection(for: newSelection)
                }
            ), sortOrder: $sortComparators) {
                TableColumn("") { row in
                    SizeBarCell(bar: row.bar)
                        .opacity(session.trashedRefs.contains(row.nodeRef) ? 0.4 : 1.0)
                }
                .width(min: 80, ideal: 96, max: 120)

                TableColumn("%", value: \.percentageOfParent) { row in
                    Text(row.formattedPercentage)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .opacity(session.trashedRefs.contains(row.nodeRef) ? 0.4 : 1.0)
                }
                .width(min: 56, ideal: 64, max: 72)

                TableColumn("Size", value: \.allocatedSize) { row in
                    Text(row.formattedSize)
                        .monospacedDigit()
                        .opacity(session.trashedRefs.contains(row.nodeRef) ? 0.4 : 1.0)
                }
                .width(min: 80, ideal: 96, max: 120)

                TableColumn("Name", value: \.name) { row in
                    HStack(spacing: 6) {
                        Image(systemName: rowIcon(for: row))
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(row.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .strikethrough(session.trashedRefs.contains(row.nodeRef))
                        if row.isHardlinkSecondary {
                            Text("hardlink")
                                .font(.caption2)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(.tertiary.opacity(0.3), in: Capsule())
                                .accessibilityLabel("Hardlink to another file")
                        }
                        if NodeFlags.has(NodeFlags.isOtherVolume, in: snapshot.record(at: row.nodeRef).flags) {
                            Text("separate volume")
                                .font(.caption2)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(.tertiary.opacity(0.3), in: Capsule())
                                .accessibilityLabel("Another volume, scanned on its own")
                        }
                        if row.isUnreadable {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Unreadable")
                        }
                        if session.trashedRefs.contains(row.nodeRef) {
                            Text("deleted")
                                .font(.caption2)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(.red.opacity(0.18), in: Capsule())
                                .accessibilityLabel("Deleted")
                        }
                    }
                    .opacity(session.trashedRefs.contains(row.nodeRef) ? 0.55 : 1.0)
                }

                TableColumn("Modified", value: \.modificationTime) { row in
                    Text(row.formattedModified)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .opacity(session.trashedRefs.contains(row.nodeRef) ? 0.4 : 1.0)
                }
                .width(min: 90, ideal: 110, max: 140)
            }
            .focused($listFocused)
            .onAppear {
                listFocused = true
                if let current = session.selection { selectedRefs = [current] }
            }
            .onChange(of: session.selection) { _, newSelection in
                // A pick made in another view shows here as the one selected row.
                if let newSelection, selectedRefs != [newSelection] { selectedRefs = [newSelection] }
            }
            .onChange(of: session.currentRoot) { _, _ in
                // Drilling in or out hides the old rows, so Delete must not act on them.
                selectedRefs = []
            }
            .onChange(of: session.snapshot?.generation) { _, _ in
                // Another scan's refs point into a different tree, even when the root is unchanged.
                selectedRefs = []
            }
            .onDeleteCommand { requestTrash(of: selectedRefs) }
            .contextMenu(forSelectionType: NodeRef.self) { refs in
                // Aggregate rows have no path, so a selection of only those offers no Delete.
                if !ScanSession.trashable(refs, in: snapshot, excluding: session.trashedRefs).isEmpty {
                    Button("Delete…", role: .destructive) { requestTrash(of: refs) }
                    .keyboardShortcut(.delete, modifiers: [])
                }
            } primaryAction: { refs in
                if let folder = ScanSession.drillTarget(for: refs, in: snapshot) {
                    session.currentRoot = folder
                }
            }
        }
        .sheet(item: $pendingTrash) { pending in
            TrashConfirmModal(
                snapshot: snapshot,
                refs: pending.refs,
                onConfirm: { confirmTrash(pending.refs) },
                onCancel: { pendingTrash = nil }
            )
        }
        .accessibilityLabel("Hierarchical list of files and folders, sorted by \(sortLabel())")
    }

    private var snapshot: TreeSnapshot { session.snapshot ?? EmptySnapshot.shared }

    private var rows: [ListRow] {
        guard let snap = session.snapshot else { return [] }
        return HierarchicalListModel.rows(of: session.currentRoot, in: snap, sortedBy: sortOrder)
    }

    private func rowIcon(for row: ListRow) -> String {
        if row.isSymlink { return "arrowshape.turn.up.right" }
        if row.isDirectory { return "folder.fill" }
        return "doc"
    }

    /// The list's sort order, read from the table's header state.
    private var sortOrder: ListSortOrder { HierarchicalListModel.sortOrder(for: sortComparators) }

    private func sortLabel() -> String {
        switch sortOrder {
        case .sizeDescending: return "size descending"
        case .sizeAscending: return "size ascending"
        case .nameAscending: return "name A–Z"
        case .nameDescending: return "name Z–A"
        case .childCountDescending: return "item count descending"
        case .childCountAscending: return "item count ascending"
        case .modifiedDescending: return "modified, newest first"
        case .modifiedAscending: return "modified, oldest first"
        }
    }

    /// Open the Delete sheet for the deletable rows among `refs` that the list shows.
    /// Nothing opens if none are.
    private func requestTrash(of refs: Set<NodeRef>) {
        let targets = ScanSession.listTrashTargets(
            selected: refs, shown: rows.map(\.nodeRef), in: snapshot, excluding: session.trashedRefs
        )
        if !targets.isEmpty { pendingTrash = PendingTrash(refs: targets) }
    }

    private func confirmTrash(_ refs: [NodeRef]) {
        pendingTrash = nil
        Task { await session.trash(refs) }
    }
}

/// Cell that renders the 12-block bar string in a fixed-width monospace font.
struct SizeBarCell: View {
    let bar: String
    var body: some View {
        Text(bar)
            .font(.system(.body, design: .monospaced))
            .foregroundStyle(.tint)
            .accessibilityLabel("Size bar")
    }
}
