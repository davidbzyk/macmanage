import SwiftUI
import Scanner
import Visualization

/// Trailing inspector panel — shows per-selection metadata for the node currently selected
/// in any visualization. Carries the hardlink + APFS-clone badges. Visualizations count
/// clones at full size; the badge here is where the
/// "this is probably a clone" information surfaces honestly).
struct InspectorView: View {
    let session: ScanSession
    // Trash goes through TrashConfirmModal — same .sheet(item:) pattern as
    // HierarchicalListView, so every delete surface shares one confirmation path.
    @State private var pendingTrash: PendingTrash?

    var body: some View {
        content
            .sheet(item: $pendingTrash) { pending in
                TrashConfirmModal(
                    snapshot: session.snapshot ?? EmptySnapshot.shared,
                    refs: pending.refs,
                    onConfirm: { confirmTrash(pending.refs) },
                    onCancel: { pendingTrash = nil }
                )
            }
    }

    @ViewBuilder
    private var content: some View {
        if let selection = session.selection,
           let snap = session.snapshot,
           selection.isValid {
            let record = snap.record(at: selection)
            let isDir = NodeFlags.has(NodeFlags.isDirectory, in: record.flags)
            let isSymlink = NodeFlags.has(NodeFlags.isSymlink, in: record.flags)
            let isHardlink = NodeFlags.has(NodeFlags.isHardlinkSecondary, in: record.flags)
            let isClone = NodeFlags.has(NodeFlags.mayBeAPFSClone, in: record.flags)
            let isAggregate = NodeFlags.has(NodeFlags.isAggregate, in: record.flags)
            let url = ScanSession.url(for: selection, in: snap)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header(name: snap.name(record.nameRef), isDir: isDir, isSymlink: isSymlink, isAggregate: isAggregate)
                    if let url {
                        pathSection(url: url)
                    }
                    sizeSection(record: record, snap: snap, ref: selection)
                    metadataSection(record: record)
                    badgesSection(isHardlink: isHardlink, isClone: isClone)
                    if isAggregate {
                        aggregateNote
                    } else {
                        actionsSection(url: url, ref: selection, isDir: isDir)
                    }
                }
                .padding()
            }
            .frame(minWidth: 260, idealWidth: 320)
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "sidebar.right")
                .frame(minWidth: 260, idealWidth: 320)
        }
    }

    private func requestTrash(_ refs: [NodeRef]) {
        guard !refs.isEmpty else { return }
        pendingTrash = PendingTrash(refs: refs)
    }

    private func confirmTrash(_ refs: [NodeRef]) {
        pendingTrash = nil
        Task { await session.trash(refs) }
    }

    @ViewBuilder
    private func header(name: String, isDir: Bool, isSymlink: Bool, isAggregate: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isAggregate ? "square.stack.3d.up.fill"
                  : isSymlink ? "arrowshape.turn.up.right" : isDir ? "folder.fill" : "doc.fill")
                .font(.title)
                .foregroundStyle(.tint)
            Text(name)
                .font(.title3.weight(.semibold))
                .lineLimit(2)
                .accessibilityLabel(name)
        }
    }

    @ViewBuilder
    private func pathSection(url: URL) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Path")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(url.path)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.path, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy path to clipboard")
            }
        }
    }

    @ViewBuilder
    private func sizeSection(record: NodeRecord, snap: TreeSnapshot, ref: NodeRef) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Size")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Label(ListRow.formatBytes(record.allocatedSize), systemImage: "internaldrive")
                    .accessibilityLabel("On disk: \(ListRow.formatBytes(record.allocatedSize))")
                if NodeFlags.has(NodeFlags.isDirectory, in: record.flags) {
                    let count = snap.childCount(of: ref)
                    Label("\(count) items", systemImage: "tray.full")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
        }
    }

    /// The date row's label: a folder or folded-files row shows the newest change inside it, a
    /// file its own date.
    nonisolated static func modifiedLabel(forFlags flags: UInt8) -> String {
        NodeFlags.has(NodeFlags.isDirectory | NodeFlags.isAggregate, in: flags) ? "Newest change" : "Modified"
    }

    /// The Metadata block: the selected item's date, or a dash when the scan has none.
    @ViewBuilder
    private func metadataSection(record: NodeRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Metadata")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            if record.mtime > 0 {
                let date = Date(timeIntervalSince1970: TimeInterval(record.mtime))
                HStack {
                    Text(Self.modifiedLabel(forFlags: record.flags))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(date.formatted(.dateTime.year().month().day().hour().minute()))
                }
                .font(.callout)
            } else {
                HStack {
                    Text(Self.modifiedLabel(forFlags: record.flags))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("—")
                        .foregroundStyle(.tertiary)
                }
                .font(.callout)
            }
        }
    }

    @ViewBuilder
    private func badgesSection(isHardlink: Bool, isClone: Bool) -> some View {
        if isHardlink || isClone {
            VStack(alignment: .leading, spacing: 4) {
                Text("Flags")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if isHardlink {
                    badge("Hardlink to another file", icon: "link", color: .blue,
                          help: "This name refers to the same data as another file in the scan. Its size is counted via the first occurrence.")
                }
                if isClone {
                    badge("Possibly a clone (APFS)", icon: "doc.on.doc", color: .purple,
                          help: "macOS reports this file may share blocks with another (APFS clone). Detection is conservative; clones are not deduplicated in size totals.")
                }
            }
        }
    }

    /// Shown instead of the actions for an aggregate record, which stands for many files.
    private var aggregateNote: some View {
        Text("Small files in this folder, grouped to keep the scan light. Reveal the folder in Finder to see them one by one.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func actionsSection(url: URL?, ref: NodeRef, isDir: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Actions")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            if let url {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label("Reveal in Finder", systemImage: "magnifyingglass")
                }
            }
            Button(role: .destructive) {
                requestTrash([ref])
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func badge(_ text: String, icon: String, color: Color, help: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
            .help(help)
            .accessibilityHint(help)
    }
}
