# FleetBar

A macOS menu bar fleet resource monitor built with [`expo/exact`](https://github.com/expo/exact) and linked peer-to-peer over Tailscale.

## What it monitors (zero `sudo`)

- **CPU:** Total utilization, load averages (`1m`/`5m`), and live vector sparkline (`host_processor_info`, `getloadavg`).
- **Memory:** Used/total GB, compressed memory, swap, memory pressure (`vm_statistics64`, `vm.swapusage`).
- **Thermal:** Live Apple Silicon die sensors via unprivileged IOHID (`PMU tdie*`), `ProcessInfo.thermalState`, and AppleSMC fan RPM.
- **GPU:** Live device/renderer utilization and VRAM in use (`IOAccelerator` `PerformanceStatistics`).
- **Storage & Network:** Internal SSD + mounted external volumes (such as `/Volumes/ExternalSSD`), live RX/TX throughput, and MacBook battery status.
- **Top Processes:** Live CPU % and resident memory by process (`proc_listallpids` / `proc_pidinfo`).

## How Tailscale linking works

- Each Mac runs `FleetBar.app`.
- Every instance discovers peers via `tailscale status --json` and serves `GET /health` and `GET /v1/metrics` on port `9472` (configurable in Settings).
- A dual-stack BSD socket listener accepts requests only from loopback (`127.0.0.0/8`, `::1`) and Tailscale peer ranges (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), rejecting non-Tailscale LAN clients with `403 Forbidden`.
- Optional shared bearer token in Settings adds `Authorization: Bearer <token>` on `/v1/metrics`.

## Build & run

```sh
bun run check             # verify EXACT2_COMMIT and compile app.contract + app.ts
bun exact.mjs test macos  # run Contract E2E suite on macOS
bun exact.mjs mac --run   # build and launch FleetBar.app in the macOS menu bar
```

To link your other Macs (`Mac Mini #1`, `MacBook Pro`), clone or pull this repo on each Mac and run `bun exact.mjs mac --run` (or copy the built `FleetBar.app` to `/Applications` and enable **Launch at Login** in the popover). Each Mac appears automatically in the top tab strip once running.
