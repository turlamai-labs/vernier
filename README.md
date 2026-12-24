# Vernier

**An agent-native, vendor-neutral XCP calibration workbench — read the ECU through its A2L description, change values on a working page, prove them, burn them.**

**English** · [简体中文](README.zh-CN.md)

[![CI](https://github.com/turlamai-labs/vernier/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai-labs/vernier/actions/workflows/ci.yml) [![Racket](https://img.shields.io/badge/Racket-9F1D20?logo=racket&logoColor=white)](https://racket-lang.org/) [![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

> **Development preview — first loop runs.** The P0 engine is live and CI-verified: an A2L parser (measurements, characteristics, axes, record layouts, conversions), ASAM XCP command encoding/decoding, a master client, a virtual ECU with calibration pages and a DAQ stream, and a workbench window (navigator, live measurement table, scalar / curve / map editor, page strip with burn, restore and checksum) over the real routes. First-run acceptance runs against the real WebView (`verify.rkt`). No installers are published yet; real-ECU transports, the CLI/MCP agent faces and the release pipeline land with the phased slices below.

## Why Vernier?

Online calibration belongs to a closed, seat-licensed toolchain whose automation surface is a proprietary scripting dialect. The open ecosystem has protocol specifications and description formats — ASAM MCD-1 XCP, ASAM MCD-2 MC (A2L) — but no workbench an engineer (or an agent) can sit in. Vernier's bet:

- **The description is the truth.** An A2L file says what lives in the ECU and how to display it; Vernier parses it and every number in the workbench is derived from it, converted through the ECU's own formulas and tables.
- **Agent-native, not agent-flattered.** A headless CLI and an MCP server drive the same Racket engine as the desktop workbench: deterministic JSON, exit codes that never lie, bounded failure evidence. A built-in virtual ECU runs the full loop — and CI — without hardware on the bench.
- **Calibration is a procedure, not a text field.** Values change on a working page in RAM; the reference page holds what the ECU booted with; flash holds what survives a power cycle. Burn, restore and a checksum comparison make every step verifiable.
- **Racket + C.** Domain logic lives in pure Racket (the XCP codec is byte-exact and FFI-free); platform transports reach vendor drivers through thin, auditable C shims when they are needed.

## Status

| Phase | Scope | State |
| --- | --- | --- |
| P0 | Engine: A2L parser, conversions, XCP codec + master, virtual ECU (DAQ / CAL pages / page copy), session, Glaze routes, workbench first screen, acceptance script | done |
| P1 | Transports & automation: XCP on UDP/TCP, headless CLI, MCP stdio server | in progress — CLI and MCP faces exist; XCP on UDP and TCP are in (master and virtual slave, `ecu_connect` / `vernier_ecu_connect` with `transport`); next is the real-A2L regression corpus |
| P2 | Calibration files: PAR / DCM / HEX read-write, XCP programming (flash erase/write), compare and merge | pending |
| P3 | Measurement files: MDF 4.x write, offline replay, DAQ configuration files | pending |

Declared platforms: Linux, macOS and Windows. All platforms share the virtual-ECU, no-hardware path. The support matrix only grows by measured evidence, never by ambition.

## Install

No release assets are published yet. Build and run from source (Racket, then glaze):

```bash
git clone https://github.com/turlamai-labs/vernier.git
cd vernier
raco pkg install --auto --no-docs --skip-installed \
  git+https://github.com/turlamai-labs/glaze.git#37a150db71407fbe9835142b34ae7930b5a9dda9
raco make main.rkt
racket main.rkt
```

### Updates

Releases publish a signed update feed (`update-manifest.json`, an asset of the latest GitHub release). The workbench checks it over HTTPS, verifies the Ed25519 signature against the public key embedded in the application, selects the artifact for the installed package format (MSI on Windows, DMG on macOS, `tar.gz` on Linux) and downloads it through Waybill with the signed size and SHA-256 checked. Nothing is installed without the user's confirmation. The entry point is **About Vernier…** in the title bar: it shows the version, checks when opened, offers the download and names the staged installer to run. macOS builds are Developer ID signed and notarized, so Gatekeeper accepts them on first launch. The signing private key lives only in the release pipeline's secret; a release without a usable key is refused before anything is built.

The window boots with a synthetic demo ECU (`examples/demo.a2l`) so the first run has a story to tell: tick measurements to stream them, open a characteristic to edit it, change the gain and watch the computed torque follow.

Headless, one operation per process over the same operation table the MCP server is generated from (`app/operations.rkt`). Results are JSON on stdout; the exit code is 0 on success, 1 when the operation reports an error (the error JSON still prints) and 2 for a usage error. `racket app/cli.rkt --help` lists every operation with its parameters:

```bash
racket app/cli.rkt a2l_demo
racket app/cli.rkt characteristic_write name=Demo.gain value=2.0
racket app/cli.rkt cal_checksum name=Demo.gain page=work
racket app/cli.rkt daq_start names=Demo.rpm,Demo.torque prescaler=10
racket app/cli.rkt daq_poll
```

MCP clients connect to `racket app/mcp.rkt` over stdio; its tools are generated from the same operation table, so they can never drift from the command line.

Talking to a real ECU goes over XCP on Ethernet (ASAM XCP on Ethernet framing: every packet carries a LEN/CTR/FILL header). Two transports are supported: UDP (`transport=udp`, the default; every datagram is one XCP packet, CTR counts packets so a loss is detected) and TCP (`transport=tcp`; the byte stream is split at each LEN, CTR stays 0). `ecu_connect` keeps the loaded description — or opens `path` — and points the master at the ECU instead of the virtual slave; `ecu_disconnect` returns to the in-process demo ECU:

```bash
racket app/cli.rkt ecu_connect host=192.168.1.10 port=5555 transport=udp
racket app/cli.rkt ecu_connect path=/path/to/ecu.a2l host=192.168.1.10 port=5555 transport=tcp
racket app/cli.rkt ecu_disconnect
```

An ECU that does not answer fails with `err-xcp` (UDP connect timeout; TCP connection refused carries the `connect` detail) and a non-zero exit code; an unknown transport fails with `err-transport-target`. In the workbench, "Connect to ECU…" in the title bar opens a dialog with the transport (UDP or TCP), host and port; the title bar then names the ECU in use and "Disconnect" returns to the built-in virtual ECU. The dialog calls the same routes (`POST api/ecu/connect`, `POST api/ecu/disconnect`).

## Documentation languages

English is the public default; complete Chinese paths live in `*.zh-CN.md` with reciprocal links.

## License

AGPL-3.0 — see [LICENSE](LICENSE).
