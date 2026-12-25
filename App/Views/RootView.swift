import SwiftUI
import AppKit
import Scanner
import Visualization

struct RootView: View {
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var session = ScanSession()
    @State private var settings = AppSettings.shared
    @State private var mode: VisualizationMode = AppSettings.shared.defaultVisualization
    @State private var detailTab: DetailTab = .visualize
    @State private var volumes: [VolumeInfo] = []
    @State private var history: [ScanHistoryEntry] = []
    @State private var showInspector: Bool = false
    @State private var showFDAFirstRun: Bool = !AppSettings.shared.fdaSetupCompleted && FDAStatus.check() != .granted

    // Live scan state
    @State private var scanProgress: ScanProgressState? = nil
    @State private var activeScanTask: Task<Void, Never>? = nil

    private let volumeProvider: any VolumeProvider = LiveVolumeProvider()

    var body: some View {
        ZStack {
            mainNavigationSplitView
            if showFDAFirstRun {
                FirstRunFDAView {
                    settings.fdaSetupCompleted = true
                    showFDAFirstRun = false
                }
                .background(.regularMaterial)
                .transition(.opacity)
            }
        }
    }

    private var mainNavigationSplitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(
                session: session,
                volumes: $volumes,
                history: $history,
                onScanVolume: scanVolume,
                onSelectHistory: selectHistory,
                onPickFolder: pickFolder
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            ZStack(alignment: .bottom) {
                if let progress = scanProgress {
                    ScanInProgressView(progress: progress, onCancel: cancelScan)
                } else if session.snapshot != nil {
                    VStack(spacing: 0) {
                        DetailTabBar(detailTab: $detailTab)
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                            .background(.regularMaterial)
                        Divider()
                        switch detailTab {
                        case .visualize:
                            VStack(spacing: 0) {
                                VisualizationPickerView(mode: $mode)
                                    .padding(.horizontal)
                                    .padding(.vertical, 6)
                                    .background(.thinMaterial)
                                    .onChange(of: mode) { _, newValue in
                                        settings.defaultVisualization = newValue
                                    }
                                Divider()
                                switch mode {
                                case .list:    HierarchicalListView(session: session)
                                case .treemap: TreemapView(session: session)
                                case .sunburst: SunburstView(session: session)
                                case .split:   SplitVisualizationView(session: session)
                                }
                            }
                        case .duplicates: DuplicatesView(session: session)
                        case .staleFiles: StaleFilesView(session: session)
                        case .largeFiles: LargeFilesView(session: session)
                        }
                    }
                } else {
                    DetailPlaceholderView(onPickFolder: pickFolder)
                }
                DeleteStatusOverlay(session: session)
            }
            .inspector(isPresented: $showInspector) {
                InspectorView(session: session)
                    .inspectorColumnWidth(min: 240, ideal: 320, max: 480)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showInspector.toggle()
                    } label: {
                        Label("Toggle Inspector", systemImage: "sidebar.trailing")
                    }
                    .accessibilityLabel("Toggle inspector")
                }
            }
        }
        .task { await refreshVolumes() }
        .task { await observeVolumeEvents() }
    }

    // MARK: - Volume / history wiring

    private func refreshVolumes() async {
        volumes = await volumeProvider.currentVolumes()
    }

    private func observeVolumeEvents() async {
        for await event in volumeProvider.events {
            switch event {
            case .mounted(let info):
                if !volumes.contains(where: { $0.url == info.url }) { volumes.append(info) }
            case .unmounted(let url):
                volumes.removeAll { $0.url == url }
            }
        }
    }

    private func scanVolume(_ volume: VolumeInfo) {
        runRealScan(at: volume.url, volumeUUID: volume.uuid)
    }

    private func selectHistory(_ entry: ScanHistoryEntry) {
        // The prior snapshot's deleted-row marks index into a different tree; clear them.
        resetSessionTrashState()
        session.snapshot = entry.snapshot
        session.currentRoot = entry.snapshot.rootRef
        session.selection = nil
    }

    /// Clears the deleted-row marks and the last toast when a new scan starts or another saved
    /// snapshot is picked, since both name the outgoing snapshot's NodeRefs.
    private func resetSessionTrashState() {
        session.trashedRefs = []
        session.lastTrashSummary = nil
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder or volume to scan."
        panel.prompt = "Scan"
        if panel.runModal() == .OK, let url = panel.url {
            runRealScan(at: url, volumeUUID: nil)
        }
    }

    // MARK: - Real scan execution

    private func runRealScan(at url: URL, volumeUUID: String?) {
        // Cancel any in-flight scan first.
        activeScanTask?.cancel()

        // A new scan supersedes the prior session's deleted-row marks.
        resetSessionTrashState()

        // Reset session state for the new scan.
        session.snapshot = nil
        session.currentRoot = .invalid
        session.selection = nil
        scanProgress = ScanProgressState(rootURL: url, files: 0, bytes: 0, currentPath: url.path)

        let engine = ScanEngine(fileSystem: LiveFileSystem())
        activeScanTask = Task {
            do {
                for try await event in engine.scan(root: url) {
                    if Task.isCancelled { break }
                    switch event {
                    case .started:
                        break
                    case .progress(let files, let bytes, let currentPath):
                        // Progress carries only counters. The tree arrives once, with final
                        // folder sizes, in `.finished`. A partial tree on cancel would need
                        // mid-scan snapshots, which were dropped to save memory. The counters
                        // stall only while every worker is inside one long folder listing.
                        scanProgress = ScanProgressState(rootURL: url, files: files, bytes: bytes, currentPath: currentPath)
                    case .warning(let warnURL, _):
                        // Surface warnings via the progress state's last-warning path for now.
                        if var p = scanProgress {
                            p.lastWarningPath = warnURL.path
                            scanProgress = p
                        }
                    case .finished(let snapshot):
                        session.snapshot = snapshot
                        session.currentRoot = snapshot.rootRef
                        scanProgress = nil
                        addHistory(ScanHistoryEntry(rootURL: url, volumeUUID: volumeUUID, snapshot: snapshot))
                    }
                }
            } catch is CancellationError {
                scanProgress = nil
            } catch {
                scanProgress = nil
                NSLog("Scan failed: %@", String(describing: error))
            }
            activeScanTask = nil
        }
    }

    private func cancelScan() {
        activeScanTask?.cancel()
        scanProgress = nil
    }

    private func addHistory(_ entry: ScanHistoryEntry) {
        history.removeAll { $0.rootURL == entry.rootURL }
        history.insert(entry, at: 0)
        if history.count > settings.maxCachedScans {
            history.removeLast(history.count - settings.maxCachedScans)
        }
    }
}

// MARK: - Detail placeholder + scan progress

struct DetailPlaceholderView: View {
    let onPickFolder: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("MacManage", systemImage: "chart.pie")
        } description: {
            VStack(spacing: 6) {
                Text("Pick a folder or volume to scan.")
                Text("Sidebar lists mounted volumes; pick one to scan it.")
                    .foregroundStyle(.secondary)
                Text("Full Disk Access is needed to scan ~/Library and other protected folders.")
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
        } actions: {
            Button("Scan Folder…", action: onPickFolder)
                .buttonStyle(.borderedProminent)
        }
    }
}

struct ScanProgressState: Equatable {
    var rootURL: URL
    var files: Int
    var bytes: Int64
    var currentPath: String
    var lastWarningPath: String? = nil
}

struct ScanInProgressView: View {
    let progress: ScanProgressState
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            ProgressView()
                .controlSize(.large)
            VStack(spacing: 4) {
                Text("Scanning")
                    .font(.title3.weight(.semibold))
                Text(progress.rootURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: 24) {
                stat("Files", value: "\(progress.files)")
                stat("Size on disk", value: ByteCountFormatter.string(fromByteCount: progress.bytes, countStyle: .file))
            }
            Text(progress.currentPath)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 540)
            if let warned = progress.lastWarningPath {
                Label("Couldn't read: \(warned)", systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 540)
            }
            Button(role: .destructive) { onCancel() } label: {
                Label("Cancel", systemImage: "xmark.circle")
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stat(_ label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Isolates high-frequency `session.deleteProgress` updates to the bottom HUD so SwiftUI
/// does not re-evaluate `RootView` or its table/visualization subviews on every tick.
private struct DeleteStatusOverlay: View {
    let session: ScanSession

    var body: some View {
        if let deleteProgress = session.deleteProgress {
            DeletingToast(
                progress: deleteProgress,
                scanRootPath: session.snapshot?.rootPath ?? ""
            )
            .padding()
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let toast = session.lastTrashSummary {
            TrashSummaryToast(summary: toast) {
                session.lastTrashSummary = nil
            }
            .padding()
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Shown while a delete runs, with a linear progress bar, percentage/item meter, live deletion
/// rate, and the path currently being worked on.
struct DeletingToast: View {
    let progress: DeleteProgress
    let scanRootPath: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
                Text(headline)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if progress.totalTargets > 1 {
                    Text("(\(progress.completedTargets) of \(progress.totalTargets))")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if let percent = progress.percent {
                    Text("\(percent)%")
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }

            if let fraction = progress.fraction {
                ProgressView(value: fraction, total: 1.0)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }

            HStack(spacing: 6) {
                Text(entriesMeterText)
                if let sizeText = sizeMeterText {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(sizeText)
                }
                if let rate = progress.itemsPerSecond {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("\(rate.formatted())/s")
                }
                Spacer(minLength: 0)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            let displayPath = progress.displayPath(relativeTo: scanRootPath)
            if !displayPath.isEmpty {
                Text(displayPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(.separatorColor).opacity(0.5), lineWidth: 0.5)
        )
        .shadow(radius: 8, y: 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var headline: String {
        if progress.totalTargets == 1, let name = progress.singleTargetName, !name.isEmpty {
            return "Deleting \(name)…"
        }
        return progress.totalTargets == 1 ? "Deleting 1 item…" : "Deleting \(progress.totalTargets) items…"
    }

    private var entriesMeterText: String {
        if !progress.hasEntryProgress {
            if progress.totalTargets > 1 {
                return "\(progress.completedTargets.formatted()) / \(progress.totalTargets.formatted()) items"
            }
            return "Deleting…"
        }
        if progress.fraction != nil {
            let unit = progress.estimatedEntries == 1 ? "item" : "items"
            return "\(progress.entriesRemoved.formatted()) / \(progress.estimatedEntries.formatted()) \(unit)"
        }
        let unit = progress.entriesRemoved == 1 ? "item" : "items"
        return "\(progress.entriesRemoved.formatted()) \(unit) removed"
    }

    private var sizeMeterText: String? {
        guard progress.totalBytes > 0 else { return nil }
        let totalText = ListRow.formatBytes(progress.totalBytes)
        if progress.totalTargets > 1 && progress.freedBytes > 0 {
            return "\(ListRow.formatBytes(progress.freedBytes)) / \(totalText)"
        }
        return totalText
    }

    private var accessibilityLabel: String {
        var parts = [headline]
        if let percent = progress.percent {
            parts.append("\(percent) percent")
        }
        parts.append(entriesMeterText)
        if let sizeText = sizeMeterText {
            parts.append(sizeText)
        }
        return parts.joined(separator: ", ")
    }
}

/// The result of the last delete, dismissed by its close button.
struct TrashSummaryToast: View {
    let summary: TrashSummary
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName).foregroundStyle(iconColor)
            Text(summary.headline).font(.callout)
            if let detail = detailText {
                Text(detail)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button { onDismiss() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(radius: 6, y: 2)
        .padding()
    }

    private var detailText: String? {
        guard summary.successCount > 0, summary.freedBytes > 0 else { return nil }
        let freed = ListRow.formatBytes(summary.freedBytes)
        if summary.elapsedSeconds >= 0.5 {
            return "· \(freed) freed in \(Self.formatDuration(summary.elapsedSeconds))"
        }
        return "· \(freed) freed"
    }

    private static func formatDuration(_ seconds: Double) -> String {
        if seconds < 60 {
            return String(format: "%.1fs", seconds)
        }
        let whole = Int(seconds.rounded())
        let mins = whole / 60
        let secs = whole % 60
        return "\(mins)m \(secs)s"
    }

    private var iconName: String {
        if summary.failureCount == 0 { return "trash.fill" }
        return "exclamationmark.triangle.fill"
    }
    private var iconColor: Color {
        if summary.failureCount == 0 { return .secondary }
        return .orange
    }
}

#Preview {
    RootView().frame(width: 1100, height: 700)
}
