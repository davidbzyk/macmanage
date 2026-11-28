# Scripts

Build, signing, notarization, icon and CI helpers.

## Scripts

| Script | When | Notes |
|--------|------|-------|
| `check-delete-path.sh` | CI, every push | Fails if any production source outside `LiveDeleteBackend` calls a delete API. |
| `check-color-discipline.sh` | CI, every push | Fails on hardcoded `Color.black` / `Color.white` / RGB literals in `App/Views/`. |
| `sign-and-notarize-dryrun.sh` | CI, every push | Checks `Info.plist` has its required keys and the entitlements are present and non-sandboxed. No signing, no secrets. |
| `build-release.sh` | Any time | Release build signed with the Developer ID from `project.yml`. Writes `build/MacManage.app` and a zip. Not notarized. |
| `sign-and-notarize.sh` | Releases, after `build-release.sh` | Notarizes and staples `build/MacManage.app`. Refuses an app that carries the debug `get-task-allow` entitlement. |
| `build-dmg.sh` | Releases, after `sign-and-notarize.sh` | Packages the notarized app into `build/MacManage-<version>.dmg` with an `/Applications` link, then signs, notarizes and staples the DMG. |
| `make-iconset.sh` | When the icon changes | Draws the icon with `make-icon.swift` and writes `App/Assets.xcassets/AppIcon.appiconset` and `docs/images/icon.png`. |

## Signing certificate

Release builds need the `Developer ID Application` certificate of the team in `project.yml` (`DEVELOPMENT_TEAM`) in the login keychain. To move it to another Mac, export it as a `.p12` from Keychain Access and import it there. Never commit it.

Building with your own team: change `DEVELOPMENT_TEAM` in `project.yml` and regenerate with `xcodegen generate`.

## Notarization credentials

`sign-and-notarize.sh` and `build-dmg.sh` use `xcrun notarytool` with the keychain profile named by `NOTARY_PROFILE` (default `notarytool-profile`). One-time setup, which prompts for an app-specific password:

```bash
xcrun notarytool store-credentials notarytool-profile --apple-id "<apple id>" --team-id "<team id>"
```

Generate the app-specific password at https://appleid.apple.com → Sign-In and Security → App-Specific Passwords. Never commit credentials.

## Rotating the signing identity

Developer ID certificates expire after five years. Xcode signs the app with `CODE_SIGN_IDENTITY` and `DEVELOPMENT_TEAM` from `project.yml`, and `build-dmg.sh` signs the DMG with whatever identity signed the app, so rotation is a change to `project.yml` only.
