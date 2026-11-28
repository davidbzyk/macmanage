import Testing
import Foundation
@testable import Scanner
@testable import Cleanup

/// Runs the finders on a tree the real scan engine built, holding an app whose contents the scan
/// walks and a folder of small files folded into an aggregate.
@Suite("Cleanup finders — packages and folded small files")
struct ScanShapeTests {
    /// An old Editor.app (450 MB inside), an old 200 MB movie.mov, and notes/ holding three
    /// 900 KB files that fold into one aggregate, all scanned by the real engine.
    private func scan() async throws -> TreeSnapshot {
        let old: Int32 = 1_000_000_000 // 2001
        return try await scan(MockNode.directory("root", children: [
            .directory("Editor.app", modificationTime: old, children: [
                .directory("Contents", children: [
                    .file("Editor", size: 300_000_000, modificationTime: old),
                    .directory("Resources", children: [.file("asset", size: 150_000_000, modificationTime: old)]),
                ]),
            ]),
            .file("movie.mov", size: 200_000_000, modificationTime: old),
            .directory("notes", children: (0..<3).map { .file("n\($0).txt", size: 900_000, modificationTime: old) }),
        ]))
    }

    /// `tree` scanned by the real engine at /var/mock/root.
    private func scan(_ tree: MockNode) async throws -> TreeSnapshot {
        let engine = ScanEngine(fileSystem: MockFileSystem(root: tree), volumeLayout: .none)
        for try await event in engine.scan(root: URL(fileURLWithPath: "/var/mock/root")) {
            if case .finished(let snap) = event { return snap }
        }
        throw CancellationError()
    }

    @Test("The large-file finder lists an app as one item, never its contents or an aggregate")
    func largeFilesTreatAppsAsUnits() async throws {
        let snap = try await scan()
        let names = LargeFileFinder().find(in: snap, threshold: 1_000_000).map(\.name)
        #expect(names == ["Editor.app", "movie.mov"])
    }

    @Test("Starting the walk at an app covers what's inside it")
    func walkFromPackage() async throws {
        let snap = try await scan()
        let app = try #require(snap.children(of: snap.rootRef).first { snap.name(snap.record(at: $0).nameRef) == "Editor.app" })
        let names = LargeFileFinder().find(in: snap, from: app, threshold: 1_000_000).map(\.name)
        #expect(names == ["Editor", "asset"])
    }

    @Test("The stale-file filter lists an old app as one item, never its contents or an aggregate")
    func staleSkipsPackagesAndAggregates() async throws {
        let snap = try await scan()
        let names = StaleFileHeuristic().filter(in: snap).map(\.name)
        #expect(names == ["Editor.app", "movie.mov"])
    }

    /// Editing a file inside a package leaves the package folder's date alone, so both old folders
    /// here hide a file changed yesterday; in Notes.app it is small enough to fold.
    @Test("An old package with a file changed inside it recently is not stale")
    func staleJudgesPackageByNewestDateInside() async throws {
        let old: Int32 = 1_000_000_000 // 2001
        let now: Int32 = 1_800_000_000
        let yesterday = now - 86_400
        let snap = try await scan(MockNode.directory("root", children: [
            .directory("Photos.photoslibrary", modificationTime: old, children: [
                .file("Photos.sqlite", size: 50_000_000, modificationTime: old),
                .directory("originals", modificationTime: old, children: [
                    .file("IMG_0001.heic", size: 5_000_000, modificationTime: yesterday),
                ]),
            ]),
            .directory("Notes.app", modificationTime: old, children: [
                .file("Notes", size: 30_000_000, modificationTime: old),
                .file("Info.plist", size: 4_000, modificationTime: yesterday),
            ]),
            .directory("Untouched.app", modificationTime: old, children: [
                .file("Untouched", size: 20_000_000, modificationTime: old),
            ]),
        ]))
        let stale = StaleFileHeuristic().filter(in: snap, now: Date(timeIntervalSince1970: TimeInterval(now)))
        #expect(stale.map(\.name) == ["Untouched.app"])
    }
}
