import Foundation

/// Runs deletes for the UI to `await`. Every delete is permanent (`LiveDeleteBackend`; nothing
/// goes to the Trash), and the "trash" names are historical.
public actor TrashService {
    /// The backend that does the deleting; tests swap in an in-memory one.
    public let backend: any TrashBackend

    /// A service over `backend`, `LiveDeleteBackend` unless a test passes another.
    public init(backend: any TrashBackend = LiveDeleteBackend()) {
        self.backend = backend
    }

    /// Delete a batch of URLs one after another, returning one outcome per URL in input order.
    /// Runs on a GCD thread, since a big folder can block for minutes; a failure does not stop it.
    public func trash(_ urls: [URL]) async -> [TrashOutcome] {
        let backend = backend
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: urls.map(backend.trash)) }
        }
    }
}

/// The one operation a delete backend provides, so tests can run without touching the disk.
public protocol TrashBackend: Sendable {
    /// Delete `url` and everything under it, returning what happened.
    func trash(_ url: URL) -> TrashOutcome
}
