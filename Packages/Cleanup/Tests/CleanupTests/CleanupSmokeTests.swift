import Testing
@testable import Cleanup

@Suite("Cleanup package smoke tests")
struct CleanupSmokeTests {
    @Test("Package linkage: Cleanup links Scanner")
    func packageLinks() {
        #expect(Cleanup.version == "0.1.0")
        #expect(Cleanup.scannerVersion == "0.1.0")
    }
}
