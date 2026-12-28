# macos/Scripts — Release Pipeline

Signing, notarization, DMG packaging, and Sparkle auto-update tooling for
Argus (ROADMAP Phase 1, Milestone 4). Every script is idempotent, runs under
`set -euo pipefail`, validates its prerequisites loudly, and supports
`--dry-run` so the whole pipeline can be rehearsed **right now** — no
certificates, no notary profile, no EdDSA keys needed. CI
(`.github/workflows/`) should call these scripts, not a laptop.

Run everything from anywhere; each script resolves the repo root from its own
location (or from `macos/`, as shown below).

## Environment — one-time setup before the first real release

- [ ] Set the real Developer Team ID: `--team-id <ID>` or `export APPLE_TEAM_ID=<ID>`
      (also replace the `<TEAM_ID>` TODO in `macos/project.yml`)
- [ ] "Developer ID Application" certificate in the login keychain (direct
      distribution; the App Store is **not** a target — hardware sensors and
      SMAppService need direct distribution, ARCHITECTURE.md §3)
- [ ] Store notarytool credentials once:
      `xcrun notarytool store-credentials argus-notary --apple-id <APPLE_ID> --team-id <TEAM_ID> --password <APP_SPECIFIC_PASSWORD>`
- [ ] Sparkle 2 EdDSA keypair: `generate_keys` once, publish the public key as
      `SUPublicEDKey` in ArgusApp's Info.plist, keep the private key in a
      password manager / CI secret — never commit it

---

## 1. `sign-and-notarize.sh` — build, sign, notarize, staple

Builds Release from the XcodeGen project (`xcodegen generate` first — the
pbxproj is generated, never edited), embeds the privileged `ArgusHelper` into
`Argus.app/Contents/Library/LaunchServices/`, signs inside-out with Hardened
Runtime + secure timestamps, zips with `ditto -c -k --keepParent`, submits to
Apple via `notarytool submit --wait`, staples, and gates on
`spctl -a -vv` reporting `accepted`.

| Input | Flag | Env default |
|--|--|--|
| Team ID | `--team-id <ID>` | `APPLE_TEAM_ID` |
| Signing identity | `--identity <NAME>` | `DEVELOPER_ID_IDENTITY` → `Developer ID Application` |
| Notary profile | `--profile <NAME>` | `NOTARY_PROFILE` → `argus-notary` |
| Zip output dir | `--output-dir <DIR>` | `macos/dist` |
| Skip notarization | `--skip-notarize` | (signs + verifies signature only) |

```bash
# Rehearse the entire pipeline with no certificates (exit 0, prints every step):
cd macos && Scripts/sign-and-notarize.sh --dry-run

# Real release run:
Scripts/sign-and-notarize.sh --team-id ABC123DEF --identity "Developer ID Application: Acme Inc (ABC123DEF)"

# Signed-only build (no Apple notarization, e.g. internal QA):
Scripts/sign-and-notarize.sh --skip-notarize --team-id ABC123DEF
```

Artifacts: `macos/build/Build/Products/Release/Argus.app` (signed + stapled)
and `macos/dist/Argus.app.zip` (the notarization archive).

## 2. `make-dmg.sh` — drag-to-Applications DMG

Stages the `.app` next to an `/Applications` symlink in a temp folder, builds
a compressed UDZO image with `hdiutil`, optionally signs/notarizes/staples
the DMG (only when `--identity`/`--profile` are given), and prints the
SHA-256 checksum for release notes.

| Input | Flag | Default |
|--|--|--|
| App bundle | `--app <PATH>` | Release build product |
| DMG path | `--output <DMG_PATH>` | `macos/dist/Argus.dmg` |
| Volume name | `--volume-name <NAME>` | `Argus` |
| DMG signing | `--identity <NAME>` | `DEVELOPER_ID_IDENTITY` |
| DMG notarization | `--profile <NAME>` | `NOTARY_PROFILE` |

```bash
cd macos

# Rehearse with the default (not-yet-built) app paths:
Scripts/make-dmg.sh --dry-run

# From the signed+notarized bundle produced by script 1:
Scripts/make-dmg.sh \
    --app build/Build/Products/Release/Argus.app \
    --output dist/Argus-0.1.0.dmg \
    --identity "Developer ID Application" --profile argus-notary
```

Output ends with the checksum line, e.g.
`SHA256(Argus-0.1.0.dmg)= <64 hex chars>` — paste it into the release notes.

## 3. `sparkle-appcast.sh` — Sparkle 2 feed for auto-update

Computes the EdDSA signature with Sparkle's `sign_update` tool plus the
archive byte length, then writes a valid Sparkle 2 `appcast.xml` RSS feed
with `<sparkle:version>`, `<sparkle:shortVersionString>`, and the signed
`<enclosure …>`.

| Input | Flag | Notes |
|--|--|--|
| Release archive | `--archive <PATH>` | the DMG or zip to publish |
| Version | `--version <VER>` | sets both `sparkle:version` and `sparkle:shortVersionString` |
| Hosting URL | `--download-url <URL>` | becomes the enclosure url (XML-escaped) |
| Feed output | `--output <PATH>` | default `macos/dist/appcast.xml` |
| Sparkle tool | `--sign-update <PATH>` | `sign_update` inside Sparkle.framework, or from the Sparkle repo |

```bash
cd macos

# Rehearse the feed generation (placeholder signature, XML printed to stdout):
Scripts/sparkle-appcast.sh --dry-run \
    --archive dist/Argus-0.1.0.dmg \
    --version 0.1.0 \
    --download-url "https://downloads.example.com/argus/Argus-0.1.0.dmg"

# Real run (path to the sign_update tool from your Sparkle 2 checkout/framework):
Scripts/sparkle-appcast.sh \
    --archive dist/Argus-0.1.0.dmg \
    --version 0.1.0 \
    --download-url "https://downloads.example.com/argus/Argus-0.1.0.dmg" \
    --output dist/appcast.xml \
    --sign-update ~/Downloads/Sparkle-2.x/sign_update
```

Publish `appcast.xml` where `SUFeedURL` points (GitHub Releases or Cloudflare
R2), and make sure `SUPublicEDKey` matches the EdDSA keypair before shipping.

## Typical release order

```bash
cd macos
Scripts/sign-and-notarize.sh --dry-run                      # 0. rehearse everything
Scripts/make-dmg.sh --dry-run                               #    (also CI smoke tests)
Scripts/sparkle-appcast.sh --dry-run

Scripts/sign-and-notarize.sh --team-id <TEAM_ID>            # 1. sign + notarize + staple
Scripts/make-dmg.sh --app build/Build/Products/Release/Argus.app \
    --output dist/Argus-<VER>.dmg \
    --identity "Developer ID Application" --profile argus-notary   # 2. DMG + checksum
Scripts/sparkle-appcast.sh --archive dist/Argus-<VER>.dmg \
    --version <VER> --download-url <HOSTED_URL> \
    --sign-update <SPARKLE_SIGN_UPDATE>                     # 3. auto-update feed
```

## Notes

- The infra side (Cloudflare Workers) ships its own deploy script:
  `infra/scripts/deploy-all.sh` (same `--dry-run` discipline).
- The Mac App Store is **not** a distribution target (ARCHITECTURE.md §3).
- ArgusApp must verify `ArgusHelper`'s code signature over XPC (project.yml
  TODO(M4)) — the scripts sign both with the same team, but the runtime check
  lives in the app.
- `ArgusHelper` embedding at `Contents/Library/LaunchServices/` matches the
  SMAppService layout; the LaunchDaemons plist wiring is a project.yml
  TODO(M4) and lands with the helper registration work.
