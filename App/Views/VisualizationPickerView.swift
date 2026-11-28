import SwiftUI

/// Segmented control for switching among the visualizations: List, Treemap, Sunburst and Split.
struct VisualizationPickerView: View {
    @Binding var mode: VisualizationMode

    var body: some View {
        HStack {
            Picker("Visualization", selection: $mode) {
                ForEach(VisualizationMode.allCases) { m in
                    Label(m.label, systemImage: m.systemImage).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)
            Spacer()
        }
    }
}
