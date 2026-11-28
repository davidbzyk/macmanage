import SwiftUI
import Scanner
import Visualization

/// Breadcrumb row showing the path from the scan root to `currentRoot`. Each segment
/// is clickable — tapping jumps the current root back to that ancestor. The last segment
/// (the active root) is rendered in primary color and not clickable.
struct BreadcrumbView: View {
    let snapshot: TreeSnapshot
    @Binding var currentRoot: NodeRef

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                let segments = HierarchicalListModel.breadcrumb(from: currentRoot, in: snapshot)
                ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    if index == segments.count - 1 {
                        Text(segment.name)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Button {
                            currentRoot = segment.nodeRef
                        } label: {
                            Text(segment.name)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Go to \(segment.name)")
                    }
                }
            }
        }
    }
}
