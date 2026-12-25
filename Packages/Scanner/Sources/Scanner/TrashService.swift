import Foundation
import os

/// Runs deletes for the UI to `await` or observe as a live stream. Every delete is permanent
/// (`LiveDeleteBackend`; nothing goes to the Trash), and the "trash" names are historical.
public actor TrashService {
    /// The backend that does the deleting; tests swap in an in-memory one.
    public let backend: any TrashBackend

    /// A service over `backend`, `LiveDeleteBackend` unless a test passes another.
    public init(backend: any TrashBackend = LiveDeleteBackend()) {
        self.backend = backend
    }

    /// Delete a batch of URLs off the main thread, returning one outcome per URL in input order.
    /// A failure does not stop the batch, and task cancellation does not truncate the returned
    /// outcomes array before the delete finishes.
    public func trash(_ urls: [URL]) async -> [TrashOutcome] {
        let backend = backend
        return await withCheckedContinuation { done in
            let thread = Thread {
                let outcomes = backend.trashBatch(
                    urls,
                    isCancelled: { false },
                    onProgress: { _ in },
                    onItemFinished: { _, _ in }
                )
                done.resume(returning: outcomes)
            }
            thread.name = "MacManage delete"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    /// Delete a batch of URLs off the main thread, streaming live progress and per-item
    /// completion events before ending with `.finished(outcomes)` in input order.
    ///
    /// Cancelling the consuming task stops the stream and signals the backend cooperatively so
    /// remaining work halts instead of continuing invisibly; `.finished` is emitted only when the
    /// batch runs to completion without cancellation.
    public nonisolated func trashStream(_ urls: [URL]) -> AsyncStream<TrashEvent> {
        let backend = backend
        return AsyncStream { continuation in
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            continuation.onTermination = { @Sendable _ in
                cancelled.withLock { $0 = true }
            }
            // Run on a plain thread rather than Swift's cooperative pool: deleting large trees
            // blocks on filesystem syscalls and coordinates its own worker threads.
            let thread = Thread {
                let isCancelled: @Sendable () -> Bool = { cancelled.withLock { $0 } }
                let outcomes = backend.trashBatch(
                    urls,
                    isCancelled: isCancelled,
                    onProgress: { update in
                        if !isCancelled() {
                            continuation.yield(.progress(update))
                        }
                    },
                    onItemFinished: { index, outcome in
                        if !isCancelled() {
                            continuation.yield(.itemFinished(index: index, outcome: outcome))
                        }
                    }
                )
                if !isCancelled() {
                    continuation.yield(.finished(outcomes))
                }
                continuation.finish()
            }
            thread.name = "MacManage delete"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }
}

/// The operations a delete backend provides, so tests can run without touching the disk.
public protocol TrashBackend: Sendable {
    /// Delete `url` and everything under it, returning what happened.
    func trash(_ url: URL) -> TrashOutcome

    /// Delete a batch of `urls`, checking `isCancelled` cooperatively, invoking `onProgress`
    /// periodically, and invoking `onItemFinished` as each top-level target completes. Returns
    /// one outcome per completed URL in input order (all URLs when not cancelled).
    func trashBatch(
        _ urls: [URL],
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome]
}

public extension TrashBackend {
    /// Default sequential batch implementation for simple or mock backends. Omits per-entry
    /// progress counts (`entriesRemoved: nil`) since single-target `trash(_:)` cannot observe
    /// nested filesystem entry counts.
    func trashBatch(
        _ urls: [URL],
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        var outcomes: [TrashOutcome] = []
        outcomes.reserveCapacity(urls.count)
        for (index, url) in urls.enumerated() {
            if isCancelled() { break }
            let outcome = trash(url)
            outcomes.append(outcome)
            onItemFinished(index, outcome)
            onProgress(TrashProgressUpdate(
                entriesRemoved: nil,
                completedTargets: index + 1,
                totalTargets: urls.count,
                currentPath: url.path
            ))
        }
        return outcomes
    }

    /// Convenience non-cancellable batch delete.
    func trashBatch(
        _ urls: [URL],
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        trashBatch(
            urls,
            isCancelled: { false },
            onProgress: onProgress,
            onItemFinished: onItemFinished
        )
    }
}
