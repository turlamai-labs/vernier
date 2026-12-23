# Exit conditions

1. [ ] Core screens complete: workbench shell (navigator, measurement table, characteristic editor, page strip). Prototypes exist in `prototype/`; final user acceptance remains open.
2. [ ] Interaction logic frozen: DAQ stream contract (tick selection / start / stop / latest value), characteristic write contract (physical ↔ raw, tables in raw), page contract (working / reference / flash, burn, restore, checksum). Freezing requires the first-verification slice results below.
3. [ ] HIG checklist passes: content first, direct manipulation, immediate feedback, error prevention, keyboard access, non-color feedback, consistent navigation. Final review remains open.
4. [ ] User is satisfied. Only the user can close this condition.

# vernier design contract

## Brief

Project identifier: `vernier`. Brand in prose: **Vernier**. An agent-native,
vendor-neutral XCP calibration workbench: read the ECU through its A2L
description, change values on a working page, prove them, burn them.
Built on a Racket engine and system WebView through glaze. The prototype
is the editable first UI baseline, not a marketing site. Product business
logic belongs in the Racket engine; local JavaScript demonstrates the
interaction contract for typed RPC integration.

Status: **workbench first screen live over the engine** — `public/` carries
the production shell (navigator over the loaded description, measurement
table fed by the DAQ stream, characteristic editor for scalars / curves /
maps, page strip with burn, restore and checksum) and the first-verification
numbers below are measured on it in the real WebView. Prototypes stay in
`prototype/` as the design baseline (tokens are truth there;
`public/shared.css` is a verbatim copy, CI-enforced).

## Profile

监控档 (monitor profile): desaturated surfaces, one restrained accent,
tabular numbers in every data column, compact density, no layout jump on
data refresh, dark theme by default with a light pair. Numbers tell; chrome
stays out of the way.

## Core screen: the workbench

One window, three regions, no tabs:

- **Navigator (left)** — the loaded description as a flat tree: a
  Measurements group with tick boxes (ticked = in the DAQ list) and a
  Characteristics group (click = open in the editor). Names in monospace,
  data type as the only secondary text. The open characteristic carries
  `aria-current`.
- **Instrumentation strip (top of main)** — module name, measurement and
  characteristic counts, the page selector and the page actions (burn,
  restore). File actions (open A2L, load demo) and the ECU action
  (connect to ECU) live in the title bar: they act on the description or
  on the ECU, not on the page. The title bar also names the ECU the
  master talks to ("Virtual ECU", or "UDP · host:port" / "TCP · host:port").
- **Connect dialog** — opened from "Connect to ECU…": transport (UDP or
  TCP), host and port, with Connect, Disconnect (only when a real ECU is
  connected) and Cancel. The explanation says what changes: reads and
  writes go to that ECU over XCP, the loaded description stays. A failed
  connect keeps the dialog open and names the reason beside the fields;
  Escape and Cancel never connect. A port outside 1–65535 or an empty
  host is refused before any request. Connecting swaps the session on
  the same description; a running DAQ is restarted on the new session.
- **About dialog** — opened from "About Vernier…" in the title bar: the
  app name, the running version, and one sentence from the engine about
  updates (checking, up to date, a version available, downloading,
  downloaded, cancelled, or cannot verify right now). Opening the dialog
  starts a check unless the engine already settled on a state worth
  keeping (an available or staged update). The actions are only the ones
  the current state allows: "Check for updates" whenever nothing is
  running, "Download update" only when a version is available. Nothing
  downloads without that button; Escape and Close never download. A
  downloaded installer is named by path in monospace and run by the
  user; the app does not launch it itself.
- **Measurement table** — one row per ticked measurement: name, value
  (formatted with the A2L conversion), raw, unit, address, description.
  The newest frame updates the value cells in place every poll; column
  widths are fixed by content so refresh never reflows. The DAQ badge
  states the period and the signal count; the status line carries the
  latest frame timestamp.
- **Characteristic editor** — the selected characteristic with its type,
  address and unit. VALUE: one numeric input, the raw value shown beside it.
  CURVE: axis points beside one column of inputs. MAP: x axis as columns,
  y axis as rows, one input per cell. Inputs hold physical values; the
  engine converts back to raw and writes in raw for non-invertible
  conversions. On the reference and flash pages inputs are read-only and
  the hint says why. "Verify" compares the working page checksum against
  flash for this characteristic and reports match or difference in words.
- **Status line** — the last action result or error, truncated with
  ellipsis; errors in the error colour plus the text itself (never colour
  alone).

## First-verification slice (P0 gate)

The real WebView runs the first-run task without a click:
`index.html?connect=1` loads the demo description and starts the DAQ on
all measurements; `&char=Demo.gain` opens the editor. `verify.rkt` asserts
from inside the engine that the page's actions drove the session (frames
decoded), captures the two states, then runs the calibration loop through
the procedures the routes call: write the gain on the working page, the
CRC32 of the working page differs from flash, COPY_CAL_PAGE to flash, the
checksums match.

### Results (real WebView window, Windows, 2026-12-21)

- Demo leg, 6 signals, prescaler 10 (10 ms): DAQ frames decoded within
  the first second, values live in the table (rpm sweep, torque following
  the gain change). Eight verdicts ALL PASS; captures show the navigator
  with ticked measurements, the live table, the DAQ badge and the open
  editor.
- The acceptance run caught two defects the unit suite could not:
  1. Threads raised inside a request died with the connection (the web
     server shuts the connection custodian down when the page navigates
     away), so the virtual ECU and the master reader vanished and every
     later command timed out. Fix: per-start custodians under a
     process-lifetime engine custodian; stop through `custodian-shutdown-all`.
  2. A request killed while it held the session lock left the lock held
     forever. Fix: no request thread holds a lock or talks XCP; all session
     work runs on one engine worker, requests post the work and wait with
     a timeout. Regression anchors added in `tests/engine.rkt`.
- Environment note: the virtual ECU's 1 ms tick busy-spun a core on
  Windows (timer granularity ~15 ms). The slave now waits on its command
  channel with a 16 ms floor and catches up the logical ticks that
  elapsed; DAQ timing semantics are unchanged, command latency is bounded
  by the floor.

## 打磨记录

- 2026-12-21 — first screen landed over the real engine: navigator,
  measurement table, editor, page strip. First pass put the file actions in
  the strip; the strip wrapped at 1440 px, so file actions moved to the
  title bar. Status line was pushed off-screen by the flex layout; the
  body now owns the viewport height and the layout clips. Evidence
  screenshots delivered in chat for the owner's design pass.
- 2026-12-22 — connect dialog landed (transport / host / port over the
  same `api/ecu/connect` route the CLI uses). The ECU chip first sat in
  the strip and wrapped the page actions at 1440 px once a TCP address
  was shown; it moved to the title bar next to the connect action.
  `verify.rkt` now drives the real path: a TCP face on a second virtual
  ECU stands in for the real one, the page connects, the DAQ restarts on
  the new session, and `ecu=virtual` returns to the built-in ECU.
- 2026-12-23 — About dialog landed over `api/app/meta` and the three
  `api/app/update-*` routes (`appUpdateCheck` / `appUpdateDownload` /
  `appUpdateState`). First sketch auto-checked on startup; dropped
  because the workbench is local-first and a check phones home on every
  launch. The check now lives behind the About button, the dialog polls
  the engine state every 500 ms while a check or download runs, and the
  engine's own localized sentence is shown as is. The app icon
  (`assets/icon-512.png`: a caliper, accent bar with muted ticks and a
  success-colour slider) is consumed by the macOS (.icns), Windows (.ico)
  and Linux (.png) package legs.

## Family alignment

- Design truth source: `tlai-product` `references/design-standard.md` —
  this repo records only Vernier-specific decisions, never a copy of family
  rules or token tables.
- Token/geometry truth: `prototype/shared.css`, light/dark paired; this
  file records semantic names, purpose and decisions only.
- Exceptions to family rules are recorded back into this contract.
