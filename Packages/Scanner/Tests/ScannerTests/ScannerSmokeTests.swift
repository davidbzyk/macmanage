import Testing
@testable import Scanner

@Suite("Scanner package smoke tests")
struct ScannerSmokeTests {
    @Test("Package linkage: Scanner.version is accessible")
    func packageLinks() {
        #expect(Scanner.version == "0.1.0")
    }
}
