import Foundation

public enum VisualizationMode: String, CaseIterable, Identifiable, Sendable {
    case list, treemap, sunburst, split
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .list: return "List"
        case .treemap: return "Treemap"
        case .sunburst: return "Sunburst"
        case .split: return "Split"
        }
    }
    public var systemImage: String {
        switch self {
        case .list: return "list.bullet"
        case .treemap: return "square.grid.3x3.square"
        case .sunburst: return "chart.pie"
        case .split: return "rectangle.split.2x1"
        }
    }
}

public enum DetailTab: String, CaseIterable, Identifiable, Sendable {
    case visualize, duplicates, staleFiles, largeFiles
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .visualize: return "Visualize"
        case .duplicates: return "Duplicates"
        case .staleFiles: return "Stale"
        case .largeFiles: return "Large Files"
        }
    }
    public var systemImage: String {
        switch self {
        case .visualize: return "chart.pie"
        case .duplicates: return "doc.on.doc"
        case .staleFiles: return "clock.arrow.circlepath"
        case .largeFiles: return "scalemass"
        }
    }
}
