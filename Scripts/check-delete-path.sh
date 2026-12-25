#!/usr/bin/env bash
# check-delete-path.sh — CI invariant: every delete in the app goes through LiveDeleteBackend,
# which holds the safety guard that refuses the disk root, home folders and system folders.
#
# Fails when production sources (App, Packages/*/Sources) call a delete API anywhere else:
#   - FileManager.removeItem(at:) / removeItem(atPath:)
#   - removefile(), unlink(), unlinkat(), rmdir()
#   - FileManager.trashItem — every delete is permanent, nothing goes to the Trash
# Test code may clean up temp fixtures and is not checked.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BACKEND="Packages/Scanner/Sources/Scanner/LiveDeleteBackend.swift"

violations=$(
  grep -rnE --include="*.swift" \
    -e 'removeItem\(at(Path)?:' \
    -e '(^|[^A-Za-z0-9_.])((Darwin|Glibc)\.)?(removefile|unlink|unlinkat|rmdir)\(' \
    -e '(^|[^A-Za-z0-9_.])(Darwin|Glibc)\.remove\(' \
    -e 'trashItem\(' \
    "$REPO_ROOT/App" "$REPO_ROOT/Packages/Scanner/Sources" \
    "$REPO_ROOT/Packages/Visualization/Sources" "$REPO_ROOT/Packages/Cleanup/Sources" \
    2>/dev/null | grep -v "^$REPO_ROOT/$BACKEND:" | grep -v "^$REPO_ROOT/App/Tests/" || true
)

if [[ -n "$violations" ]]; then
    echo "FAIL: a delete call outside $BACKEND skips its safety guard."
    echo
    echo "$violations"
    exit 1
fi

echo "PASS: every delete goes through $BACKEND."
