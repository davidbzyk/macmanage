<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="MacManage icon">
</p>

<h1 align="center">MacManage</h1>

<p align="center">
  A native macOS disk-usage visualizer. Scan a folder or a whole disk, see where the space went, and delete what you don't need.
</p>

<p align="center">
  <img src="docs/images/sunburst.png" width="820" alt="MacManage showing a home folder as a sunburst, with the Visualize, Duplicates, Stale and Large Files tabs above it">
</p>

## Install

1. Download `MacManage-<version>.dmg` from the latest [release](https://github.com/davidbzyk/macmanage/releases/latest). It's signed with a Developer ID and notarized by Apple, so it opens without a Gatekeeper warning.
2. Open the DMG and drag **MacManage** onto **Applications**.
3. On first launch, MacManage checks for **Full Disk Access** and walks you to System Settings → Privacy & Security → Full Disk Access. Without it, macOS hides `~/Library`, Mail and other protected folders from every scan.

Requires macOS 14 Sonoma or later, on Apple silicon or Intel.

> **Deleting is permanent.** MacManage deletes items for good, skipping the Trash, after one confirmation. There is no undo.

## Features

- **Four views:** a squarified treemap, a radial sunburst, a sortable list (by size, %, name or modified date), and a split view that pairs treemap and list. Selection and drill-down stay in step when you switch.
- **Drill-down:** click to go into a folder, use the breadcrumb bar to climb back out, or click the sunburst's centre to go up a level.
- **Cleanup tabs:**
  - **Duplicates:** matched by content hash, leaving out APFS clones, which free nothing when deleted.
  - **Stale files:** files over 1 MB that haven't changed in a year.
  - **Large files.**
- **Fast, permanent deletion with live progress:** a parallel work-stealing `readdir` + `unlinkat` engine across up to 6 threads (with flat-directory chunking and a live progress bar, item/size meter, and throughput rate). A guard refuses the disk root, system folders, whole disks, home folders and `~/Library`.
- **Multi-select:** Shift- or Cmd-click (or Shift+arrows, Cmd-A) in the list, then Delete removes them all after one confirmation.
- **Fast, light scans:**
  - Several threads list folders at once with `getattrlistbulk(2)`.
  - A scan stays on one volume, so each byte counts once, and walks into app bundles so apps show their real size.
  - Hardlinks are counted once.
  - Files under 1 MB are grouped per folder, so memory grows with folders, not files.
- **Volumes and history:** the sidebar lists mounted volumes and your recent scans.
- **Inspector:** details for the current selection, including a folder's newest change anywhere inside it.

<table>
  <tr>
    <td width="50%"><img src="docs/images/scanning.png" alt="A whole-disk scan in progress, counting files and size on disk"></td>
    <td width="50%"><img src="docs/images/delete.png" alt="The confirmation before deleting 14 folders, showing the space freed"></td>
  </tr>
  <tr>
    <td align="center">Scanning a whole disk</td>
    <td align="center">One confirmation, then gone for good</td>
  </tr>
</table>

## Building from source

You need Xcode 26 or later.

### Quick start

The root `Package.swift` builds and tests everything, with no Xcode project:

```bash
git clone https://github.com/davidbzyk/macmanage.git
cd macmanage
swift run MacManage
```

This runs an unsigned binary. macOS ties a Full Disk Access grant to the app's signature, so an unsigned build loses it on every rebuild. That's fine for development; grant access to Terminal instead if you need protected folders.

### Xcode

The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen) and isn't committed:

```bash
brew install xcodegen
xcodegen generate
open macmanage.xcodeproj
```

`project.yml` signs with the maintainer's Developer ID. Without that certificate, sign ad hoc instead:

```bash
xcodebuild -scheme MacManage -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= OTHER_CODE_SIGN_FLAGS= build
```

or set your own team under Signing & Capabilities in Xcode.

## Testing

```bash
swift test                                         # the app target
for p in Scanner Visualization Cleanup; do         # each package runs its own tests
  swift test --package-path "Packages/$p"
done
```

Tests use Swift Testing:

- `Visualization` has no SwiftUI, so the treemap, sunburst and list layouts are tested headlessly, including a check that all views agree on every size.
- `Scanner` tests run against a `MockFileSystem`.
- Delete tests use an in-memory backend.

CI (`.github/workflows/ci.yml`) also runs three checks:

- [`Scripts/check-delete-path.sh`](Scripts/check-delete-path.sh): every delete goes through the guarded backend.
- [`Scripts/check-color-discipline.sh`](Scripts/check-color-discipline.sh): views use semantic colours.
- [`Scripts/sign-and-notarize-dryrun.sh`](Scripts/sign-and-notarize-dryrun.sh): `Info.plist` and the entitlements are release-ready.

## Architecture

One SwiftUI app target and three local packages:

```mermaid
graph TB
    App["App (SwiftUI)<br/>views, ScanSession"]
    Scanner["Scanner<br/>parallel scan, segmented tree store,<br/>snapshots, hashing, deletion, volumes"]
    Viz["Visualization<br/>treemap, sunburst, list layout<br/>(no SwiftUI)"]
    Cleanup["Cleanup<br/>duplicates, stale files, large files"]

    App --> Scanner
    App --> Viz
    App --> Cleanup
    Viz -. reads snapshots .-> Scanner
    Cleanup -. reads snapshots .-> Scanner
```

See [`docs/Architecture.md`](docs/Architecture.md) for how scanning, the tree store, concurrency and deletion work, and the invariants that hold them together.

## Releasing (maintainers)

```bash
Scripts/build-release.sh       # Release build, Developer ID signed → build/MacManage.app
Scripts/sign-and-notarize.sh   # notarize and staple the app
Scripts/build-dmg.sh           # signed, notarized, stapled build/MacManage-<version>.dmg
```

Then attach the DMG to a GitHub release. A release is never published from an un-notarized DMG. Setup for the signing certificate and notarization credentials is in [`Scripts/README.md`](Scripts/README.md).

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md), and report security problems privately as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE) © 2026 David Bednarczyk
