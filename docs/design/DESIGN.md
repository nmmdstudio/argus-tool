# Argus Design Specification

- Status: Draft v1
- Last verified against platform documentation and SDKs: 2026-12-28
- Scope: macOS, iOS, Windows, Android, Linux (GNOME and KDE)
- Reference implementation: `mobile/ios/ArgusMobile/Design/ArgusGlass.swift` and `mobile/ios/ArgusMobile/Views/`

Argus looks native on every platform and identical in meaning on all of them. The shared layer
is the **information design** (what is shown, in what order, with which semantic colour). The
platform layer is the **material and chrome** (Liquid Glass, Mica, Material 3 Expressive,
libadwaita, Kirigami). Nothing in this document asks one platform to imitate another.

> **v2 (2026-12-29):** Tokens, components and colour now live in [`SYSTEM.md`](./SYSTEM.md) and
> taste rules in [`TASTE.md`](./TASTE.md). Where §1.3 below conflicts (per-metric teal/indigo/purple
> colours), `SYSTEM.md` wins: series are distinguished by line style and text tags, not hue.
> This file remains the authority for per-platform material and API rules.

Sections 2 to 5 each end with a "must not" list. Those are review blockers, not suggestions.

---

## 1. Shared identity and semantic tokens

### 1.1 Visual hierarchy: telemetry first

1. **Numbers lead.** A live value is the largest, highest-contrast element in its card. Its
   label is secondary text; its icon is the only part that carries the semantic colour.
2. **Chrome recedes.** Navigation, status and actions sit in the platform's own chrome
   material and never compete with a metric for attention.
3. **Calm by default.** Colour appears only when it means something (see 1.3). A healthy host
   is mostly neutral; warnings are rare and therefore visible.
4. **One screen, one glance.** The host view answers, in order: am I connected and how, how
   loaded is the machine now, how did that change over the last minute, what is listening.
5. **Stale is not live.** When the link drops, the last values stay fully legible but lose
   their colour (desaturate), and a plain sentence says they are the last values received.
   Never fade stale values with opacity.

### 1.2 Numerals

Every live metric, port, PID, byte rate and timestamp uses tabular (fixed-width) digits so
values do not jitter horizontally as they update.

| Platform | How |
|--|--|
| SwiftUI (macOS, iOS) | `.monospacedDigit()` on the `Text`; `.monospaced()` for ports and fingerprints |
| WinUI 3 | `Typography.NumeralAlignment="Tabular"` on the `TextBlock` (Segoe UI Variable) |
| Jetpack Compose | `TextStyle(fontFeatureSettings = "tnum")` |
| GTK 4 / libadwaita | `.numeric` style class; Adwaita Mono (`.monospace`) for ports and fingerprints |
| Qt Quick / Kirigami | `font.features: { "tnum": 1 }`; the system fixed-width font for ports |

Formatting is shared: percentages have no fraction digits, memory is `used / total GB` in
binary gigabytes with one fraction digit, rates are decimal `kB/s`, `MB/s`, `GB/s`, ports are
written `:3000`, and numbers that are identifiers (ports, PIDs) are never locale-grouped.

### 1.3 Semantic colour roles

Views reference a **role**, never a colour literal. Each platform resolves the role in exactly
one place (a theme enum, resource dictionary, or stylesheet), using system colours where the
platform has one so that dark mode, high contrast and user accent settings keep working.

| Role | Meaning | Apple (SwiftUI) | WinUI 3 | Android (Material 3) | GNOME / KDE |
|--|--|--|--|--|--|
| `metric.cpu` | CPU load; primary accent | `Color.blue` / `.tint` | `AccentFillColorDefaultBrush` | `colorScheme.primary` | system accent (`--accent-color`; `Kirigami.Theme.highlightColor`) |
| `pressure.nominal` | Memory pressure normal | `Color.green` | `SystemFillColorSuccessBrush` | extended `success` | `--success-color`; `positiveTextColor` |
| `pressure.warning` | Memory pressure elevated | `Color.orange` | `SystemFillColorCautionBrush` | extended `warning` | `--warning-color`; `neutralTextColor` |
| `pressure.critical` | Memory pressure critical | `Color.red` | `SystemFillColorCriticalBrush` | `colorScheme.error` | `--error-color`; `negativeTextColor` |
| `network.download` | Inbound rate | `Color.teal` | app resource `ArgusNetworkDownloadBrush` | extended `download` | app named colour `argus-network-download` |
| `network.upload` | Outbound rate | `Color.indigo` | app resource `ArgusNetworkUploadBrush` | extended `upload` | app named colour `argus-network-upload` |
| `thermal.calm` | Below the warm threshold | `Color.secondary` | `TextFillColorSecondaryBrush` | `onSurfaceVariant` | dimmed text style; `disabledTextColor` |
| `thermal.warm` | Warm | `Color.orange` | `SystemFillColorCautionBrush` | extended `warning` | `--warning-color`; `neutralTextColor` |
| `thermal.critical` | Critical | `Color.red` | `SystemFillColorCriticalBrush` | `colorScheme.error` | `--error-color`; `negativeTextColor` |
| `route.lan` | Reached over the local network | `Color.blue` | `AccentFillColorDefaultBrush` | `colorScheme.secondary` | system accent |
| `route.tailscale` | Reached over Tailscale | `Color.purple` | app resource `ArgusRouteTailscaleBrush` | `colorScheme.tertiary` | app named colour `argus-route-tailscale` |
| `permission.ro` | Read-only pairing (safe default) | `Color.secondary` | `TextFillColorSecondaryBrush` | `onSurfaceVariant` | dimmed text |
| `permission.rw` | Remote stop allowed (caution) | `Color.orange` | `SystemFillColorCautionBrush` | extended `warning` | `--warning-color`; `neutralTextColor` |
| `metric.neutral` | GPU, NPU, brightness | `Color.secondary` | `TextFillColorSecondaryBrush` | `onSurfaceVariant` | dimmed text |

Rules:

- **No raw hex in views.** Where a platform has no system role (network teal and indigo,
  Tailscale purple, Android success and warning), define the role once per theme variant
  (light, dark, high contrast) in the platform's theme file and reference it by name.
- **Colour is never the only signal.** Pressure shows a text badge (`Normal`, `Warning`,
  `Critical`), routes and permissions show text (`LAN`, `Tailscale`, `RO`, `RW`), network
  rates show direction arrows.
- **Thresholds are tokens too.** Thermal: warm at 70 °C and critical at 90 °C (defaults; revisit
  per sensor when Linux and Windows collectors land). Memory pressure comes from the host as
  `nominal`, `warning` or `critical` and is never recomputed by a viewer.
- **Route detection.** `Tailscale` when the connected address is in `100.64.0.0/10`, in
  `fd7a:115c:a1e0::/48`, or a `*.ts.net` name; otherwise `LAN`.

### 1.4 Accessibility defaults

These hold on every platform without a setting inside Argus.

| Need | Requirement |
|--|--|
| Reduce Motion | No decorative animation. State changes cross-fade or snap. Numeric transitions and chart scrolling stay, because they convey data. |
| Reduce Transparency | Translucent chrome becomes an opaque system surface; the iOS ambient canvas becomes the flat system background. |
| Increase Contrast / High Contrast | System roles only, so contrast themes apply automatically; decorative gradients are dropped. Text on chrome meets WCAG AA (4.5:1). |
| Text scaling | Dynamic Type (Apple), text scale factor (Windows), `sp` units (Android, libadwaita). Layouts reflow; values may shrink to 70 % before truncating; nothing is clipped. |
| Hit targets | 44 × 44 pt on iOS, 48 × 48 dp on Android, and at least the platform default control size on desktop. Small visuals get an enlarged hit area, not a larger visual. |
| Keyboard (desktop) | Every action is reachable by keyboard, focus order follows reading order, and the platform focus ring is never suppressed. |
| Screen readers | Each card is one element ("CPU, 42 percent"). Status changes are announced. Charts have a text summary. |

---

## 2. Apple platforms: macOS 26+ and iOS 26+ (Liquid Glass)

Naming, for the record: macOS 26 is Tahoe and macOS 27 is Golden Gate
([Apple](https://www.apple.com/os/macos/)). Liquid Glass applies from version 26 of both
systems. Argus still deploys to macOS 14 and iOS 17, so every glass API is availability-gated.

### 2.1 Two layers

Liquid Glass is a functional layer for controls and navigation that floats above content, and
Apple asks that custom glass be used sparingly
([Human Interface Guidelines: Materials](https://developer.apple.com/design/human-interface-guidelines/materials)).
Argus therefore splits every screen in two.

| Layer | Contains | Surface |
|--|--|--|
| **Content** | Swift Charts, metric values and cards, port rows, settings and pairing forms, empty states | Solid, crisp system fills (`secondarySystemGroupedBackground` on iOS, the equivalent content background on macOS). Never glass. |
| **Functional chrome** | Sidebars, toolbars, tab bars, segmented controls, status / route / permission pills, floating action buttons, popover and sheet chrome, camera overlay controls | Liquid Glass on 26+, Material before. System components get it automatically; only custom chrome uses the helpers in 2.3. |

A KPI card is content. A pill that floats above scrolling KPI cards is chrome. A badge inside
a list row is content, even if the same information appears as a glass pill in the header.

Behind both layers, the iOS app draws `ArgusAmbientBackground`: a low-contrast mesh gradient
(radial gradients before iOS 18) that gives floating glass colour and depth to refract while
staying quiet behind the cards.

### 2.2 API rules (checked against the Xcode 27.3 SDK interfaces)

**Availability**

- Gate per platform: `if #available(iOS 26.0, *)` in iOS targets and
  `if #available(macOS 26.0, *)` in macOS targets.
- Fallback for iOS 17 to 25 and macOS 14 to 25 is `.ultraThinMaterial` for small floating
  chrome and `.regularMaterial` for bars and panels. Both adapt to Reduce Transparency.
- Put the check inside a `ViewModifier` or a small wrapper `View`. Call sites stay unconditional.

**Use**

- `glassEffect(_:in:)` for custom chrome. `Glass` has `.regular`, `.clear` and `.identity`,
  plus `.tint(_:)` and `.interactive(_:)`. `.interactive()` exists on both iOS 26+ and macOS 26+.
- `GlassEffectContainer(spacing:)` around every group of adjacent glass surfaces. Glass
  cannot sample other glass, and the container is also what lets shapes blend and morph
  ([Applying Liquid Glass to custom views](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views)).
- `.buttonStyle(.glass)` and `.buttonStyle(.glassProminent)` for chrome-layer actions.
- `backgroundExtensionEffect()` to extend content under sidebars and inspectors.
- `scrollEdgeEffectStyle(.soft, for: .top)` under floating top chrome. The style cases are
  `.automatic`, `.hard` and `.soft`.
- `safeAreaBar(edge:)` to pin custom floating chrome so the scroll edge effect extends beneath it.
- `tabBarMinimizeBehavior(.onScrollDown)` on iOS wherever a `TabView` exists (none today).
- A custom glass shape needs an explicit `contentShape(_:)` with the same shape, or its hit
  area will not match what the user sees.
- Use `.clear` glass only over visually rich content, and control legibility yourself there.
  Over a camera feed, force the dark appearance so text stays light.
- To turn glass off conditionally, pass `.identity` (`glassEffect(isOn ? .regular : .identity)`).

**Must not**

- No glass on glass. That includes a `.glass` button style inside a toolbar item, which the
  system already draws on glass.
- No `.opacity(_:)` below 1 on a glass view or on any of its ancestors. Dim content with
  saturation or a foreground style instead.
- No `.if(...)` conditional-modifier helper. Use a ternary with `.identity`, or a `ViewModifier`.
- No `scrollExtensionMode`. It does not exist in the SDK; use `backgroundExtensionEffect()`.
- No soft-deprecated API: `.cornerRadius(_:)` becomes `.clipShape(.rect(cornerRadius:))` or a
  shape fill; `toolbarBackground(_:for:)` with a visibility becomes
  `toolbarBackgroundVisibility(_:for:)`; `overlay(_:alignment:)` becomes the trailing-closure
  `overlay { ... }`, whose builder is `@ContentBuilder` in SDK 27.
- No glass in the content layer, and no glass used as decoration.

**Verification**

- The Simulator approximates Liquid Glass. Never present Simulator screenshots alone as proof
  of final refraction, legibility or performance. Sign off on a device, over real content.
- macOS 27 adds a system setting that takes Liquid Glass anywhere from ultra-clear to fully
  tinted ([Apple](https://www.apple.com/os/macos/)). Check legibility at both extremes, and with
  Reduce Transparency and Increase Contrast on.

### 2.3 iOS helper API

All in `mobile/ios/ArgusMobile/Design/ArgusGlass.swift`. Views use these and never call the
glass APIs directly.

| Helper | iOS 26+ | iOS 17 to 25 |
|--|--|--|
| `ArgusTheme` | Semantic palette from 1.3 plus `minimumHitTarget` and card metrics | same |
| `ArgusAmbientBackground` | Mesh gradient canvas; flat with Reduce Transparency or Increase Contrast | radial gradients before iOS 18 |
| `ArgusGlassContainer(spacing:)` | `GlassEffectContainer(spacing:)` | plain group |
| `.argusGlassSurface(in:tint:interactive:)` | `glassEffect(.regular.tint(_).interactive(_), in:)` plus `contentShape` | `.ultraThinMaterial` in the shape, hairline stroke |
| `.argusGlassButtonStyle(prominent:)` | `.glass` / `.glassProminent` | `.bordered` / `.borderedProminent` |
| `.argusSoftScrollEdge()` | `scrollEdgeEffectStyle(.soft, for: .top)` | no-op |
| `.argusFloatingHeader { }` | `safeAreaBar(edge: .top)` | `safeAreaInset(edge: .top)` |
| `.argusContentCard()` | Solid content fill, continuous corners | same |

### 2.4 iOS screens

| Screen | Content layer | Chrome layer |
|--|--|--|
| Fleet | Paired Macs and Discovered on LAN as solid inset list rows; empty state | Count pills (`N Paired`, `N Nearby` or `Searching LAN`) in one glass container; system toolbar `+` |
| Host detail | 2-column KPI cards, CPU and memory sparklines (60 samples), Listening Ports list, failure and notice cards | Connection pill, route pill (`LAN` / `Tailscale`), permission pill (`RO` / `RW`) and Retry button in one glass container pinned above the scroll view |
| Pair a Mac | Native form, discovered-host hint card | System sheet and navigation chrome, system segmented control |
| QR scanner | Live camera feed, viewfinder frame | Status pill, close button, hint and "Enter Code Manually" in one glass container, forced dark |

Stop is destructive and remote, so it is always a two-step action: a `Stop` button in the row
(shown only when the host granted `rw`), then a confirmation dialog naming the process, PID
and port.

### 2.5 macOS

- **Dashboard window:** `NavigationSplitView`. The sidebar and toolbar are system glass;
  apply `backgroundExtensionEffect()` to content that should continue beneath the sidebar.
  Detail panes are content: solid cards, Swift Charts, tables.
- **Menu-bar popover:** the popover chrome is the system's. Inside it, compact telemetry
  tiles are content; only a floating host switcher or action cluster may be custom glass, in
  a single `GlassEffectContainer`.
- **Toolbar:** group related actions and let the system provide the shared glass background.
  Do not add per-item backgrounds.
- **Keyboard:** full keyboard navigation, standard menu commands and visible focus rings.
- **Fallback (macOS 14 to 25):** `.regularMaterial` sidebar and bars, the same solid content.

---

## 3. Windows: WinUI 3 and Fluent 2

Build on the current stable Windows App SDK 2.x line. The API floor is 1.7, because that is
where the `TitleBar` control was introduced
([Title bar customization](https://learn.microsoft.com/en-us/windows/apps/develop/title-bar)),
but 1.7 itself left support in March 2026
([release channels](https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/release-channels)).
Pin the exact version in ADR-0005.

### 3.1 Main window (default 1200 × 800)

| Element | Specification |
|--|--|
| Backdrop | `Window.SystemBackdrop = MicaBackdrop { Kind = BaseAlt }`. Mica is Windows 11 only and falls back to a solid theme colour on Windows 10 ([Materials](https://learn.microsoft.com/en-us/windows/apps/develop/ui/materials)); design for the solid case too. |
| Title bar | `TitleBar` control with `ExtendsContentIntoTitleBar`, app icon and title, and an `AutoSuggestBox` search in its content area. Interactive content is excluded from the drag region ([Title bar](https://learn.microsoft.com/en-us/windows/apps/develop/ui/controls/title-bar)). |
| Navigation | Left `NavigationView`: expanded pane at wide widths, compact (icons) below about 1008 px, minimal below about 641 px. Items: Overview, Ports, Hosts, History; Settings in the footer. |
| Content | Layered cards: `CardBackgroundFillColorDefaultBrush` fill, `CardStrokeColorDefaultBrush` 1 px stroke, 8 px corners (4 px for controls), 4 px spacing grid. No custom shadows. |
| Pressure and alerts | `InfoBadge` on a tile or navigation item for pressure state; `InfoBar` (`Warning`, `Error`) at the top of a page for sustained conditions. Never a modal dialog for telemetry. |
| Type | Segoe UI Variable through the built-in type ramp; `Typography.NumeralAlignment="Tabular"` on every live value. |
| Charts | Solid plot area inside a card. Series colours come from the role brushes in 1.3. |

### 3.2 System-tray flyout (360 × 560)

- A light-dismiss window anchored to the tray icon, with `DesktopAcrylicBackdrop`.
- Compact tiles for CPU, memory, network, GPU and thermal, then the listening-ports list,
  then Open Dashboard and Settings.
- Each port row has a Stop button. Stopping a system-owned or elevated process requires a
  `ContentDialog` naming the process, PID and port, with the safe choice as the default button.
- Fully keyboard operable: arrow keys within lists, Tab between regions, Enter and Space to
  activate, Esc to dismiss. Keep the Fluent focus visuals (`UseSystemFocusVisuals`).
- WinUI 3 has no tray API; the icon is Win32 `Shell_NotifyIcon` interop (see ADR-0005).

### 3.3 Must not

- No Mica or Acrylic on content cards, and no hand-built blur brushes.
- No hard-coded colours; brushes resolve through `ThemeResource` so Light, Dark and High
  Contrast all work.
- No custom-drawn window caption buttons.
- No removed focus rectangles, and no Liquid Glass imitation.

---

## 4. Android: Material 3 Expressive (Jetpack Compose)

Target `androidx.compose.material3:material3` 1.5.0 or later, the release in which most of
the Expressive APIs became stable
([Compose Material 3 release notes](https://developer.android.com/jetpack/androidx/releases/compose-material3)).

### 4.1 Theme

- Root: `MaterialExpressiveTheme(colorScheme, motionScheme = MotionScheme.expressive(), ...)`
  ([MaterialExpressiveTheme](https://developer.android.google.cn/reference/kotlin/androidx/compose/material3/MaterialExpressiveTheme.composable)).
- Colour: `dynamicLightColorScheme(context)` / `dynamicDarkColorScheme(context)` on Android 12
  and later, with a static Argus scheme below that.
- Surfaces: tonal hierarchy only. Screen background `surface`; grouped lists
  `surfaceContainerLow`; KPI tiles `surfaceContainer`; hero KPI tile and sheets
  `surfaceContainerHigh`; pressed or selected `surfaceContainerHighest`.
- **Solid themed surfaces. No blur, no translucency, no imitation glass.**
- Roles Material lacks (`success`, `warning`, `download`, `upload`) live in one
  `ArgusExtendedColors` object provided through a `CompositionLocal`, with light and dark values.

### 4.2 Shape and motion

Expressive shape and spring motion are reserved for three things: the hero KPI tile, state
changes (connecting to connected, pressure changes), and primary actions. Dense telemetry
rows, port lists and charts use standard shapes and no decorative motion, so the screen stays
calm at one update per second.

Take animation specs from `MaterialTheme.motionScheme`; do not hard-code durations. When the
system animator scale is zero, state changes snap.

### 4.3 Components

| Need | Component | Note |
|--|--|--|
| Time range (1 m, 5 m, 1 h) | `ButtonGroup` in its connected variant (`ButtonGroupDefaults` connected shapes) with toggle buttons | There is no separate `ConnectedButtonGroup` composable; "connected" is a variant of `ButtonGroup`. |
| Host switcher | `SplitButton`: primary area shows the current host, trailing area opens the host menu | Named `SplitButtonLayout` in 1.5 pre-releases; the 1.5.0 notes list `SplitButton` as its replacement. |
| Connecting | Expressive `LoadingIndicator` | Still experimental (opt-in) in 1.5.0; isolate it behind one composable. |
| Navigation | `NavigationSuiteScaffold` | Navigation bar in compact windows, navigation rail otherwise ([Build adaptive navigation](https://developer.android.com/develop/adaptive-apps/guides/build-adaptive-navigation)). |
| Pressure and alerts | `Badge` on tiles; an inline tonal banner for sustained conditions | Snackbars only for the result of a user action (for example, Stop). |
| Stop process | Button in the row (only with `rw`), then `AlertDialog` | Same two-step rule as every platform. |

### 4.4 Layout

- Edge to edge: `enableEdgeToEdge()`, with content padded by `WindowInsets.safeDrawing`; lists
  scroll under the system bars.
- 48 dp minimum touch targets (`Modifier.minimumInteractiveComponentSize()`), 8 dp between targets.
- KPI grid: 2 columns in compact width, 3 to 4 in medium and expanded; list-detail for
  hosts on tablets and foldables.
- `sp` for all text; `fontFeatureSettings = "tnum"` on live values.

### 4.5 Must not

- No glass or blur effects, and no iOS-style floating translucent pills.
- No expressive motion on telemetry rows or on values that update every second.
- No colour literals in composables.

---

## 5. Linux: GNOME first, KDE respected

Targets are Arch and Debian/Ubuntu. The toolkit is decided in the pending Linux stack ADR;
this section fixes what the result must look and behave like on each desktop.

### 5.1 GNOME (libadwaita)

- **Window:** `AdwNavigationSplitView` with a host and section sidebar and a content page,
  collapsing through an `AdwBreakpoint` at narrow widths
  ([Adaptive layouts](https://gnome.pages.gitlab.gnome.org/libadwaita/doc/1-latest/adaptive-layouts.html)).
- **Header bar:** `AdwHeaderBar` carries the window controls, title and primary actions. There
  is no separate menu bar; secondary actions go in the primary menu.
- **Content:** boxed lists (`AdwPreferencesGroup`, `.boxed-list`) for ports and settings,
  `.card` for KPI tiles. Use `AdwBanner` for sustained warnings and `AdwToast` for action results.
- **Colour:** follow the system accent and light/dark preference through libadwaita's named
  colours and CSS variables (`--accent-color`, `--success-color`, `--warning-color`,
  `--error-color`). Do not ship a custom theme.
- **Type:** the system fonts, which are Adwaita Sans and Adwaita Mono from GNOME 48
  ([GNOME 48 release notes](https://release.gnome.org/48/)). Use `.numeric` on live values and
  `.monospace` for ports and fingerprints. Distributions may substitute their own fonts; never
  bundle or force a font.
- **Tray:** stock GNOME Shell does not show tray icons without an extension. On GNOME the main
  window and background portal are the primary surfaces, and the tray icon is a bonus.

### 5.2 KDE Plasma (Kirigami)

- **Window:** Kirigami page-row navigation with a global drawer or sidebar, page actions in
  the toolbar, following the [KDE Human Interface Guidelines](https://develop.kde.org/hig/).
- **Colour and metrics:** `Kirigami.Theme` roles (`highlightColor`, `positiveTextColor`,
  `neutralTextColor`, `negativeTextColor`) and `Kirigami.Units` spacing. The user's colour
  scheme always wins.
- **Tray:** a StatusNotifierItem (`KStatusNotifierItem`), category `ApplicationStatus`. Status is
  `Passive` when idle, `Active` while Host Mode has viewers, and `NeedsAttention` for critical
  pressure or thermal state ([KStatusNotifierItem](https://api.kde.org/kstatusnotifieritem.html)).
  Primary activation toggles the compact panel; the context menu holds Open Dashboard, Host
  Mode, Settings and Quit. The menu is exported over D-Bus and rendered by the shell, so it
  contains menu items only, never custom widgets
  ([StatusNotifierItem specification](https://specifications.freedesktop.org/status-notifier-item/latest/)).
- **Wayland:** no global positioning of windows and no assumptions about tray geometry.

### 5.3 Both desktops

- Symbolic icons that recolour with the theme.
- Honour the desktop's dark preference, high contrast, reduced animation and text scaling.
- Full keyboard navigation with visible focus.
- **Must not:** custom client-side window chrome, forced fonts or colour schemes, blur or
  translucency effects of our own, or a tray-only interface on GNOME.

---

## 6. Component mapping

| Argus concept | macOS / iOS | Windows | Android | GNOME | KDE |
|--|--|--|--|--|--|
| App navigation | `NavigationSplitView` / `NavigationStack` | `NavigationView` | `NavigationSuiteScaffold` | `AdwNavigationSplitView` | Kirigami page row and drawer |
| Window material | System glass chrome over solid content | Mica (BaseAlt) | Tonal surfaces | Adwaita window | Plasma colour scheme |
| Quick panel | Menu-bar popover | Tray flyout (Desktop Acrylic) | not applicable | Main window | StatusNotifierItem panel |
| KPI tile | Solid card | Fluent card | Tonal card (`surfaceContainer`) | `.card` | `Kirigami.Card` |
| Connection, route, permission | Glass pills in one container | Title-bar or page-header badges | Chips in the top app bar | Header-bar labels | Toolbar labels |
| Pressure state | Tonal text badge | `InfoBadge` / `InfoBar` | `Badge` / tonal banner | `AdwBanner` | `Kirigami.InlineMessage` |
| Time range | Segmented `Picker` | `SelectorBar` | Connected `ButtonGroup` | Toggle group | Segmented buttons |
| Connecting | `ProgressView` | `ProgressRing` | `LoadingIndicator` | `AdwSpinner` | `BusyIndicator` |
| Stop process confirmation | `confirmationDialog` | `ContentDialog` | `AlertDialog` | `AdwAlertDialog` | `Kirigami.PromptDialog` |

---

## 7. Review checklist

- [ ] Every colour in a view resolves through a role in 1.3.
- [ ] Every live number, port and PID uses tabular digits.
- [ ] Colour is never the only carrier of state.
- [ ] Content surfaces are solid; only chrome uses the platform material.
- [ ] Apple: no glass on glass, no opacity below 1 on glass or its ancestors, no `.if` helper,
      no soft-deprecated modifiers, glass grouped in a container, fallback path compiled.
- [ ] Apple: glass legibility checked on a device, in light and dark, with Reduce Transparency
      and Increase Contrast.
- [ ] Windows: Light, Dark and High Contrast; Windows 10 solid-backdrop case; keyboard only.
- [ ] Android: dynamic colour on and off; compact and expanded windows; animator scale zero.
- [ ] Linux: GNOME without a tray extension; Plasma on Wayland; a non-default accent or scheme.
- [ ] Hit targets meet 1.4; text scaling at the largest setting does not clip.
- [ ] Stop is two steps everywhere and appears only with `rw`.

---

## 8. References

Apple

- Applying Liquid Glass to custom views: https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views
- Adopting Liquid Glass: https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass
- Human Interface Guidelines, Materials: https://developer.apple.com/design/human-interface-guidelines/materials
- `GlassEffectContainer`: https://developer.apple.com/documentation/swiftui/glasseffectcontainer
- `Glass`: https://developer.apple.com/documentation/swiftui/glass
- macOS 27 Golden Gate: https://www.apple.com/os/macos/
- API names and availability in 2.2 were read from the SwiftUI and SwiftUICore interface files in the Xcode 27.3 iOS Simulator SDK.

Microsoft

- Title bar customization: https://learn.microsoft.com/en-us/windows/apps/develop/title-bar
- Title bar control: https://learn.microsoft.com/en-us/windows/apps/develop/ui/controls/title-bar
- System backdrops (Mica, Acrylic): https://learn.microsoft.com/en-us/windows/apps/develop/ui/system-backdrops
- Materials overview: https://learn.microsoft.com/en-us/windows/apps/develop/ui/materials
- Windows App SDK release channels and lifecycle: https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/release-channels

Android

- Compose Material 3 release notes: https://developer.android.com/jetpack/androidx/releases/compose-material3
- `MaterialExpressiveTheme`: https://developer.android.google.cn/reference/kotlin/androidx/compose/material3/MaterialExpressiveTheme.composable
- `MotionScheme`: https://developer.android.com/reference/kotlin/androidx/compose/material3/MotionScheme
- Build adaptive navigation: https://developer.android.com/develop/adaptive-apps/guides/build-adaptive-navigation

Linux

- libadwaita adaptive layouts: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/1-latest/adaptive-layouts.html
- libadwaita CSS variables: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/css-variables.html
- GNOME 48 release notes (Adwaita Sans and Adwaita Mono): https://release.gnome.org/48/
- KDE Human Interface Guidelines: https://develop.kde.org/hig/
- `KStatusNotifierItem`: https://api.kde.org/kstatusnotifieritem.html
- StatusNotifierItem specification: https://specifications.freedesktop.org/status-notifier-item/latest/
