# Design Taste Rules for Agents

Read this **before** writing or changing any UI in Argus, and run the checklist **before**
marking UI work done. Tokens and components live in `SYSTEM.md`; this file is about judgment.

Adapted in part from the unslop process by Damir Sokolovsky (@heydamir),
https://github.com/heydamir/unslop, CC BY 4.0.

## 1. The workflow (every UI change)

1. **Name the job.** One sentence: what question does this screen answer in under 2 seconds? ("Is my AI box healthy and how fast is it?")
2. **List the data, ranked.** The top item gets the largest type; items 6+ go into a table or a drill-down, not more cards.
3. **Build with tokens only** (`SYSTEM.md` §2). No literal colours, sizes or spacings.
4. **Render it** (screenshot / preview / simulator) in light and dark, at the smallest supported size.
5. **Run the checklist below.** Fix, re-render, then report what you changed.

## 2. Slop signs — automatic rejects

If any of these appear, the change fails review:

- Gradients (backgrounds, text, buttons, chart fills), glows, glassy blobs, noise textures added for "depth".
- Purple/blue "AI" palettes or a custom brand accent instead of the system accent.
- Custom-drawn controls where a native one exists (buttons, segmented controls, tables, lists, toggles).
- Monospace for anything other than ports, PIDs, IPs, hashes and model quant names.
- Emoji in UI labels; sparkle "New ✨" or "AI" badges.
- Icons inside coloured rounded squares; an icon on every card title.
- UPPERCASE TRACKED LABELS; title case on everything.
- Pulsing/breathing dots, shimmer skeletons, counting-up number animations, confetti.
- Cards inside cards; every piece of data in its own card; uniform 3-column card grids by default.
- Big hero headers in a utility app ("Welcome back! 👋").
- Shadows on panels (only popovers/menus get `elev.pop`).
- Progress rings / donut charts for single percentages.
- Vague copy: "Insights", "Supercharge", "Seamless", "Oops!".
- Placeholder data that looks fake (`99.9%`, `1,234`); use plausible, uneven values.

## 3. Taste heuristics — do these

- **Alignment beats decoration.** Numbers right-aligned on a shared edge; labels on a shared baseline. Check by drawing vertical lines over a screenshot.
- **Fewer, larger, clearer.** Prefer one big value with context over four small ones.
- **Group by whitespace before lines, lines before boxes.** Reach for a border only if space failed.
- **Quiet when healthy, loud only when wrong.** If a healthy screen has colour on it, ask why.
- **Context next to the number.** `81 tok/s` + `p50 over 1 h: 76` beats a separate "Stats" card.
- **Tables are fine.** Developers read tables. Don't card-ify lists.
- **Real edge cases:** long hostnames, 6-digit PIDs, 0 devices, 40 devices, offline, permission denied, RTL not required but no clipping at 200 % text.
- **One primary action per view.** Everything else is secondary or quiet.
- **Copy is UI.** Every label is the shortest unambiguous phrase. Units always shown.
- **Would Apple/Microsoft/Google ship this screen?** Put it next to Activity Monitor, Task Manager, iOS Settings or Android Settings. If it looks like a different app, it's wrong.
- **Respect the platform.** Native controls, native menus, native shortcuts. Material (glass, Mica) is chrome only; content uses `SYSTEM.md` tokens.

## 4. Review checklist (paste into PRs)

```
[ ] Job of the screen stated in one sentence
[ ] Only tokens used (no hex, raw font size, off-scale spacing)
[ ] ≤ 3 type sizes per panel; numbers tabular; units in meta style
[ ] ≤ 1 accent element per panel; healthy state ~monochrome
[ ] Every coloured state also has text or shape
[ ] No item from §2 slop list
[ ] Light, dark, high-contrast, 200 % text checked (screenshots attached)
[ ] Empty, loading, error, offline states designed
[ ] Keyboard: all actions reachable; focus ring visible
[ ] Destructive actions confirm inline and name the target
```

## 5. How to judge "nuanced"

Nuance in Argus means small, deliberate details that reward daily use, never ornament:

- Units a step lighter than values; timestamps a step lighter than units.
- Sparklines that share a y-scale with their neighbour so they can be compared.
- Hairline dividers that stop 16 px short of the panel edge in lists.
- Hover reveals the exact value and the sample time.
- A status word changes before a colour does (`aging` before `warn`).
- Keyboard hints shown in menus (`⌘K`, `⌘1…9`).
