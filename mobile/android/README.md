# Argus for Android

Viewer-only companion for Argus hosts: pairs with a desktop running Host Mode and shows its live
telemetry and listening ports. Implements `shared/specs/sync-protocol-v1.md`; the design contract
is `docs/design/DESIGN.md` §1 and §4.

## Build and test

```bash
JAVA_HOME=/Users/jerin/Library/Java/JavaVirtualMachines/jbr-21.0.13.1/Contents/Home \
ANDROID_HOME=/Users/jerin/Library/Android/sdk \
./gradlew :app:testDebugUnitTest :app:assembleDebug
```

Gradle 9.9.4 (wrapper, checksum-pinned), AGP 9.5.3 with built-in Kotlin 2.5.0, JDK 21 to run
Gradle, Java 17 bytecode. `compileSdk 37`, `targetSdk 37`, `minSdk 26`. All versions live in
`gradle/libs.versions.toml`.

## Layout

| Path | Contents |
|--|--|
| `app/src/main/java/.../data/` | Protocol models and frames (`SyncModels.kt`), pinned-TLS WebSocket client, NSD discovery, Keystore-backed host store, QR decoder. No UI. |
| `app/src/main/java/.../ui/` | Compose screens (Fleet, pairing sheet, host detail, about), view models, formatting. |
| `app/src/main/java/.../ui/theme/` | Colour schemes and semantic roles (`ArgusTheme.kt`, `Color.kt`), Expressive theme, motion, shapes and loading indicator (`Expressive.kt`). |
| `app/src/test/` | JVM unit tests, including the real client against a local TLS WebSocket server. |

## Material 3 Expressive

The app uses the public Expressive APIs of Material3 1.5.0:

- `MaterialExpressiveTheme` is the theme root, with `MotionScheme.expressive()`.
- `ArgusMotion` reads `MaterialTheme.motionScheme` for the app's own state-change animations.
- `ArgusShapes` maps status cards and the hero tile to `shapes.largeIncreased` and
  `shapes.extraLargeIncreased`.
- `ConnectingIndicator` wraps `LoadingIndicator`, shown while a connection is being established.
  It is the only call that needs `@OptIn(ExperimentalMaterial3ExpressiveApi::class)`.

Everything Expressive goes through `ui/theme/Expressive.kt` and `ui/theme/ArgusTheme.kt`.

Version constraint: the installed platform is `android-37.0`. Compose UI 1.13.x (Compose BOM
2026.11.01 and later) requires compileSdk 37.1, so the BOM stays at 2026.09.00 (Compose UI
1.12.1) and Material3 is pinned to 1.5.0 next to it. Once a 37.1 platform is installed, move the
BOM forward and drop the explicit Material3 version.

## Threshold alerts

`HostDetailScreen` shows one inline tonal banner above the connection status while live telemetry
reports a temperature of 85.0 °C or more, or critical memory pressure. The rules are in
`ui/TelemetryAlerts.kt` and covered by `TelemetryAlertsTest`. Stale telemetry never raises an
alert. The trigger has no hysteresis: a reading that hovers around 85 °C makes the banner come
and go.

## Local network permission

Targeting API 37 means Android 17 blocks mDNS discovery and connections to LAN addresses until
the user grants `ACCESS_LOCAL_NETWORK` (shown by the system as "Nearby devices"). The Fleet and
host screens explain this and request it on demand (`ui/LocalNetworkAccess.kt`). Android 16 and
earlier have no such permission and are unaffected. Google Play asks for a declaration when an
app requests this permission.

## Security notes

- The host certificate's SHA-256 fingerprint is pinned at pairing. A host presenting any other
  certificate fails the TLS handshake, before the bearer token is sent.
- Tokens are stored only as AES-256-GCM ciphertext under an Android Keystore key, bound to the
  host id, and are excluded from backup and device transfer.
- The client sends no WebSocket pings: the macOS host (Argus 0.1.0) stops reading client frames
  after a ping. Dead links are detected by 15 seconds without data instead.
