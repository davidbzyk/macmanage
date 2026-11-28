import Foundation
import Darwin
import CRemoveFile
import os

/// Production backend: deletes each item for good with `removefile`, the call under `rm -rf`,
/// spreading a large folder's contents across `workers` threads. Nothing goes to the Trash.
public struct LiveDeleteBackend: TrashBackend {
    /// Threads deleting at once. Best of two runs on a 200k-file tree (2026-11-20): 1 thread 21.9 s,
    /// 4 threads 14.7 s, 8 15.6 s, 16 22.6 s; `/bin/rm -rf` 34.1 s, `removeItem` 24.9 s.
    public static let workers = 4

    /// The current user's home folder, which `refusal(forPath:home:)` protects.
    let home: String

    /// A backend that protects `home`, the current user's home folder unless a test passes one.
    public init(home: String = NSHomeDirectory()) {
        self.home = Self.realPath(home) ?? home
    }

    /// Deletes `url` and everything under it, or refuses with the reason `refusal` gives.
    /// Symlinks are removed, never followed.
    public func trash(_ url: URL) -> TrashOutcome {
        let path = url.standardizedFileURL.path
        // Check the real location too, so a symlinked parent cannot slip a protected folder past.
        let real = Self.realPath(url.deletingLastPathComponent().path).map { $0 + "/" + url.lastPathComponent }
        if let reason = Self.refusal(forPath: path, home: home) ?? real.flatMap({ Self.refusal(forPath: $0, home: home) }) {
            return TrashOutcome(originalURL: url, result: .failure(reason: .refused, localizedDescription: reason))
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { return Self.failure(url, errno, isFolder: false) }
        let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
        let firstError = isFolder ? Self.removeAll(Self.workItems(under: path)) : nil
        let state = removefile_state_alloc()
        defer { removefile_state_free(state) }
        if removefile(path, state, removefile_flags_t(REMOVEFILE_RECURSIVE)) != 0 {
            return Self.failure(url, firstError ?? errno, isFolder: isFolder)
        }
        return TrashOutcome(originalURL: url, result: .success)
    }

    /// Why `path` must not be deleted, or nil when it may be. Refuses `/` and its children, `/System`,
    /// disks, every `/Users` home, and `home` wherever it lives, with its Library and every folder above it.
    public static func refusal(forPath path: String, home: String) -> String? {
        guard path.hasPrefix("/") else { return "Not an absolute path." }
        // A scan of `/` reaches user files through the Data volume; check them by their usual path.
        var parts = path.split(separator: "/").map(String.init)
        if parts.starts(with: ["System", "Volumes", "Data"]) { parts.removeFirst(3) }
        let normal = "/" + parts.joined(separator: "/")
        let homeParts = home.split(separator: "/").map(String.init)
        switch true {
        case parts.count <= 1: return "\(normal) is a top-level system folder."
        case parts.first == "System": return "\(normal) is part of macOS."
        case parts.count == 2 && parts[0] == "Volumes": return "\(normal) is a whole disk."
        case parts.count == 2 && parts[0] == "Users": return "\(normal) is a home folder."
        case homeParts.starts(with: parts): return "\(normal) holds this account's home folder."
        case parts == homeParts + ["Library"]: return "\(normal) holds this account's settings."
        default: return nil
        }
    }

    /// The paths to hand out to workers: `root`'s contents, expanded a level at a time until
    /// there are enough items to keep every worker busy or no folders are left to open.
    static func workItems(under root: String) -> [String] {
        var items = children(of: root)
        while items.count < workers * 8 {
            let folders = items.filter(isFolder)
            if folders.isEmpty { break }
            items = items.filter { !isFolder($0) } + folders.flatMap(children(of:))
        }
        return items
    }

    /// Deletes `items` on `workers` threads and returns the first errno seen, or nil when all
    /// went. Leftover empty folders go with the final `removefile` of the root.
    static func removeAll(_ items: [String]) -> Int32? {
        let shared = OSAllocatedUnfairLock(initialState: (next: 0, firstError: Int32?.none))
        DispatchQueue.concurrentPerform(iterations: min(workers, items.count)) { _ in
            let state = removefile_state_alloc()
            defer { removefile_state_free(state) }
            while true {
                let index = shared.withLock { s in defer { s.next += 1 }; return s.next }
                guard index < items.count else { return }
                if removefile(items[index], state, removefile_flags_t(REMOVEFILE_RECURSIVE)) != 0 {
                    let code = errno
                    shared.withLock { s in if s.firstError == nil { s.firstError = code } }
                }
            }
        }
        return shared.withLock { $0.firstError }
    }

    /// The full paths of the entries in `folder`, or none when it cannot be listed.
    static func children(of folder: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.map { folder + "/" + $0 }
    }

    /// `path` with every symlink in it resolved, or nil when it does not exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether `path` is a real folder; a symlink to a folder is not one.
    static func isFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// A failure outcome for `code`. A folder that failed part way may already be partly gone.
    static func failure(_ url: URL, _ code: Int32, isFolder: Bool) -> TrashOutcome {
        let reason: TrashFailureReason
        switch code {
        case ENOENT: reason = .noSuchFile
        case EACCES, EPERM: reason = .permissionDenied
        case EROFS: reason = .readOnly
        default: reason = .other
        }
        let text = String(cString: strerror(code)) + (isFolder ? ". Some of it may already be deleted." : ".")
        return TrashOutcome(originalURL: url, result: .failure(reason: reason, localizedDescription: text))
    }
}
