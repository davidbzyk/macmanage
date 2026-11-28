# Contributing

Thanks for helping. Bug reports, ideas and pull requests are all welcome.

## Reporting a bug

Open an issue with:

- your macOS version and Mac (Apple silicon or Intel)
- the MacManage version (MacManage → About)
- what you scanned (a folder, a whole disk, an external drive)
- what you expected and what happened

For a crash, attach the report from Console.app → Crash Reports.

## Making a change

1. Fork the repository and create a branch.
2. Build and test:

   ```bash
   swift build
   swift test
   for p in Scanner Visualization Cleanup; do swift test --package-path "Packages/$p"; done
   Scripts/check-delete-path.sh
   Scripts/check-color-discipline.sh
   ```

   To run the app, `swift run MacManage` works without signing. See "Building from source" in the README for Xcode.
3. Open a pull request that says what the change does and why. CI runs the same build, tests and checks.

## Ground rules

- **Deletion is the dangerous part.** Every delete must go through `LiveDeleteBackend`, whose guard refuses system folders, home folders and whole disks. `Scripts/check-delete-path.sh` enforces this. A change that touches deletion needs tests that use the in-memory backend, never the real disk.
- **Keep the package boundaries.** `Visualization` has no SwiftUI, so its layout stays headless-testable. `Cleanup` reads files only through Scanner's hashing API.
- **Swift 6, strict concurrency.** No new warnings.
- `docs/Architecture.md` describes how the pieces fit. Update it when a change makes it wrong.

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
