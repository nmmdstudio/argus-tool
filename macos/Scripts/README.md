# macos/Scripts — Release Pipeline (M4)

Signing, notarization, packaging, and auto-update tooling for Argus. No scripts
yet — this is the actionable M4 checklist (ROADMAP Phase 1, Milestone 4).
Run everything from `macos/`; CI (`.github/workflows/`) should call these
scripts, not a laptop.

## Environment — TODO before the first tagged release

- [ ] Set the real Developer Team ID (replace `<TEAM_ID>`; also in `macos/project.yml` settings)
- [ ] "Developer ID Application" certificate in the login keychain (direct distribution, no App Store)
- [ ] "Developer ID Installer" certificate only if shipping a `.pkg` instead of a DMG
- [ ] Store notarytool credentials once:
      `xcrun notarytool store-credentials argus-notary --apple-id <APPLE_ID> --team-id <TEAM_ID> --password <APP_SPECIFIC_PASSWORD>`

## 1. `sign-and-notarize.sh` — TODO(M4)

- [ ] Build Release from the XcodeGen project: `xcodebuild -configuration Release -scheme Argus`
- [ ] Sign `Argus.app` with "Developer ID Application", Hardened Runtime ON, secure timestamp
- [ ] Sign `ArgusHelper` with the same team — ArgusApp verifies its signature over XPC
- [ ] Zip for upload: `ditto -c -k --keepParent Argus.app Argus.zip`
- [ ] Submit + wait: `xcrun notarytool submit Argus.zip --keychain-profile argus-notary --wait`
- [ ] Staple: `xcrun stapler staple Argus.app`
- [ ] Verify Gatekeeper acceptance: `spctl -a -vv Argus.app` → "accepted, source=Developer ID"

## 2. `make-dmg.sh` — TODO(M4)

- [ ] DMG with drag-to-Applications layout (app icon + `/Applications` symlink)
- [ ] Sign, notarize, and staple the DMG itself (same profile as above)

## 3. `sparkle-appcast.sh` — TODO(M4)

Sparkle 2 auto-updates for direct distribution:

- [ ] Add Sparkle 2 as a package dependency in `macos/project.yml` (TODO marker there)
- [ ] Generate the EdDSA signing key ONCE with Sparkle's `generate_keys` tool;
      store the private key somewhere safe (1Password/Apple Notes/CI secret) — never commit it
- [ ] Publish the Ed25519 public key as `SUPublicEDKey` in ArgusApp's Info.plist
- [ ] Host the appcast on GitHub Releases or Cloudflare R2; set `SUFeedURL` in Info.plist
- [ ] Script flow: zip release → `sign_update` (EdDSA) → regenerate `appcast.xml` → publish → verify an old build auto-updates

## Notes

- The Mac App Store is NOT a distribution target — hardware sensors and
  SMAppService need direct distribution (ARCHITECTURE.md §3).
- Keep every step idempotent and re-runnable; the script must fail loudly if a
  prerequisite (certificate, profile, key) is missing.
