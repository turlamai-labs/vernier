# Changelog

All notable changes to Vernier are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are
semver.

## [Unreleased]

### Added

- **Signed update infrastructure** (family "infrastructure first" kit): the
  update engine (`shared/engine/updater.rkt`, glaze/managed-update with
  Waybill HTTPS transport) checks the signed `update-manifest.json` of the
  latest release, verifies the Ed25519 signature against the embedded
  public key, selects the artifact for the installed package format (MSI /
  DMG / tar.gz) and stages it under the data directory; three non-blocking
  routes (`api/app/update-check`, `update-download`, `update-state`) expose
  it. The release
  pipeline (`release.yml`) builds the macOS DMG, Windows MSI and Linux
  tar.gz, refuses to release without the signing key, signs the feed and
  verifies every staged asset offline before publishing. glaze pin moves to
  the main commit that carries `glaze/managed-update` and Waybill.
- **About dialog with the update entry**: "About Vernier…" in the title
  bar shows the version and the engine's update sentence, starts a check
  when opened, offers "Check for updates" and, when a version is
  available, "Download update"; a staged installer is named by path for
  the user to run. Nothing downloads without the button.
- **App icon** (`assets/icon-512.png`, a caliper in the app's accent,
  muted and success colours), consumed by the macOS (.icns), Windows
  (.ico) and Linux (.png) package legs.
- **macOS Developer ID signing and notarization**: the release pipeline
  imports the Developer ID certificate from the repository secrets, signs
  the bundle, notarizes and staples both the `.app` and the DMG, and
  verifies the result with `spctl`. Without the credentials the build
  stops unless `VERNIER_UNSIGNED_RELEASE_APPROVED` is set explicitly.

### Changed

- **Agent entry points sit on one Keel operation table** (#6):
  `app/operations.rkt` declares every operation (typed parameters, result
  types, permissions, error codes); `app/cli.rkt` is generated from it by
  `keel/cli` and `app/mcp.rkt` by `mcp-stdio`. `app/face.rkt` and the
  hand-written MCP server are removed. Command lines keep the
  `key=value` form; a wrong usage now exits with code 2 and an unknown
  operation reports `unknown-operation`. A successful CLI call prints the
  result itself (no `{"ok":true,"result":…}` wrapper) and engine errors
  print as `{"error":{"code",…}}` with the stable key as the code. MCP
  tool names drop the `vernier_` prefix and match the operation names.

### Added

- **XCP on UDP transport** (`shared/engine/xcp.rkt`): ASAM
  XCP on Ethernet framing (LEN / CTR / FILL header in front of every
  datagram), a master-side UDP link (`make-udp-link`) that bridges the
  command layer's channel pair to a socket, and a UDP face on the
  virtual ECU (`start-virtual-ecu #:udp-port`) that answers the peer
  the CONNECT came from and ignores other sources while connected.
- **Connect to a real ECU** from the agent faces and the routes:
  `ecu_connect` / `vernier_ecu_connect` (CLI, MCP) and
  `POST api/ecu/connect` / `POST api/ecu/disconnect`. The model summary
  now reports the transport in use (`virtual`, or `udp` with host and
  port). A peer that does not answer fails with the stable `err-xcp`
  (timeout) key.
- **XCP on TCP transport** (`shared/engine/xcp.rkt`): the same Ethernet
  framing over a byte stream, split at each LEN header (`read-eth-packet`,
  CTR stays 0); a master-side TCP link (`make-tcp-link`) whose connection
  refusals raise `exn:fail:xcp` with the `connect` key, and a TCP face on
  the virtual ECU (`start-virtual-ecu #:tcp-port`, port 0 picks a free
  one) that serves one master at a time and takes the next one after EOF.
  `ecu_connect` / `vernier_ecu_connect` and `POST api/ecu/connect` take a
  `transport` argument (`udp`, the default, or `tcp`); an unknown value
  fails with `err-transport-target`.
- Tests: framing round trip and malformed datagrams, stream splitting
  with two packets in one write and a half packet, a full session over
  loopback UDP and over loopback TCP compared against the in-process
  link (values, writes, multi-packet map reads, burn with the on-flash
  callback, DAQ stream), peer release after DISCONNECT, a TCP slave
  serving the next master after the first one closes, the connect
  timeout and a refused connection.

- **Workbench connect dialog**: "Connect to ECU…" in the title bar opens
  a dialog with the transport (UDP or TCP), host and port, Connect,
  Disconnect and Cancel. The title bar names the ECU in use (virtual, or
  the UDP/TCP address). A failed connect keeps the dialog open with the
  reason beside the fields; connecting restarts a running measurement on
  the new session. `verify.rkt` drives this path against a TCP face on a
  second virtual ECU. First-run query entries for the acceptance run:
  `?dialog=connect`, `?ecu=host:port/udp|tcp`, `?ecu=virtual`.
### Fixed

- A2L files written by configuration tools (Vector MICROSAR converters)
  list their blocks at the top level with no MODULE wrapper; the parser
  used to drop everything in them and still report success. The root
  now stands in for the module, so record layouts and groups in such
  files are kept.

### Changed

- `open-a2l` takes `#:udp (host port)` or `#:tcp (host port)`, and
  `close-session!` closes whichever link the session holds
  (`xcp-link-close!`); a session on a real ECU has no
  local virtual ECU, so `cal-flash-bytes` reports `err-no-virtual-ecu`
  instead of returning bytes (use `cal-checksum` on the flash page).

## [0.1.0]

Project skeleton established at project initiation (立项).

### Added

- **A2L description parser** (`shared/engine/a2l.rkt`): ASAP2 block
  tree with case-insensitive keywords, `//` and `/* */` comments,
  `{}` IF_DATA nesting; model extraction for MEASUREMENT,
  CHARACTERISTIC, AXIS_PTS, RECORD_LAYOUT, COMPU_METHOD, COMPU_VTAB,
  COMPU_VTAB_RANGE and GROUP. Unknown blocks stay in the tree and never
  break extraction.
- **Value conversion** (`shared/engine/conv.rkt`): raw bytes ↔ raw
  values (byte order), raw ↔ physical (IDENTICAL, LINEAR, RAT_FUNC,
  TAB_INTP, TAB_VERB, COMPU_VTAB, COMPU_VTAB_RANGE with DEFAULT_VALUE
  fallback), printf-style formatting, RECORD_LAYOUT index modes
  (INDEX_INCR / INDEX_DECR, x-major / y-major).
- **XCP protocol** (`shared/engine/xcp.rkt`): ASAM XCP command
  encoding and decoding (CONNECT, GET_STATUS, GET_ID, SET_MTA,
  UPLOAD / SHORT_UPLOAD / DOWNLOAD / DOWNLOAD_NEXT / DOWNLOAD_MAX,
  BUILD_CHECKSUM with CRC16-CCITT and CRC32, SET_CAL_PAGE /
  GET_CAL_PAGE / COPY_CAL_PAGE, FREE_DAQ / ALLOC_* / SET_DAQ_PTR /
  WRITE_DAQ / START_STOP_DAQ_LIST / START_STOP_SYNCH / GET_DAQ_CLOCK /
  READ_DAQ), the error-code table and `exn:fail:xcp`; a master client
  whose reader thread separates responses from DAQ frames; a virtual
  ECU (64 KB flat memory, segment 0 with working / reference pages and
  segment 1 as flash, XCP page and ECU page selected separately, 1 ms
  logical ticks, prescaled DAQ ODTs with millisecond timestamps,
  COPY_CAL_PAGE to flash invoking the on-flash callback).
- **Session layer** (`shared/engine/session.rkt`): open an A2L file,
  boot the virtual ECU with synthetic initial values and a simulated
  model (torque follows the gain characteristic, so a calibration
  change is visible at once), read measurements and characteristics
  (cells row-major, axis points decoded), write characteristics
  (physical → raw; non-invertible tables in raw), calibration page
  get / set / copy, checksum per page, DAQ start / stop / poll.
- **Engine routes** (`shared/engine/main.rkt`, `glaze-schema.json`):
  typed glaze routes for description state / open / demo,
  measurements, characteristics (read / write), calibration pages
  (get / set / copy / checksum) and DAQ (start / stop / poll), with
  `lang` on every string-bearing route and a stable error-key answer
  shape. All session work runs on one engine worker; request threads
  post work and wait with a timeout, so a request recycled by a page
  navigation never leaves a lock held or a protocol reply misplaced.
- **Workbench** (`public/`): navigator over the loaded description
  (tick measurements for the DAQ list, click a characteristic to edit),
  live measurement table, characteristic editor for VALUE / CURVE /
  MAP, page selector with burn / restore / checksum, dark theme by
  default with a light pair, Chinese and English strings from the same
  engine tables. `design/prototype/` is the design baseline and the CSS
  token truth source.
- **Acceptance** (`verify.rkt`): non-interactive real-WebView run —
  `index.html?connect=1` starts the DAQ by itself, `&char=Demo.gain`
  opens the editor, and the calibration loop (write on the working
  page, checksum differs from flash, burn, checksums match) is asserted
  through the engine. Eight verdicts; exit 1 on failure.
- **Agent faces** (`app/face.rkt`, `app/cli.rkt`, `app/mcp.rkt`): one
  operation table shared by a headless CLI (JSON on stdout, exit code
  0 / 1) and an MCP stdio server; failures carry a stable string key.
- **Sample description** (`examples/demo.a2l`): synthetic ECU with six
  measurements and six characteristics (scalars, a curve and a map),
  eleven conversion methods and three record layouts.

### Fixed

- Threads raised inside a request died with the connection custodian
  (the virtual ECU and the master reader vanished after a navigation).
  Per-start custodians now live under a process-lifetime engine
  custodian; regression anchors in `tests/engine.rkt`.
- The virtual ECU's 1 ms tick busy-spun a core on Windows (timer
  granularity ~15 ms). The slave waits on its command channel with a
  16 ms floor and catches up the logical ticks that elapsed.
- `a2l_open` with a string path raised a path contract error; paths are
  normalised before use.
