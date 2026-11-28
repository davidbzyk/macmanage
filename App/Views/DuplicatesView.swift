import SwiftUI
import Scanner
import Visualization
import Cleanup

/// Duplicates tab — runs `DuplicateDetector` on the current snapshot and presents
/// result sets as cards. Per-item Trash wires through `ScanSession.trash([ref])`.
/// Detection is on-demand (button-driven) since hashing isn't free.
struct DuplicatesView: View {
    let session: ScanSession
    @State private var result: DuplicateDetectionResult?
    /// Generation of the snapshot the cached `result` was computed against. Used to refuse
    /// acting on stale `NodeRef`s after a rescan replaced the snapshot.
    @State private var resultGeneration: UInt64?
    @State private var running: Bool = false
    @State private var minFileSizeMB: Double = 1.0
    /// When true, detection is scoped to `session.currentRoot` — the folder the user has
    /// drilled into in any visualization — instead of the entire snapshot.
    @State private var scopeToCurrentFolder = false
    /// Display name of the folder the cached `result` was scoped to (nil = entire scan),
    /// so the results header always says what the sets cover.
    @State private var resultScopeName: String?
    /// Handle to the in-flight detection Task so we can cancel it when the view goes away.
    /// The DuplicateDetector's bounded-hash loop honors cooperative cancellation, so leaving the
    /// tab stops the SHA-256 pipeline instead of letting it churn in the background.
    @State private var detectionTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controlBar
            Divider()
            if let result {
                resultsList(result)
            } else if running {
                ProgressView("Scanning for duplicates…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No duplicates scan yet",
                    systemImage: "doc.on.doc",
                    description: Text("Click \"Find Duplicates\" to run the SHA-256 pipeline on the current scan.")
                )
            }
        }
        .padding()
        // A new scan replaces the snapshot; the cached detection result's NodeRefs are then
        // stale (indices into a different tree). Drop it so we never trash the wrong file.
        .onChange(of: session.snapshot.map(\.generation)) { _, _ in
            // A snapshot swap also invalidates any in-flight detection — cancel it.
            detectionTask?.cancel()
            running = false
            result = nil
            resultGeneration = nil
            resultScopeName = nil
        }
        // Toggling scope makes the cached result misleading (it covers a different tree) —
        // drop it and let the user re-run detection for the new scope.
        .onChange(of: scopeToCurrentFolder) { _, _ in
            detectionTask?.cancel()
            running = false
            result = nil
            resultGeneration = nil
            resultScopeName = nil
        }
        .onDisappear {
            detectionTask?.cancel()
        }
    }

    private var controlBar: some View {
        HStack(spacing: 16) {
            Label("Min file size", systemImage: "scalemass")
                .foregroundStyle(.secondary)
            // The floor is the scanner's fold size: smaller files have no record of their own.
            Slider(value: $minFileSizeMB, in: 1...100, step: 0.5) {
                Text("Min size")
            }
            .frame(width: 220)
            Text("\(minFileSizeMB, specifier: "%.1f") MB")
                .monospacedDigit()
                .frame(minWidth: 68, alignment: .trailing)
            Picker("Scope", selection: $scopeToCurrentFolder) {
                Text("Entire scan").tag(false)
                Text("Current folder").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 230)
            .labelsHidden()
            .help("Search the whole scan, or only inside the folder currently open in the visualization")
            Spacer()
            Button {
                runDetection()
            } label: {
                if running {
                    Label("Scanning…", systemImage: "hourglass")
                } else {
                    Label("Find Duplicates", systemImage: "doc.on.doc")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(session.snapshot == nil || running)
        }
    }

    /// Members of `set` that haven't been trashed this session. Reading `session.trashedRefs`
    /// here makes the whole results list reactive: trashing a copy removes it on the next
    /// render, and a set that drops to a lone original disappears entirely.
    private func visibleMembers(of set: DuplicateSet) -> [NodeRef] {
        set.members.filter { !session.trashedRefs.contains($0) }
    }

    /// Sets that still have something to resolve (≥2 surviving members).
    private func activeSets(_ result: DuplicateDetectionResult) -> [DuplicateSet] {
        result.sets.filter { visibleMembers(of: $0).count > 1 }
    }

    /// Reclaimable bytes recomputed from surviving members, so the headline ticks down as
    /// the user trashes copies.
    private func reclaimable(_ sets: [DuplicateSet]) -> Int64 {
        sets.reduce(0) { $0 + $1.allocatedSizeEach * Int64(max(0, visibleMembers(of: $1).count - 1)) }
    }

    @ViewBuilder
    private func resultsList(_ result: DuplicateDetectionResult) -> some View {
        let active = activeSets(result)
        let reclaimableBytes = reclaimable(active)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("\(active.count) duplicate set\(active.count == 1 ? "" : "s")")
                    .font(.headline)
                if let resultScopeName {
                    Text("in \(resultScopeName)")
                        .foregroundStyle(.secondary)
                }
                if reclaimableBytes > 0 {
                    Text("• \(ListRow.formatBytes(reclaimableBytes)) reclaimable")
                        .foregroundStyle(.secondary)
                }
                if !result.hashErrors.isEmpty {
                    Spacer()
                    Label("\(result.hashErrors.count) read error\(result.hashErrors.count == 1 ? "" : "s")", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .font(.caption)
                }
            }
            if active.isEmpty {
                ContentUnavailableView(
                    "All duplicates resolved",
                    systemImage: "checkmark.circle",
                    description: Text("Every duplicate copy found has been deleted.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(active) { set in
                            DuplicateSetCard(session: session, set: set, resultGeneration: resultGeneration)
                        }
                    }
                    .animation(.default, value: session.trashedRefs)
                }
            }
        }
    }

    private func runDetection() {
        guard let snap = session.snapshot else { return }
        detectionTask?.cancel()
        running = true
        let minSize = Int64(minFileSizeMB * 1_000_000)
        let snapshot = snap
        let urlResolver: @Sendable (NodeRef) -> URL? = { ref in
            ScanSession.url(for: ref, in: snapshot)
        }
        let generation = snapshot.generation
        // Capture scope on the MainActor before the detection Task. Scoping to the scan
        // root is the same as the entire scan — pass nil so the header stays unlabeled.
        let scopeRoot: NodeRef? = {
            guard scopeToCurrentFolder, session.currentRoot.isValid,
                  session.currentRoot != snapshot.rootRef else { return nil }
            return session.currentRoot
        }()
        let scopeName: String? = scopeRoot.map { snapshot.name(snapshot.record(at: $0).nameRef) }
        // Structured Task (not detached) so SwiftUI cancellation — via .onDisappear or a
        // snapshot swap — propagates into the detector's bounded-hash group, which already
        // checks Task.isCancelled. The heavy walk/hash still runs off the MainActor since
        // findDuplicates is a nonisolated async function.
        detectionTask = Task {
            let detector = DuplicateDetector()
            let r = await detector.findDuplicates(
                in: snapshot,
                from: scopeRoot,
                criteria: DupeCriteria(minFileSize: minSize),
                urlForNode: urlResolver
            )
            if Task.isCancelled { return }
            self.result = r
            self.resultGeneration = generation
            self.resultScopeName = scopeName
            self.running = false
        }
    }
}

struct DuplicateSetCard: View {
    let session: ScanSession
    let set: DuplicateSet
    /// Generation the cached result belongs to. Per-item Trash is a no-op if this no longer
    /// matches the current snapshot's generation (the refs would target a different tree).
    let resultGeneration: UInt64?
    // Trash goes through TrashConfirmModal via .sheet(item:), matching
    // HierarchicalListView — the item payload carries the refs atomically.
    @State private var pendingTrash: PendingTrash?

    /// Members surviving this session's trashes. The parent only renders a card while this
    /// has ≥2 entries, but the card recomputes it too so its own header/rows stay consistent
    /// the instant a copy is trashed.
    private var visibleMembers: [NodeRef] {
        // `self.set` (not bare `set`): a computed-property body starting with the token
        // `set` is parsed as a setter clause, since the stored property is named `set`.
        self.set.members.filter { !session.trashedRefs.contains($0) }
    }

    var body: some View {
        let visible = visibleMembers
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.doc.fill")
                    .foregroundStyle(.tint)
                Text("\(visible.count) copies")
                    .font(.headline)
                Text("• \(ListRow.formatBytes(set.allocatedSizeEach)) each")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Reclaimable: \(ListRow.formatBytes(set.allocatedSizeEach * Int64(max(0, visible.count - 1))))")
                    .foregroundStyle(.green)
                    .font(.callout.monospacedDigit())
            }
            ForEach(Array(visible.enumerated()), id: \.element) { index, ref in
                memberRow(ref: ref, index: index, total: visible.count)
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .sheet(item: $pendingTrash) { pending in
            if let snap = session.snapshot {
                TrashConfirmModal(
                    snapshot: snap,
                    refs: pending.refs,
                    onConfirm: { confirmTrash(pending.refs) },
                    onCancel: { pendingTrash = nil }
                )
            }
        }
    }

    @ViewBuilder
    private func memberRow(ref: NodeRef, index: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            // Finder-style ordinals: the kept Original is unmarked; the trashable copies
            // are (1), (2), … — mirroring "file.txt" vs "file (1).txt" naming convention.
            Text(index == 0 ? "" : "(\(index))")
                .foregroundStyle(.secondary)
                .font(.callout.monospacedDigit())
                .frame(minWidth: 30, alignment: .trailing)
                .accessibilityLabel(index == 0 ? "Original" : "Copy \(index) of \(total - 1)")
            Text(pathLabel(for: ref))
                .font(.callout.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if index == 0 {
                Text("Original")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.tertiary.opacity(0.3), in: Capsule())
            } else {
                Button("Delete") {
                    // Guard against stale refs: if the snapshot was replaced by a rescan since
                    // detection ran, the cached generation won't match — refuse to act so we
                    // never trash a file the ref no longer identifies.
                    guard let resultGeneration,
                          resultGeneration == session.snapshot?.generation else { return }
                    // Route through TrashConfirmModal, matching the other views.
                    pendingTrash = PendingTrash(refs: [ref])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func confirmTrash(_ refs: [NodeRef]) {
        pendingTrash = nil
        // Re-check the staleness guard at confirm time: a rescan could have swapped the
        // snapshot while the sheet was open, invalidating the refs.
        guard let resultGeneration,
              resultGeneration == session.snapshot?.generation else { return }
        Task { await session.trash(refs) }
    }

    private func pathLabel(for ref: NodeRef) -> String {
        guard let snap = session.snapshot else { return "" }
        return ScanSession.url(for: ref, in: snap)?.path ?? snap.name(snap.record(at: ref).nameRef)
    }
}
