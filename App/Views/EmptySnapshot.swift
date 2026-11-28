import Scanner

/// Shared empty `TreeSnapshot` used as the fallback when a session has no snapshot yet.
/// Allocating a fresh `TreeStore().freeze()` on every SwiftUI `body` evaluation is wasteful;
/// the empty snapshot is immutable and value-typed, so one shared instance is safe to reuse.
enum EmptySnapshot {
    static let shared: TreeSnapshot = TreeStore().freeze()
}
