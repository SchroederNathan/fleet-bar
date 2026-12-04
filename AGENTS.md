<!-- exact:begin (exact new writes this block; bun exact.mjs update rewrites it) -->
# fleet-bar: an Exact app

Run `bun exact.mjs --help` first to create `.exact/checkout`; set `EXACT=<checkout>` if needed.

`app.contract` is the view, `app.ts` the data module, `app.test.contract` the tests, `app.json`
the manifest: set `app.name` and `app.id` before building. The app uses Exact at
`.exact/checkout` by path (`EXACT` overrides it).

Start from the nearest pattern: `bun exact.mjs
pattern` lists them and `pattern <name>` writes one, tested. .exact/checkout/docs/start-here-site.md (a site) or
.exact/checkout/docs/start-here.md is the only required reading. `bun exact.mjs contract vocab <name>` answers a
name (none: the card); `bun exact.mjs docs <heading words>` a guide's
section. Run `bun exact.mjs verify` when the features work, and `verify ios|android` at the end for a
phone app. When an iPhone app is ready to try, run `bun exact.mjs share` and send its link;
repeat for each change the person should see. `bun exact.mjs help` lists the verbs, including
app.json's `"commands"`.
`bun exact.mjs update` refreshes files. Native verbs (`ios`, `mac`, `linux`, `android`, `windows`)
name their platform in app.json on first use and build in a generated workspace;
`update --without <platform>` stops shipping it.
`bun .exact/checkout/scripts/exact.mjs setup --check` names what a native build lacks (`--platform ios --device` for a phone's: `share`, `ios --device`).

Generated, so don't edit: `exact.mjs` and this block.

## Feedback (required)

When a doc was wrong or missing, a workaround was needed, something took several tries or a
command confused you, record it: `bun exact.mjs feedback note "<what happened>"`. It attaches
exact2's commit and the last exit code, never output or code. `bun exact.mjs feedback status` says
whether notes are sent and whether to keep a diary; under `never`, skip all of this.
<!-- exact:end -->


## FleetBar architecture

- **Target:** macOS menu bar fleet resource monitor (`LSUIElement` accessory app, `host.macos.activationPolicy: "accessory"`).
- **Linking:** Peer-to-peer over Tailscale. Each Mac runs FleetBar, discovers peers via `tailscale status --json`, serves `/v1/metrics` and `/health` on port `9472` (configurable) to loopback and Tailscale peers only (`127.0.0.0/8`, `::1`, `100.64.0.0/10`, `fd7a:115c:a1e0::/48`), and polls online peers in parallel.
- **Native module (`modules/apple/`):**
  - `SystemMetrics.swift`: zero-sudo Apple Silicon CPU, RAM/pressure/swap, IOHID die temps, AppleSMC fan RPM, IOAccelerator GPU %, mounted disks (including external volumes), network throughput, battery, and top processes.
  - `TailscalePeerServer.swift`: Tailscale CLI discovery, `NWListener` HTTP JSON metrics server with peer IP allowlist and optional bearer token, parallel peer polling.
  - `FleetBarModule.swift`: `ExactModule` bridge, borderless translucent menu-bar popover window controller (anchored below status item click, click-outside & Escape dismiss), deterministic agent fixture mode.
- **Verification:**
  - `bun run check`
  - `bun exact.mjs test macos`
  - `bun exact.mjs agent macos --chrome platform "clock data" "screenshot .exact/evidence/mac-dark.png window"`
  - `bun exact.mjs mac --run`
