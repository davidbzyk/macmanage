import Testing
import Foundation
@testable import Scanner

@Suite("InodeDedup — first-seen-wins hardlink dedup")
struct InodeDedupTests {

    @Test("First sighting of a file counts; later sightings skip")
    func firstSeenWins() {
        let dedup = InodeDedup()
        let a = HardlinkKey(deviceID: 1, fileID: 42)
        #expect(dedup.shouldCount(a) == .count)
        #expect(dedup.shouldCount(a) == .skipForTotals)
        #expect(dedup.shouldCount(a) == .skipForTotals)
        #expect(dedup.uniqueCount == 1)
    }

    @Test("Distinct files each count independently")
    func distinctIdentifiers() {
        let dedup = InodeDedup()
        let a = HardlinkKey(deviceID: 1, fileID: 1)
        let b = HardlinkKey(deviceID: 1, fileID: 2)
        let c = HardlinkKey(deviceID: 1, fileID: 3)
        #expect(dedup.shouldCount(a) == .count)
        #expect(dedup.shouldCount(b) == .count)
        #expect(dedup.shouldCount(c) == .count)
        #expect(dedup.shouldCount(a) == .skipForTotals)
        #expect(dedup.uniqueCount == 3)
    }

    @Test("The same file ID on two devices is two different files")
    func deviceIsPartOfIdentity() {
        let dedup = InodeDedup()
        #expect(dedup.shouldCount(HardlinkKey(deviceID: 1, fileID: 42)) == .count)
        #expect(dedup.shouldCount(HardlinkKey(deviceID: 2, fileID: 42)) == .count)
    }
}
