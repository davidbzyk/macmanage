import Testing
import Foundation
@testable import Scanner

@Suite("VolumeProvider — fixture-driven mount/unmount semantics")
struct VolumeProviderTests {

    @Test("MockVolumeProvider returns fixture list")
    func mockFixtureList() async {
        let v1 = VolumeInfo(
            url: URL(fileURLWithPath: "/"),
            name: "Macintosh HD",
            totalBytes: 1_000_000_000_000, availableBytes: 600_000_000_000,
            isRemovable: false, isLocal: true, uuid: "uuid-1"
        )
        let provider = MockVolumeProvider(fixtureVolumes: [v1])
        let result = await provider.currentVolumes()
        #expect(result.map(\.name) == ["Macintosh HD"])
    }

    @Test("Mount event yields a VolumeEvent.mounted with the new volume")
    func mountEvent() async {
        let provider = MockVolumeProvider()
        let usb = VolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/USB"),
            name: "USB",
            totalBytes: 8_000_000_000, availableBytes: 4_000_000_000,
            isRemovable: true, isLocal: true, uuid: "uuid-usb"
        )

        let collected: Task<VolumeEvent?, Never> = Task {
            for await event in provider.events {
                return event
            }
            return nil
        }
        // Emit shortly after subscribing.
        try? await Task.sleep(for: .milliseconds(5))
        provider.emitMount(usb)
        let received = await collected.value
        if case .mounted(let info) = received {
            #expect(info.name == "USB")
        } else {
            Issue.record("expected .mounted, got \(String(describing: received))")
        }
        provider.finish()
    }

    @Test("Unmount event yields a VolumeEvent.unmounted for the URL")
    func unmountEvent() async {
        let usb = VolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/USB"),
            name: "USB",
            totalBytes: nil, availableBytes: nil,
            isRemovable: true, isLocal: true, uuid: nil
        )
        let provider = MockVolumeProvider(fixtureVolumes: [usb])

        let collected: Task<VolumeEvent?, Never> = Task {
            for await event in provider.events {
                return event
            }
            return nil
        }
        try? await Task.sleep(for: .milliseconds(5))
        provider.emitUnmount(usb.url)
        let received = await collected.value
        if case .unmounted(let url) = received {
            #expect(url == usb.url)
        } else {
            Issue.record("expected .unmounted, got \(String(describing: received))")
        }
        // After unmount, the fixture list should no longer contain it.
        let remaining = await provider.currentVolumes()
        #expect(remaining.isEmpty)
        provider.finish()
    }

    @Test("VolumeInfo.isRoot detects the root volume")
    func rootDetection() {
        let root = VolumeInfo(url: URL(fileURLWithPath: "/"), name: "MacHD", totalBytes: nil, availableBytes: nil, isRemovable: false, isLocal: true, uuid: nil)
        let usb = VolumeInfo(url: URL(fileURLWithPath: "/Volumes/USB"), name: "USB", totalBytes: nil, availableBytes: nil, isRemovable: true, isLocal: true, uuid: nil)
        #expect(root.isRoot)
        #expect(!usb.isRoot)
    }

    @Test("LiveVolumeProvider returns at least one volume on a real machine")
    func liveProviderHasVolumes() async {
        let provider = LiveVolumeProvider()
        let volumes = await provider.currentVolumes()
        // Every Mac has at least the root volume `/`.
        #expect(!volumes.isEmpty, "LiveVolumeProvider should return at least one volume on macOS")
        #expect(volumes.contains { $0.isRoot }, "root volume `/` should be in the list")
    }
}
