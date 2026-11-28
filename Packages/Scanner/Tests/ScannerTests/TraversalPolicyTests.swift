import Testing
@testable import Scanner

@Suite("TraversalPolicy — which folders a scan enters")
struct TraversalPolicyTests {
    private let layout = VolumeLayout(dataVolumePath: "/System/Volumes/Data", firmlinkTargets: ["Users", "Applications"])

    @Test("Below any root other than /, a mount point is recorded but not entered")
    func mountPointsStayOut() {
        let policy = TraversalPolicy(rootPath: "/Users/me", layout: layout)
        #expect(policy.decision(for: "/Users/me/Downloads", isMountPoint: false) == .enter)
        #expect(policy.decision(for: "/Users/me/disk", isMountPoint: true) == .recordOnly)
    }

    @Test("Scanning / enters the data volume but not its firmlinked folders")
    func rootEntersDataVolumeOnce() {
        let policy = TraversalPolicy(rootPath: "/", layout: layout)
        #expect(policy.decision(for: "/System/Volumes/Data", isMountPoint: true) == .enter)
        #expect(policy.decision(for: "/System/Volumes/Data/Users", isMountPoint: false) == .skip)
        #expect(policy.decision(for: "/System/Volumes/Data/Applications", isMountPoint: false) == .skip)
        #expect(policy.decision(for: "/System/Volumes/Data/.Spotlight-V100", isMountPoint: false) == .enter)
        #expect(policy.decision(for: "/System/Volumes/VM", isMountPoint: true) == .recordOnly)
        #expect(policy.decision(for: "/Volumes/Backup", isMountPoint: true) == .recordOnly)
    }

    @Test("Scanning the data volume directly walks all of it")
    func dataVolumeAsRoot() {
        let policy = TraversalPolicy(rootPath: "/System/Volumes/Data", layout: layout)
        #expect(policy.decision(for: "/System/Volumes/Data/Users", isMountPoint: false) == .enter)
    }

    @Test("This Mac's firmlink list loads and includes /Users")
    func currentLayoutLoads() {
        #expect(VolumeLayout.current.firmlinkTargets.contains("Users"))
    }

    @Test("Package names are recognised by extension, case-insensitively")
    func packageNames() {
        #expect(PackageNames.isPackage("Xcode.app"))
        #expect(PackageNames.isPackage("Photos Library.photoslibrary"))
        #expect(PackageNames.isPackage("Thing.FRAMEWORK"))
        #expect(!PackageNames.isPackage("notes.txt"))
        #expect(!PackageNames.isPackage(".app"))
        #expect(!PackageNames.isPackage("Downloads"))
    }
}
