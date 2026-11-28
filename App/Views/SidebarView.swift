import SwiftUI
import Scanner

/// Sidebar in the `NavigationSplitView`. Lists mounted volumes (from VolumeProvider) and
/// scan history (LRU-evicted to AppSettings.maxCachedScans). Picking a volume kicks off
/// a scan; picking a history entry switches to that cached scan without re-scanning
/// (the "Scan Folder…" button below the volumes lets the user pick any other folder).
struct SidebarView: View {
    let session: ScanSession
    @Binding var volumes: [VolumeInfo]
    @Binding var history: [ScanHistoryEntry]
    let onScanVolume: (VolumeInfo) -> Void
    let onSelectHistory: (ScanHistoryEntry) -> Void
    let onPickFolder: () -> Void

    var body: some View {
        List {
            Section("Volumes") {
                if volumes.isEmpty {
                    Text("No volumes")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                } else {
                    ForEach(volumes) { volume in
                        Button {
                            onScanVolume(volume)
                        } label: {
                            VolumeRowView(volume: volume)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button {
                    onPickFolder()
                } label: {
                    Label("Scan Folder…", systemImage: "folder.badge.plus")
                        .font(.callout)
                }
                .buttonStyle(.plain)
                .padding(.vertical, 4)
            }

            if !history.isEmpty {
                Section("Recent Scans") {
                    ForEach(history) { entry in
                        Button {
                            onSelectHistory(entry)
                        } label: {
                            HStack {
                                Image(systemName: "clock")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.rootURL.lastPathComponent)
                                        .font(.callout)
                                    Text(entry.scannedAt.formatted(.relative(presentation: .named)))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

struct VolumeRowView: View {
    let volume: VolumeInfo

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: volume.isRemovable ? "externaldrive" : "internaldrive")
                .foregroundStyle(volume.isRemovable ? .blue : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(volume.name)
                    .font(.callout)
                    .lineLimit(1)
                if let avail = volume.availableBytes, let total = volume.totalBytes {
                    let availFmt = ByteCountFormatter.string(fromByteCount: avail, countStyle: .file)
                    let totalFmt = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    Text("\(availFmt) free of \(totalFmt)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("—")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
