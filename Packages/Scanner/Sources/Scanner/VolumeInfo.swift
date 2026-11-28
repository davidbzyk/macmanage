import Foundation

/// Sendable description of one mounted volume. Built by `VolumeProvider` from
/// `FileManager.mountedVolumeURLs`. `nil` capacities indicate the resource-values fetch
/// failed (rare permission case) — the UI displays "—".
public struct VolumeInfo: Sendable, Equatable, Identifiable {
    public var id: URL { url }
    public let url: URL
    public let name: String
    public let totalBytes: Int64?
    public let availableBytes: Int64?
    public let isRemovable: Bool
    public let isLocal: Bool
    public let uuid: String?

    public init(
        url: URL,
        name: String,
        totalBytes: Int64?,
        availableBytes: Int64?,
        isRemovable: Bool,
        isLocal: Bool,
        uuid: String?
    ) {
        self.url = url
        self.name = name
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.isRemovable = isRemovable
        self.isLocal = isLocal
        self.uuid = uuid
    }

    /// `true` when this is the root volume (`/`).
    public var isRoot: Bool { url.path == "/" || url.path == "" }
}

/// Mount/unmount event for `VolumeProvider.events`.
public enum VolumeEvent: Sendable, Equatable {
    case mounted(VolumeInfo)
    case unmounted(URL)
}
