import SwiftUI

/// The treemap's cell colors: a category hue whose saturation and brightness drop with depth,
/// so deeper cells read as quieter.
enum DepthDimming {
    /// - Parameters:
    ///   - hue: the node's category hue (0...1).
    ///   - depth: depth of the node below the current root.
    ///   - isDirectory: directories use the directory saturation/brightness bases; files the file bases.
    ///   - depthFactor: per-level dimming increment (treemap 0.04, sunburst 0.05).
    ///   - cap: maximum dimming applied regardless of depth (treemap 0.3, sunburst 0.35).
    ///   - directorySaturation/directoryBrightness: base S/B for directory nodes at depth 0.
    ///   - fileSaturation/fileBrightness: base S/B for file nodes at depth 0.
    static func color(
        hue: Double,
        depth: Int,
        isDirectory: Bool,
        depthFactor: Double,
        cap: Double,
        directorySaturation: Double,
        directoryBrightness: Double,
        fileSaturation: Double,
        fileBrightness: Double
    ) -> Color {
        let depthDimming = 1.0 - min(Double(depth) * depthFactor, cap)
        if isDirectory {
            return Color(hue: hue, saturation: directorySaturation * depthDimming, brightness: directoryBrightness * depthDimming)
        }
        return Color(hue: hue, saturation: fileSaturation * depthDimming, brightness: fileBrightness * depthDimming)
    }
}
