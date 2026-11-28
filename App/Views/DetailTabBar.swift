import SwiftUI

/// Detail-column tab bar — switches between the visualization view (which has its own
/// inner picker for list/treemap/sunburst/split) and the three cleanup-intelligence tabs.
struct DetailTabBar: View {
    @Binding var detailTab: DetailTab

    var body: some View {
        HStack {
            Picker("Detail", selection: $detailTab) {
                ForEach(DetailTab.allCases) { tab in
                    Label(tab.label, systemImage: tab.systemImage).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            Spacer()
        }
    }
}
