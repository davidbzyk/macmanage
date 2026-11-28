import Foundation

#if canImport(AppKit)
import AppKit
#endif

/// Protocol-driven volume enumeration. `LiveVolumeProvider` wraps `FileManager` +
/// `NSWorkspace`; `MockVolumeProvider` lets tests inject fixtures.
public protocol VolumeProvider: Sendable {
    /// Snapshot of currently-mounted volumes.
    func currentVolumes() async -> [VolumeInfo]

    /// Mount/unmount stream. Lifetime is the provider's lifetime; callers consume with
    /// `for await event in provider.events { ... }`.
    var events: AsyncStream<VolumeEvent> { get }
}

#if canImport(AppKit)

/// Production provider. Listens to `NSWorkspace.didMount/.didUnmount` notifications and
/// republishes them as `VolumeEvent` values over an `AsyncStream`.
public final class LiveVolumeProvider: VolumeProvider, @unchecked Sendable {
    public let events: AsyncStream<VolumeEvent>
    private let continuation: AsyncStream<VolumeEvent>.Continuation
    private let mountObserver: NSObjectProtocol
    private let unmountObserver: NSObjectProtocol

    public init() {
        var capturedContinuation: AsyncStream<VolumeEvent>.Continuation!
        self.events = AsyncStream { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation

        let nc = NSWorkspace.shared.notificationCenter
        let cont = capturedContinuation!
        self.mountObserver = nc.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: nil
        ) { note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            if let info = Self.makeInfo(from: url) {
                cont.yield(.mounted(info))
            }
        }
        self.unmountObserver = nc.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: nil
        ) { note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            cont.yield(.unmounted(url))
        }
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(mountObserver)
        NSWorkspace.shared.notificationCenter.removeObserver(unmountObserver)
        continuation.finish()
    }

    public func currentVolumes() async -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeIsRemovableKey,
            .volumeIsLocalKey,
            .volumeUUIDStringKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }
        return urls.compactMap(Self.makeInfo(from:))
    }

    static func makeInfo(from url: URL) -> VolumeInfo? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeIsRemovableKey,
            .volumeIsLocalKey,
            .volumeUUIDStringKey,
        ]
        do {
            let v = try url.resourceValues(forKeys: keys)
            return VolumeInfo(
                url: url,
                name: v.volumeName ?? url.lastPathComponent,
                totalBytes: v.volumeTotalCapacity.map(Int64.init),
                availableBytes: v.volumeAvailableCapacity.map(Int64.init),
                isRemovable: v.volumeIsRemovable ?? false,
                isLocal: v.volumeIsLocal ?? true,
                uuid: v.volumeUUIDString
            )
        } catch {
            // Surface minimal info even when the resource-values fetch fails.
            return VolumeInfo(
                url: url,
                name: url.lastPathComponent,
                totalBytes: nil,
                availableBytes: nil,
                isRemovable: false,
                isLocal: true,
                uuid: nil
            )
        }
    }
}

#endif

/// Test-only in-memory provider. The fixture controls both `currentVolumes()` results and
/// the stream of mount/unmount events. Lets us assert sidebar refresh behavior without
/// touching real filesystem state.
public final class MockVolumeProvider: VolumeProvider, @unchecked Sendable {
    public var fixtureVolumes: [VolumeInfo]
    public let events: AsyncStream<VolumeEvent>
    private let continuation: AsyncStream<VolumeEvent>.Continuation

    public init(fixtureVolumes: [VolumeInfo] = []) {
        self.fixtureVolumes = fixtureVolumes
        var captured: AsyncStream<VolumeEvent>.Continuation!
        self.events = AsyncStream { c in captured = c }
        self.continuation = captured
    }

    public func currentVolumes() async -> [VolumeInfo] {
        fixtureVolumes
    }

    /// Synthesize a mount event (test driver).
    public func emitMount(_ volume: VolumeInfo) {
        fixtureVolumes.append(volume)
        continuation.yield(.mounted(volume))
    }

    /// Synthesize an unmount event (test driver).
    public func emitUnmount(_ url: URL) {
        fixtureVolumes.removeAll { $0.url == url }
        continuation.yield(.unmounted(url))
    }

    public func finish() {
        continuation.finish()
    }
}
