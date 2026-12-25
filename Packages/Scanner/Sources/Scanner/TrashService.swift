import Foundation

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
    /// A failure does not stop the batch.
    public func trash(_ urls: [URL]) async -> [TrashOutcome] {
        var finalOutcomes: [TrashOutcome] = []
        for await event in trashStream(urls) {
            if case .finished(let outcomes) = event {
                finalOutcomes = outcomes
            }
        }
        return finalOutcomes
    }

    /// Delete a batch of URLs off the main thread, streaming live progress and per-item
    /// completion events before ending with `.finished(outcomes)` in input order.
    public nonisolated func trashStream(_ urls: [URL]) -> AsyncStream<TrashEvent> {
        let backend = backend
        return AsyncStream { continuation in
            // Run on a plain thread rather than Swift's cooperative pool: deleting large trees
            // blocks on filesystem syscalls and coordinates its own worker threads.
            let thread = Thread {
                let outcomes = backend.trashBatch(
                    urls,
                    onProgress: { update in
                        continuation.yield(.progress(update))
                    },
                    onItemFinished: { index, outcome in
                        continuation.yield(.itemFinished(index: index, outcome: outcome))
                    }
                )
                continuation.yield(.finished(outcomes))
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

    /// Delete a batch of `urls`, invoking `onProgress` periodically and `onItemFinished` as each
    /// top-level target completes. Returns one outcome per URL in input order.
    func trashBatch(
        _ urls: [URL],
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome]
}

public extension TrashBackend {
    /// Default sequential batch implementation for simple or mock backends.
    func trashBatch(
        _ urls: [URL],
        onProgress: @escaping @Sendable (TrashProgressUpdate) -> Void,
        onItemFinished: @escaping @Sendable (Int, TrashOutcome) -> Void
    ) -> [TrashOutcome] {
        var outcomes: [TrashOutcome] = []
        outcomes.reserveCapacity(urls.count)
        for (index, url) in urls.enumerated() {
            let outcome = trash(url)
            outcomes.append(outcome)
            onItemFinished(index, outcome)
            onProgress(TrashProgressUpdate(
                entriesRemoved: index + 1,
                completedTargets: index + 1,
                totalTargets: urls.count,
                currentPath: url.path
            ))
        }
        return outcomes
    }
}
