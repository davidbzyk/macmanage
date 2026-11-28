import Testing
@testable import Visualization

@Suite("Visualization package smoke tests")
struct VisualizationSmokeTests {
    @Test("Package linkage: Visualization links Scanner")
    func packageLinks() {
        #expect(Visualization.version == "0.1.0")
        #expect(Visualization.scannerVersion == "0.1.0")
    }
}
