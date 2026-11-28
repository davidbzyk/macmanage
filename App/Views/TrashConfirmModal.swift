import SwiftUI
import Scanner
import Visualization

/// Identifiable payload for presenting `TrashConfirmModal` via `.sheet(item:)`. Carrying
/// the refs inside the presentation item hands them to the sheet content atomically.
/// The previous pattern — an `isPresented` Bool plus a separate refs array set in the
/// same transaction — raced sheet construction against the refs write, so the sheet
/// rendered "0 items" from the stale empty array on every attempt.
struct PendingTrash: Identifiable {
    let id = UUID()
    let refs: [NodeRef]
}

/// Confirmation sheet for every delete, even of one item. Deletes are permanent and skip the
/// Trash, so this sheet is the only chance to back out.
struct TrashConfirmModal: View {
    let snapshot: TreeSnapshot
    let refs: [NodeRef]
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "trash")
                    .font(.title)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline)
                        .font(.headline)
                    Text(subheadline)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(previewRefs, id: \.self) { ref in
                    Text(displayName(for: ref))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.body.monospaced())
                }
                if refs.count > previewLimit {
                    Text("… and \(refs.count - previewLimit) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 4)

            HStack {
                Text("This skips the Trash and can't be undone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack {
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.escape)
                Spacer()
                Button(role: .destructive, action: onConfirm) {
                    Text(refs.count == 1 ? "Delete" : "Delete \(refs.count) Items")
                }
                .keyboardShortcut(.defaultAction)
                // Defense in depth: a 0-item destructive action must never be offerable,
                // even if a presentation bug ever hands us an empty payload again.
                .disabled(refs.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var previewLimit: Int { 3 }
    private var previewRefs: [NodeRef] { Array(refs.prefix(previewLimit)) }

    private var headline: String {
        refs.count == 1 ? "Delete 1 item permanently?" : "Delete \(refs.count) items permanently?"
    }

    private var subheadline: String {
        ListRow.formatBytes(totalAllocatedSize) + " will be freed"
    }

    private var totalAllocatedSize: Int64 {
        refs.reduce(0) { sum, ref in
            sum + snapshot.record(at: ref).allocatedSize
        }
    }

    private func displayName(for ref: NodeRef) -> String {
        snapshot.name(snapshot.record(at: ref).nameRef)
    }
}
