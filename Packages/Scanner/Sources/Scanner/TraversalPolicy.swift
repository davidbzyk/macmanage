import Foundation

/// Where this Mac's data volume is mounted and which folders firmlink into it, so a scan of `/`
/// doesn't count `/Users` and the rest a second time under `/System/Volumes/Data`.
public struct VolumeLayout: Sendable, Equatable {
    /// Where the data volume is mounted. Empty when there is no split layout.
    public var dataVolumePath: String
    /// Folders on the data volume (relative to its root) that firmlinks already expose
    /// elsewhere under `/`.
    public var firmlinkTargets: [String]

    /// A layout with the data volume at `dataVolumePath` and the given firmlinked folders.
    public init(dataVolumePath: String, firmlinkTargets: [String]) {
        self.dataVolumePath = dataVolumePath
        self.firmlinkTargets = firmlinkTargets
    }

    /// No split layout: every mount point is treated alike.
    public static let none = VolumeLayout(dataVolumePath: "", firmlinkTargets: [])

    /// This Mac's layout, read from `/usr/share/firmlinks` (lines of `<path>\t<target>`).
    public static let current: VolumeLayout = {
        guard let text = try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8) else {
            return .none
        }
        let targets = text.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(separator: "\t")
            return fields.count == 2 ? String(fields[1]) : nil
        }
        return VolumeLayout(dataVolumePath: "/System/Volumes/Data", firmlinkTargets: targets)
    }()
}

/// Where one scan may go. Other volumes get a zero-size record and aren't entered; scanning `/`
/// enters the data volume once, skipping the folders its firmlinks already counted.
struct TraversalPolicy: Sendable {
    /// What the walk does with one directory.
    enum Decision: Equatable {
        /// Record it and list its contents.
        case enter
        /// Record it at size 0, flagged as another volume, without listing it.
        case recordOnly
        /// Leave it out: the walk counts the same folder under another path.
        case skip
    }

    /// Mount points the walk enters anyway.
    let enterableMountPoints: Set<String>
    /// Paths neither entered nor recorded.
    let excludedPaths: Set<String>

    /// The policy for a scan rooted at `rootPath` on a Mac with `layout`.
    init(rootPath: String, layout: VolumeLayout) {
        guard rootPath == "/", !layout.dataVolumePath.isEmpty else {
            enterableMountPoints = []
            excludedPaths = []
            return
        }
        enterableMountPoints = [layout.dataVolumePath]
        excludedPaths = Set(layout.firmlinkTargets.map { layout.dataVolumePath + "/" + $0 })
    }

    /// What to do with the directory at `path`.
    func decision(for path: String, isMountPoint: Bool) -> Decision {
        if excludedPaths.contains(path) { return .skip }
        if isMountPoint && !enterableMountPoints.contains(path) { return .recordOnly }
        return .enter
    }
}

/// Folder names macOS shows as one document or app. The scan walks them for their real size;
/// the finders treat each as one item and never suggest files inside.
enum PackageNames {
    static let extensions: Set<String> = [
        "app", "appex", "bundle", "component", "framework", "kext", "mdimporter", "plugin",
        "prefpane", "qlgenerator", "saver", "xpc", "systemextension",
        "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band",
        "rtfd", "pages", "numbers", "key", "xcodeproj", "xcworkspace", "playground", "xcarchive",
        "dsym", "docarchive", "sparsebundle", "pkg", "mpkg", "vst", "vst3", "aaxplugin",
    ]

    /// Whether a folder called `name` is a package, judged by its extension the way Finder does.
    static func isPackage(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return extensions.contains(name[name.index(after: dot)...].lowercased())
    }
}
