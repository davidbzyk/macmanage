import SwiftUI
import Scanner
import Visualization
import Cleanup

/// Large-file finder tab. Filters the current snapshot by size threshold. Per-item Trash
/// wires through `ScanSession.trash([ref])`.
///
/// The full-tree `LargeFileFinder().find` walk runs in a background `Task` into `@State` —
/// never inline in the `@ViewBuilder` body — so dragging the threshold slider over
/// a multi-million-node snapshot doesn't block the main thread. Slider changes debounce
/// (~150ms); the cheap `sortByMostRecent` re-sort stays inline over cached results.
struct LargeFilesView: View {
    let session: ScanSession
    @State private var thresholdMB: Double = 100
    @State private var sortByMostRecent: Bool = false

    /// Last computed results (kept visible while a recompute is in flight).
    @State private var results: [LargeFileResult] = []
    /// Snapshot generation `results` was computed against. Guards against acting on stale refs.
    @State private var resultsGeneration: UInt64?
    @State private var computing: Bool = false
    // Trash goes through TrashConfirmModal, matching HierarchicalListView.
    @State private var pendingTrashRefs: [NodeRef] = []
    @State private var showTrashConfirm: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controlBar
            Divider()
            if session.snapshot != nil {
                resultsTable
            } else {
                ContentUnavailableView("No scan yet", systemImage: "tray")
            }
        }
        .padding()
        .sheet(isPresented: $showTrashConfirm) {
            TrashConfirmModal(
                snapshot: session.snapshot ?? EmptySnapshot.shared,
                refs: pendingTrashRefs,
                onConfirm: confirmTrash,
                onCancel: { showTrashConfirm = false; pendingTrashRefs = [] }
            )
        }
        .task { await recompute() }
        .onChange(of: session.snapshot.map(\.generation)) { _, _ in
            Task { await recompute() }
        }
        .onChange(of: thresholdMB) { _, _ in
            Task { await recompute(debounce: true) }
        }
    }

    private var controlBar: some View {
        HStack(spacing: 16) {
            Label("Threshold", systemImage: "scalemass")
                .foregroundStyle(.secondary)
            Slider(value: $thresholdMB, in: 10...10_000, step: 10) {
                Text("Threshold")
            }
            .frame(width: 220)
            Text(thresholdMB >= 1000 ? "\(thresholdMB / 1000, specifier: "%.1f") GB" : "\(Int(thresholdMB)) MB")
                .monospacedDigit()
                .frame(minWidth: 70, alignment: .trailing)
            Toggle("Sort by date", isOn: $sortByMostRecent)
                .toggleStyle(.switch)
            if computing {
                ProgressView()
                    .controlSize(.small)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var resultsTable: some View {
        // Cheap re-sort over the already-computed results — safe to keep inline.
        let sorted = sortByMostRecent ? results.sorted { $0.mtime > $1.mtime } : results

        if sorted.isEmpty {
            ContentUnavailableView(
                "No files above threshold",
                systemImage: "doc.text.magnifyingglass",
                description: Text("Lower the threshold to surface smaller files.")
            )
        } else {
            Table(sorted, selection: .constant(nil as LargeFileResult.ID?)) {
                TableColumn("Name") { row in
                    HStack {
                        Image(systemName: row.isDirectory ? "folder" : "doc")
                            .foregroundStyle(.secondary)
                        Text(row.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                TableColumn("Size") { row in
                    Text(ListRow.formatBytes(row.allocatedSize))
                        .monospacedDigit()
                }
                .width(min: 80, ideal: 100)
                TableColumn("Modified") { row in
                    Text(row.mtime > 0
                         ? Date(timeIntervalSince1970: TimeInterval(row.mtime)).formatted(.dateTime.year().month().day())
                         : "—")
                        .foregroundStyle(.secondary)
                }
                .width(min: 90, ideal: 110)
                TableColumn("") { row in
                    Button("Delete") {
                        // Refuse to act on refs computed against a since-replaced snapshot.
                        guard resultsGeneration == session.snapshot?.generation else { return }
                        requestTrash([row.nodeRef])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .width(min: 60, ideal: 70)
            }
        }
    }

    private func requestTrash(_ refs: [NodeRef]) {
        pendingTrashRefs = refs
        showTrashConfirm = true
    }

    private func confirmTrash() {
        let refs = pendingTrashRefs
        showTrashConfirm = false
        pendingTrashRefs = []
        Task { await session.trash(refs) }
    }

    /// Recompute large-file results off the main thread. `debounce` (slider drag) waits ~150ms
    /// first; a newer change cancels this Task before it commits so only the final threshold
    /// runs the full walk. Previous `results` stay on screen while recomputing.
    private func recompute(debounce: Bool = false) async {
        guard let snap = session.snapshot else {
            results = []
            resultsGeneration = nil
            return
        }
        if debounce {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
        }
        let threshold = Int64(thresholdMB) * 1_000_000
        let snapshot = snap
        let generation = snapshot.generation
        computing = true
        let computed = await Task.detached(priority: .userInitiated) {
            LargeFileFinder().find(in: snapshot, threshold: threshold)
        }.value
        if Task.isCancelled { return }
        results = computed
        resultsGeneration = generation
        computing = false
    }
}

extension LargeFileResult: Identifiable {
    public var id: NodeRef { nodeRef }
}
