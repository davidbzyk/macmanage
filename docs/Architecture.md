# MacManage Architecture

## Top-level shape

One SwiftUI app target plus three local Swift packages, all Swift 6 with strict concurrency:

```
macmanage/
├── App/                  # SwiftUI app target: NavigationSplitView shell, views, ScanSession
├── Packages/
│   ├── Scanner/          # Traversal, tree store, snapshots, hardlink dedup, hashing,
│   │                     #   deletion, volume enumeration
│   ├── Visualization/    # Pure layout: squarified treemap, radial sunburst, list model.
│   │                     #   No SwiftUI; operates on TreeSnapshot.
│   └── Cleanup/          # Duplicates, stale files, large files. Operates on TreeSnapshot and
│                         #   reads files only through Scanner's hashing API.
├── Scripts/              # Release build, signing, notarization, icon, CI invariant checks
├── project.yml           # XcodeGen manifest (generates macmanage.xcodeproj)
└── Package.swift         # Root SwiftPM manifest (swift build / swift test)
```

The app is distributed outside the App Store: Developer ID signed, Hardened Runtime, notarized, not sandboxed. Full Disk Access is granted by the user in System Settings; no entitlement grants it.

## Scanning

`ScanEngine` walks a folder tree on plain threads, not Swift tasks. A walk blocks on disk reads for minutes, which would starve Swift's small cooperative thread pool.

- A shared folder queue feeds `min(cores, 8)` workers. Each worker lists one folder at a time with `getattrlistbulk(2)` through `LiveFileSystem`. More than eight threads measured no faster on disk.
- The walk stays on one volume, so each byte counts once. It never enters a mount point, which shows up as a zero-size entry. A scan of `/` enters the Data volume once, minus its firmlinked folders.
- It walks into app bundles, so apps show their real size.
- Files under 1 MB fold into one aggregate record per folder. Memory grows with the number of folders and large files, not with every file. 1 MB is the smallest size any cleanup feature looks at.
- Hardlinked files are counted once (`InodeDedup`).
- An entry whose attributes can't be read is kept, flagged unreadable and reported as a `.warning`.
- Folder sizes and newest-modified dates are summed in one bottom-up pass after the walk.

The engine streams `ScanProgress` over an `AsyncThrowingStream`. `.progress` events carry counters only (items and bytes so far). The finished tree arrives once, as a single `TreeSnapshot` in `.finished`. Dropping the stream stops the workers.

## Tree storage

`TreeStore` holds one `NodeRecord` per node in segments of 65,536 records. Earlier segments are frozen and only the last one takes appends.

`freeze()` produces a `TreeSnapshot` that shares the frozen segments and copies only the active one. Taking a snapshot therefore costs at most one segment, never the whole tree, and no later append can trigger a copy-on-write of a published snapshot. `NodeRef` is a `(segmentIndex, recordIndex)` pair, so a lookup is O(1).

Names are interned in a per-segment pool.

## Concurrency

```
ScanEngine (plain threads)
   │  AsyncThrowingStream<ScanProgress>
   ▼
RootView (@MainActor)
   - @State session: ScanSession (@Observable, owns the current snapshot)
   - @State history: [ScanHistoryEntry]   (recent scans, LRU, AppSettings.maxCachedScans = 5)
   │
   ▼
SwiftUI views read the TreeSnapshot
   HierarchicalListView, TreemapView, SunburstView, SplitVisualizationView,
   LargeFilesView, StaleFilesView, DuplicatesView, InspectorView

TrashService (actor) ──► LiveDeleteBackend (parallel POSIX worker threads)
```

`TreeSnapshot` is `Sendable` and immutable, so every view and every cleanup analysis reads it without locks. Duplicate detection hashes files with at most four reads in flight.

## Deleting

Every delete is permanent. Nothing goes to the Trash and there is no undo; the confirmation sheet says so. The `trash` names in the code (`TrashService`, `TrashOutcome`, `TrashConfirmModal`) are historical.

- `ScanSession` publishes `deleteProgress` immediately, estimates each target's entry count off the main actor from the in-memory `TreeSnapshot` (including folded small-file aggregates), deduplicates overlapping ancestor/descendant targets, and streams `TrashEvent`s from `TrashService.trashStream(_:)`. Each target is marked deleted in `trashedRefs` as soon as it finishes, while `DeletingToast` shows a live linear progress bar, percentage/item meter, deletion rate, and current path.
- `LiveDeleteBackend` runs the entire batch across one shared pool of up to 6 worker threads using descriptor-anchored `openat(O_NOFOLLOW)` + `fdopendir`/`readdir` + `unlinkat` (including bottom-up `unlinkat(AT_REMOVEDIR)`).
  - Every top-level target (within Darwin's `MAXPATHLEN` `F_GETPATH` limit) is anchored to verified parent and root directory file descriptors (`fcntl(F_GETPATH)` checked against `refusal(forPath:home:)`, and re-verified across traversal so a concurrent rename cannot redirect deletion). All child opens, unlinks, and directory removals stay relative to those descriptors using raw entry bytes and `O_NOFOLLOW`, closing ancestor-symlink TOCTOU races and handling descendant paths longer than `PATH_MAX` without `chdir`.
  - Using `dirent.d_type` avoids `lstat` per file, and `unlinkat` avoids per-file full-path resolution.
  - Dynamic work-stealing keeps every worker busy even on skewed trees (such as a project folder with one huge `node_modules/`), and giant flat directories (>512 files) are chunked across workers with bounded open FDs.
  - Symlinks are removed, never followed; targets that are themselves mount points are refused before traversal (by comparing target and parent device/inode identity), and per-hop `fstat` device checks prevent crossing nested mount points.
- Before deleting, `LiveDeleteBackend.refusal(forPath:home:)` refuses:
  - the disk root and top-level folders
  - anything under `/System`
  - whole volumes under `/Volumes`
  - home folders and anything that contains the current home folder
  - `~/Library`

  It checks both the given path and its resolved real location, so a symlinked parent can't slip a protected folder past it.
- `Scripts/check-delete-path.sh` fails CI if any production source outside `LiveDeleteBackend` calls a delete API (`removeItem`, `removefile`, `unlink`, `unlinkat`, `rmdir`, `trashItem`).

Tests swap in an in-memory `TrashBackend`, so they never touch the disk.

## Visualization contract

All four visualizations take the same triple:

```
(snapshot: TreeSnapshot, currentRoot: NodeRef, selection: NodeRef?)
```

Each visualization provides:

- **Layout:** a pure function from the triple to drawable data (`SquarifiedTreemap`, `SunburstLayout`, `HierarchicalListModel`), tested headlessly in the `Visualization` package.
- **Hit testing:** from a point to a `NodeRef`.
- **Drilling in and out:** the treemap re-roots on a cell, the sunburst on an arc (its centre drills up), and the list on a row. The breadcrumb bar climbs back out in every mode.
- **Accessibility:** labels that mirror each visible element.

Split is a composition of treemap and list, not a fifth peer. `CrossVisualizationConsistencyTests` checks that every visualization agrees on each node's size.

File colours come from `ColorPalette`, by category. Views use semantic colours so dark mode adapts, and `Scripts/check-color-discipline.sh` fails CI on hardcoded `Color.black`, `Color.white` or RGB literals in `App/Views/`.

## Invariants

1. **Deletes go through `LiveDeleteBackend` and its guard.** Enforced by `Scripts/check-delete-path.sh`.
2. **The visualization contract:** `(snapshot, currentRoot, selection)`.
3. **Package boundaries.** `Visualization` has no SwiftUI. `Cleanup` reads files only through Scanner's hashing API.
4. **Clone policy.** Visualizations count APFS clones at full allocated size. The duplicate detector leaves likely clones out by default, because deleting one frees nothing until the last copy goes.
5. **Segmented snapshots.** No return to a single growing array, which would copy the whole tree on every snapshot.
