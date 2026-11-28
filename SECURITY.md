# Security

MacManage runs with Full Disk Access and deletes files permanently. Bugs that could delete the wrong thing, or slip past the delete guard, are security bugs.

## Reporting a vulnerability

Please report privately through GitHub: on this repository, go to **Security → Report a vulnerability**. Don't open a public issue.

Include:

- what you found
- the steps to reproduce it
- the MacManage and macOS versions

You'll get an answer as soon as possible, and credit in the release notes if you want it.

## In scope

- deleting something other than what the user confirmed, or anything the guard in `LiveDeleteBackend` should refuse (system folders, home folders, whole disks, `~/Library`)
- following a symlink during a delete
- anything that makes the signed release run code it shouldn't

## Supported versions

Only the latest release gets fixes.
