import SwiftUI
import Scanner
import Visualization
import Cleanup

/// Stale-file filter tab. Works from the snapshot alone (modification time and size); it
/// does not read last-used dates or other file metadata.
///
/// The full-tree `StaleFileHeuristic().filter` walk runs in a background `Task` into
/// `@State` — never inline in the `@ViewBuilder` body — so a multi-million-node
/// snapshot doesn't block the main thread on every slider tick. Slider-driven criteria
/// changes are debounced (~150ms); previous results stay visible while recomputing.
struct StaleFilesView: View {
    let session: ScanSession
    @State private var minAgeDays: Double = 365
    @State private var minSizeMB: Double = 10

    /// Last computed results (kept visible while a recompute is in flight).
    @State private var results: [StaleFileResult] = []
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
        .onChange(of: minAgeDays) { _, _ in
            Task { await recompute(debounce: true) }
        }
        .onChange(of: minSizeMB) { _, _ in
            Task { await recompute(debounce: true) }
        }
    }

    private var controlBar: some View {
        HStack(spacing: 16) {
            Label("Min age", systemImage: "calendar")
                .foregroundStyle(.secondary)
            Slider(value: $minAgeDays, in: 30...3650, step: 30) {
                Text("Min age days")
            }
            .frame(width: 200)
            Text("\(Int(minAgeDays)) days")
                .monospacedDigit()
                .frame(minWidth: 80, alignment: .trailing)

            Label("Min size", systemImage: "scalemass")
                .foregroundStyle(.secondary)
            Slider(value: $minSizeMB, in: 1...1000, step: 1) {
                Text("Min size MB")
            }
            .frame(width: 200)
            Text("\(Int(minSizeMB)) MB")
                .monospacedDigit()
                .frame(minWidth: 70, alignment: .trailing)
            if computing {
                ProgressView()
                    .controlSize(.small)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var resultsTable: some View {
        if results.isEmpty {
            ContentUnavailableView(
                "No stale files matched",
                systemImage: "clock.arrow.circlepath",
                description: Text("Lower the thresholds to widen the filter.")
            )
        } else {
            Table(results, selection: .constant(nil as StaleFileResult.ID?)) {
                TableColumn("Name") { row in
                    Text(row.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                TableColumn("Size") { row in
                    Text(ListRow.formatBytes(row.allocatedSize))
                        .monospacedDigit()
                }
                .width(min: 80, ideal: 100)
                TableColumn("Age") { row in
                    Text("\(row.ageDays) days")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 80, ideal: 100)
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

    /// Recompute the stale-file results off the main thread. When `debounce` is true (slider
    /// drag) we wait ~150ms first; a newer change cancels this Task before it commits, so only
    /// the final slider position runs the full walk. Previous `results` stay on screen meanwhile.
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
        let criteria = StaleFileCriteria(
            minAgeDays: Int(minAgeDays),
            minSizeBytes: Int64(minSizeMB) * 1_000_000
        )
        let snapshot = snap
        let generation = snapshot.generation
        computing = true
        let computed = await Task.detached(priority: .userInitiated) {
            StaleFileHeuristic().filter(in: snapshot, criteria: criteria)
        }.value
        if Task.isCancelled { return }
        results = computed
        resultsGeneration = generation
        computing = false
    }
}

extension StaleFileResult: Identifiable {
    public var id: NodeRef { nodeRef }
}
