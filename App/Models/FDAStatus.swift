import Foundation

/// Full Disk Access probe. There is no public API to query TCC directly; the community-
/// established technique is to attempt a `stat` on a known protected path and treat
/// `EACCES`/`EPERM` as "not granted". We probe `~/Library/Mail/V10` which exists on
/// virtually every macOS install and requires FDA to read.
///
/// `nonisolated` + value-typed, so views and models can call it from any concurrency domain.
public enum FDAStatus: Sendable, Equatable {
    case granted
    case notGranted
    case unknown

    /// Synchronous probe. Cheap (single `stat` syscall); safe to call from any thread.
    public static func check() -> FDAStatus {
        let home = NSHomeDirectory()
        // Mail data is gated by FDA. If the directory doesn't exist (e.g. user never set
        // up Mail.app), fall back to `~/Library/Safari`, which is also gated.
        let candidates = [
            home + "/Library/Mail/V10",
            home + "/Library/Safari",
            home + "/Library/Application Support/com.apple.TCC",
        ]
        for path in candidates {
            switch probe(path) {
            case .granted: return .granted
            case .notGranted: return .notGranted
            case .unknown: continue
            }
        }
        return .unknown
    }

    /// Returns `.granted` if we could `stat` the path; `.notGranted` if `EPERM`/`EACCES`;
    /// `.unknown` for any other condition (file missing, etc.) so the caller can try
    /// another candidate.
    private static func probe(_ path: String) -> FDAStatus {
        // `stat` the symbol disambiguates struct from function. Use NSFileManager's
        // permission check which abstracts the stat call.
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: path, isDirectory: &isDir) {
            return .unknown
        }
        if fm.isReadableFile(atPath: path) {
            return .granted
        }
        return .notGranted
    }
}
