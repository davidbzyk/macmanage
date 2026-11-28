import Foundation

/// Per-item result of a delete. `TrashService.trash(_:)` returns one per requested URL, and
/// the caller walks them to mark deleted rows and build the summary toast.
public struct TrashOutcome: Sendable, Equatable {
    /// The path that was asked to be deleted.
    public let originalURL: URL
    /// Whether it went, and why not when it did not.
    public let result: TrashResult

    /// An outcome for `originalURL`.
    public init(originalURL: URL, result: TrashResult) {
        self.originalURL = originalURL
        self.result = result
    }

    /// Whether the item was deleted.
    public var isSuccess: Bool {
        if case .success = result { return true } else { return false }
    }
}

/// What happened to one item.
public enum TrashResult: Sendable, Equatable {
    /// The item and everything under it are gone for good.
    case success

    /// The item was not deleted, or only partly. Keeps the system's message for display.
    case failure(reason: TrashFailureReason, localizedDescription: String)
}

/// Why a delete failed, in categories the UI can word.
public enum TrashFailureReason: Sendable, Equatable {
    /// File no longer exists at the requested path (deleted out of band).
    case noSuchFile
    /// The account lacks permission to remove the item or something inside it.
    case permissionDenied
    /// The safety guard refused the path, such as a home folder or a whole disk.
    case refused
    /// Read-only volume, so nothing on it can be deleted.
    case readOnly
    /// Any other failure. Inspect `localizedDescription` for detail.
    case other
}
