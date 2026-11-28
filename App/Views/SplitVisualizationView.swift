import SwiftUI
import Scanner

/// Composition of treemap + list bound to the same `ScanSession`. The pairing is fixed (a
/// generic two-pane container over any two visualizations would be more than this needs). The
/// shared `selection` binding gives both panes the same highlighted node automatically — no
/// explicit cross-wiring needed.
struct SplitVisualizationView: View {
    let session: ScanSession

    var body: some View {
        HSplitView {
            TreemapView(session: session)
                .frame(minWidth: 300)
            HierarchicalListView(session: session)
                .frame(minWidth: 300)
        }
    }
}
