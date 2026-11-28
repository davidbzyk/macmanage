import Foundation
import SwiftUI

/// `UserDefaults`-backed app preferences. Lightweight typed wrappers around `@AppStorage`
/// so views can bind directly. Currently holds: default visualization mode, max cached
/// scans LRU cap, and a flag indicating the FDA first-run was completed/skipped.
@MainActor
@Observable
public final class AppSettings {
    public static let shared = AppSettings()

    /// User's chosen default visualization. Restored on launch.
    public var defaultVisualization: VisualizationMode {
        didSet {
            UserDefaults.standard.set(defaultVisualization.rawValue, forKey: Keys.defaultVisualization)
        }
    }

    /// LRU cap for `RootView`'s scan history. Memory budget at 5 × 320 MB ≈ 1.6 GB worst case
    /// per `docs/Architecture.md`. Not exposed in the Settings window.
    public var maxCachedScans: Int {
        didSet {
            UserDefaults.standard.set(maxCachedScans, forKey: Keys.maxCachedScans)
        }
    }

    /// True once the user has either granted FDA or explicitly tapped "Skip for now"
    /// in the first-run view. Drives whether `FirstRunFDAView` re-appears on next launch.
    public var fdaSetupCompleted: Bool {
        didSet {
            UserDefaults.standard.set(fdaSetupCompleted, forKey: Keys.fdaSetupCompleted)
        }
    }

    private init() {
        let savedMode = UserDefaults.standard.string(forKey: Keys.defaultVisualization)
        self.defaultVisualization = savedMode
            .flatMap { VisualizationMode(rawValue: $0) }
            ?? .list
        let savedMax = UserDefaults.standard.integer(forKey: Keys.maxCachedScans)
        self.maxCachedScans = savedMax > 0 ? savedMax : 5
        self.fdaSetupCompleted = UserDefaults.standard.bool(forKey: Keys.fdaSetupCompleted)
    }

    enum Keys {
        static let defaultVisualization = "macmanage.defaultVisualization"
        static let maxCachedScans = "macmanage.maxCachedScans"
        static let fdaSetupCompleted = "macmanage.fdaSetupCompleted"
    }
}
