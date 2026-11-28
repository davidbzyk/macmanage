import Foundation

/// Events from `ScanEngine.scan(root:)`, produced on worker threads and read on `@MainActor`.
/// The stream ends after `.finished`, on cancellation, or on error.
public enum ScanProgress: Sendable {
    /// Sent once at the start of a scan with the chosen root URL.
    case started(rootURL: URL)

    /// Counters, yielded every few thousand entries or ~200 ms. No tree: totals are final only at
    /// the end, and copying a partial tree several times a second cost more memory than the tree.
    case progress(filesScanned: Int,
                  bytesScanned: Int64,
                  currentPath: String)

    /// Non-fatal warning: a directory couldn't be listed. The scan continues; the directory
    /// is recorded with `NodeFlags.isUnreadable` and no children.
    case warning(url: URL, reason: ScanWarning)

    /// Final snapshot; the stream finishes immediately after.
    case finished(snapshot: TreeSnapshot)
}

/// Specific reasons surfaced via `ScanProgress.warning`. Kept narrow and stable so the UI
/// can map them to localizable messages without parsing free-form strings.
public enum ScanWarning: Sendable, Equatable {
    case permissionDenied
    case unreadable
    case resourceValuesUnavailable
    case other(String)

    /// Map a listing error to a warning.
    public init(_ error: any Error) {
        if let posix = error as? POSIXError {
            switch posix.code {
            case .EACCES, .EPERM: self = .permissionDenied
            case .ENOENT, .ENOTDIR, .EIO: self = .unreadable
            default: self = .other("errno \(posix.code.rawValue)")
            }
            return
        }
        let nserr = error as NSError
        if nserr.domain == NSCocoaErrorDomain {
            switch nserr.code {
            case NSFileReadNoPermissionError: self = .permissionDenied
            case NSFileReadUnknownError, NSFileReadCorruptFileError: self = .unreadable
            default: self = .other("\(nserr.domain) #\(nserr.code)")
            }
            return
        }
        self = .other(String(describing: error))
    }
}
